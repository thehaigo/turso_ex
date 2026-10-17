# TursoEx / Exqlite v0.42.0 comparison and isolated repro notes

Date: 2026-10-13. This is a read-only source review plus narrowly scoped runtime probes. No Elixir/Rust source was changed.

## Scope and baseline

The comparison baseline is the public Exqlite v0.42.0 release at commit `991c71f` (released 2026-10-02). GitHub showed commits on `main` after the release, so this review uses the release tag rather than unreleased `main`: [v0.42.0 release](https://github.com/elixir-sqlite/exqlite/releases/tag/v0.42.0).

This compares Exqlite’s low-level SQLite API and its DBConnection implementation with TursoEx. TursoEx’s Ecto SQL adapter is assessed separately. It does not attribute `ecto_sqlite3` Ecto features to Exqlite, and it does not equate SQLite C API limitations with limitations of Turso’s Rust engine.

There is no `AGENTS.md` in the project/ancestor paths checked and this directory has no Git metadata. Findings therefore describe the current source snapshot; they are not a review of a Git diff.

## Findings

### Blocking for bounded-query workloads

**A DBConnection `:timeout` does not cancel an in-flight Turso SQL query.** `TursoEx.Connection.handle_execute/4` ignores ordinary query options and calls `Native.execute/3` or `Native.query_rows/3`. The Rust NIF has no SQL interrupt/cancel function; its Tokio deadline is implemented only for sync. Sources: [connection.ex](../lib/turso_ex/connection.ex), [lib.rs](../native/turso_ex/src/lib.rs).

A controlled test passed `timeout: 50` to a 5,000,000-step recursive aggregate. The query returned `{:ok, %TursoEx.Result{...}}` after about **1.8 seconds**, rather than being stopped at 50 ms. DBConnection logged that the client had held/checked out the connection too long and disconnected it. A following `SELECT 42` succeeded in about 1 ms after the long operation completed. This demonstrates that the timeout did not bound SQL execution; it does not show an unrecoverable pool after the query naturally finished.

By contrast, Exqlite v0.42.0 calls `cancel/1` from `disconnect/2`; `cancel/1` wakes busy waits and interrupts statement execution. Its cancellation tests exercise long queries, busy waits, and pool recovery. [Exqlite Connection](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/connection.ex) · [cancellation tests](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/test/exqlite/cancellation_test.exs#L442-L524) · [cancel API](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/sqlite3.ex).

**Acceptance condition:** add and test a native cancellation path for SQL calls, or make the product contract explicitly exclude execution deadlines and lock-wait recovery. Do not claim Exqlite timeout/recovery parity as the implementation stands.

### Scheduler-blocking close race reproduced for the low-level API

The Rust `execute`/`query_rows` NIFs hold `ConnectionResource.inner` while doing the query. `close_connection` is an ordinary (non-DirtyIo) NIF that takes the same blocking Rust mutex. Source: [lib.rs](../native/turso_ex/src/lib.rs).

In a separate BEAM, a 5,000,000-step `Native.query_rows` was started, then another process called `Native.close_connection` on that same native connection. Close waited about **1.6–2.1 seconds** for the query. A heartbeat scheduled 100 ms after close began ran only when close returned, even with 14 normal schedulers online. With `+S 1:1`, it likewise ran after close returned. The probe had a Python parent using `Popen(start_new_session=True)` and a 5-second wall-clock kill cap. It finished below the cap; no system-wide process or app was affected.

This confirms that the low-level concurrent close/query path can stall BEAM process scheduling while the normal-scheduler NIF waits. It does **not** prove that the supported managed DBConnection path races this way: the standard pool serializes operations on a worker, and the probe intentionally shared the `@moduledoc false` Native resource across processes. Keep it as a blocking safety finding for direct Native users and a teardown/concurrency risk to resolve or explicitly forbid. Exqlite v0.42.0 separately addressed nonblocking statement cleanup while busy and has regression tests for that lifecycle case; that statement-GC issue is not identical because TursoEx exposes no statement resource. [cleanup source](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/c_src/sqlite3_nif.c#L1481-L1510) · [cleanup tests](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/test/exqlite/sqlite3_test.exs#L1590-L1693).

**Acceptance condition:** ensure a mutex wait/close cannot run on a normal scheduler, or enforce and test a lifecycle rule that prevents close/query overlap. Add a regression probe that records heartbeat timing under both normal and single-scheduler configurations.

### Conditional blocking: large result sets

`query_rows` eagerly drains every Turso row into a nested Rust vector, then returns all rows together. `TursoEx.Connection` rejects cursor callbacks; the Ecto adapter also raises for `stream/4` and `query_many/4`. [lib.rs](../native/turso_ex/src/lib.rs) · [connection.ex](../lib/turso_ex/connection.ex) · [ecto_connection.ex](../lib/turso_ex/ecto_connection.ex).

A fixed-size smoke query returned all 8 rows in one `%TursoEx.Result{rows: ..., num_rows: 8}`. No large-result or memory-exhaustion probe was run. Exqlite has public `multi_step` and DBConnection `declare/fetch/deallocate`; its `fetch_all` also ultimately accumulates all rows, so the distinction is incremental consumption, not that every Exqlite query streams by default. Exqlite does not have a public `Exqlite.stream/…` API. [Exqlite Sqlite3 API](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/sqlite3.ex) · [Exqlite DBConnection cursors](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/connection.ex).

**Acceptance condition:** document result-size expectations or add cursor/stream support before using this as a general adapter for unbounded queries. The current Trareco subset evidence does not establish large-result safety.

## Compatibility matrix

| Area | Exqlite v0.42.0 | TursoEx source / evidence | Review result |
| --- | --- | --- | --- |
| Statement lifecycle | `open`, `prepare`, `reset`, bind, `step`, `multi_step`, fetch, explicit release. Prepared statements are not cached automatically. [API](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/sqlite3.ex) [README](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/README.md) | Top-level `query/execute` passes SQL + params each time; no caller-visible statement resource or reuse. The Turso crate itself has `prepare_cached`; wrapper does not call it. | Wrapper/API gap, not an assertion that the Turso engine lacks prepare/cache. Performance impact unmeasured. |
| Multiple statements | `Sqlite3.execute/2` accepts scripts. | Turso Rust crate has `execute_batch`, but NIF wrapper does not expose it; Ecto `query_many/4` explicitly raises. | Documented wrapper/Ecto limitation. |
| Query cancellation | `cancel/1` wakes busy handler and interrupts execution; disconnect calls cancel before close. | Sync future has timeout/cancel; ordinary SQL NIF has no interrupt/cancel path. Timeout reproduction returned success after 1.8 s for a 50 ms option. | Blocking for time-bounded query and busy-wait workloads. |
| Busy timeout | Connection option, default 2000 ms; cancellation can wake the custom busy handler. [Connection](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/connection.ex) | Turso crate exposes busy timeout and SQL PRAGMA exists, but TursoEx has no connection option to apply it to each pooled worker. | Configuration gap; not a claim that the engine lacks a busy handler. |
| Transactions / pool | Exqlite provides deferred, immediate, exclusive modes, nested savepoints, DBConnection status tracking. It documents that nested transactions are limited to two levels. | TursoEx tracks a depth counter and uses savepoints; `handle_begin` treats every mode except `:savepoint` as plain `BEGIN`. `pool_size` creates per-worker connections while `DatabaseOwner` shares a database handle by canonical path/configuration. | Common transaction path tested. Immediate/exclusive mode requests are not honored; test lock contention and raw transaction SQL before claiming behavioral parity. |
| Parameters and values | Positional list or named map; integer, float, text/iodata, tagged BLOB, NULL/`:undefined`, atom-as-text and supported datetime conversions. [API](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/sqlite3.ex) | NIF accepts positional terms (nil, bool, i64, f64, UTF-8 text, binary BLOB, `{:blob, binary}`). Ecto Codec handles common Ecto boolean, date/time, decimal, JSON/map/array types. | Raw-driver input contract differs. Ecto conversion is a separate layer; broad value roundtrip matrix not verified. |
| Errors | `Exqlite.Error` contains `message` and `statement`, not structured SQLite result codes. [Error](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/error.ex) | `TursoEx.Error` carries an atom code and message. Ecto constraint parsing returns `foreign_key: nil` because the engine does not identify the violated FK. | No claim of error-code deficit relative to Exqlite. Ecto FK changeset field mapping is a known limitation. |
| Ecto adapter | Exqlite is a driver/DBConnection implementation. This review does not attribute third-party `ecto_sqlite3` behavior to Exqlite. | Custom Ecto adapter supports DDL transaction flag and common schema/query operations; streams and query_many unsupported; migration lock callback is a no-op; structure dump/load requires system `sqlite3`. | Full Ecto compatibility is not established. |
| Backup / extensions | Low-level serialize/deserialize and extension loading API; no dedicated online-backup API identified. [API](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/lib/exqlite/sqlite3.ex) | No matching API found in the TursoEx wrapper. | Wrapper feature gap only; engine support was not inferred. |
| NIF cleanup/scheduler | README says native calls use Dirty NIF scheduler; v0.42.0 defers statement finalize rather than blocking a normal scheduler on a busy connection. | Blocking SQL calls use `DirtyIo`; `close_connection` is a normal NIF with a blocking mutex and can contend with a shared low-level connection (reproduced above). | Low-level concurrency is a reproduced scheduler risk; managed-path overlap remains unverified. |
| Platforms/build | C NIF precompile configuration covers default Linux/macOS/Windows targets plus explicit Linux musl/RISC-V and Android targets; unsupported/source-build path uses C build tooling. [mix.exs](https://github.com/elixir-sqlite/exqlite/blob/v0.42.0/mix.exs) | Distribution documents Apple Silicon host plus iOS device arm64 and simulator arm64. Local consumer release from unpacked packages succeeded without Cargo; public Hex install and production runtime task remain unverified. | TursoEx target set is intentionally narrower. No iOS device execution. |

## Runtime probes and commands

All probes used separate Elixir BEAM processes, an isolated DB path directly under `/tmp`, `TMPDIR=/tmp`, no cloud service/token, and existing compiled BEAM/NIF artifacts. The parent Python process used `start_new_session=True`; it killed the child process group on a 4–9 second wall-clock timeout. A first Mix invocation was blocked by Mix’s TCP event/lock setup (`:eperm`), so subsequent probes launched Elixir directly with `-pa` for each existing `_build/test/lib/*/ebin` directory. No build or repository source was changed by those probes.

1. **DBConnection query timeout:** `sql_timeout.exs`; 5,000,000-step aggregate; per-query `timeout: 50`; outer cap 8 s. Result: query returned success after ~1.8 s, DBConnection emitted timeout/disconnect log, following `SELECT 42` returned in ~1 ms after the long query completed. This disproves a 50 ms execution bound; it does not demonstrate a stuck pool.
2. **Native close versus active query:** `close_mutex_timing.exs`; 5,000,000-step aggregate on one `Native` connection, then concurrent `Native.close_connection`; outer cap 5 s. At `+S 1:1`, close blocked ~1.68 s; with 14 schedulers online, ~1.65 s. In both runs the heartbeat scheduled 100 ms after close began ran at the time close returned, not during the wait. Both completed before watchdog termination.
3. **Fixed-size result:** `fixed_rows.exs`; recursive query with exactly 8 rows. Result contained all 8 rows in one `%TursoEx.Result`. No large-result or memory-pressure test was run.
4. **Initial invalid attempt:** nested DB directory triggered `I/O error (tempdir): permission denied`; that run is excluded. Setting `TMPDIR=/tmp` and placing the database directly in `/tmp` fixed setup. An initial 1,000,000,000-step attempt hit the external watchdog and is not used to quantify timings.

Executed from `/Users/shou/phoenix/turso_ex`, with one `-pa` argument per existing ebin path:

```sh
TMPDIR=/tmp TURSO_DB_PATH=/tmp/turso_ex_probe.db \
  elixir -pa _build/test/lib/db_connection/ebin \
         -pa _build/test/lib/decimal/ebin \
         -pa _build/test/lib/ecto/ebin \
         -pa _build/test/lib/ecto_sql/ebin \
         -pa _build/test/lib/jason/ebin \
         -pa _build/test/lib/rustler/ebin \
         -pa _build/test/lib/telemetry/ebin \
         -pa _build/test/lib/turso_ex/ebin \
         /tmp/turso_ex_exqlite_comparison/sql_timeout.exs
```

For close tests, the same command was run with `close_mutex_timing.exs`; the single-scheduler run set `ELIXIR_ERL_OPTIONS='+S 1:1'`. The actual run was wrapped with the Python watchdog described above. Temporary database and sidecar files were deleted after each run. Probe scripts are in `/tmp/turso_ex_exqlite_comparison/` for this session only.

## Acceptance and remaining verification

- **Block before broad Exqlite-compatible acceptance:** ordinary SQL cancellation/deadline semantics; normal-scheduler blocking on concurrent low-level close; unbounded full-result materialization for workloads that can return large sets.
- **Non-blocking compatibility work:** honor transaction mode options; expose or document statement/batch behavior; configure busy timeout per pooled connection; add raw/Ecto value semantics tests; decide whether wrapper APIs for extension/serialization are in scope.
- **Existing positive evidence:** current `docs/verification.md` records local package inspection, a Cargo-free consumer release, iOS Simulator SQL/BLOB smoke, 32 actual migrations and representative Trareco Repo operations, and synthetic official local-sync acceptance. These are bounded fixture/test-path results, not full Ecto parity or cloud/user authorization proof.
- **Not run in this follow-up:** complete test suite, public Hex install, production runtime packaging, physical-device run, cloud sync/auth, memory-exhaustion stress. No source file was edited.

## Artifact provenance and scheduler observation (2026-10-13 addendum)

### Exact runtime artifacts used

The probes launched the existing `test` build directly; no Mix compile or native rebuild occurred. The explicit code path included `/Users/shou/phoenix/turso_ex/_build/test/lib/turso_ex/ebin`, and `TursoEx.Native` resolved its NIF through `_build/test/lib/turso_ex/priv/native/libturso_ex.so`; `priv` is a symlink to the project `priv` directory.

| Artifact | Resolved path | SHA-256 |
| --- | --- | --- |
| Elixir launcher (1.20.4, OTP 28 profile) | `/Users/shou/.local/share/mise/installs/elixir/1.20.4-otp-28/bin/elixir` | `5cb23d89a78f75589b06fade3097e217b77e63416d61c1800f674579748c4307` |
| ERTS `beam.smp` (OTP 28.3.1 / erts-16.2, arm64) | `/Users/shou/.local/share/mise/installs/erlang/28.3.1/erts-16.2/bin/beam.smp` | `118467a7d1fb685795f9ceebf7753d97d71ac40a11eb2b43fefec0a2e11ef41a` |
| `TursoEx.beam` | `/Users/shou/phoenix/turso_ex/_build/test/lib/turso_ex/ebin/Elixir.TursoEx.beam` | `4346b606782f727072e8c885825a89244a14f79868d9808b6388c7d9f7e0ba41` |
| `TursoEx.Connection.beam` | `/Users/shou/phoenix/turso_ex/_build/test/lib/turso_ex/ebin/Elixir.TursoEx.Connection.beam` | `9290b014a9a25f40ca087fa5445f75619dd9d7c78b61c8bc59017a936c8f619d` |
| `TursoEx.Native.beam` | `/Users/shou/phoenix/turso_ex/_build/test/lib/turso_ex/ebin/Elixir.TursoEx.Native.beam` | `1a27a8d45fa8f61360afbe19181e2e1f3ea82f3b90b76877f257c1e3aa998833` |
| `TursoEx.DatabaseOwner.beam` | `/Users/shou/phoenix/turso_ex/_build/test/lib/turso_ex/ebin/Elixir.TursoEx.DatabaseOwner.beam` | `9cbf338996757a027f545a7e8ab841105864afc84402e85116a35abbc1d1462b` |
| `libturso_ex.so` NIF (Mach-O arm64) | `/Users/shou/phoenix/turso_ex/priv/native/libturso_ex.so` | `29812df5e88a60c6767874e3d6ddb89a2d86b26aa4994adf31b49ef4510625e4` |

Additional app modules used by the connection flow were in the same ebin: `TursoEx.Application`, `DatabasePath`, `Error`, `Query`, `Result`, and `SyncDeadline`. Their paths and SHA-256 values were inspected; they are not repeated here because the primary source entry points and NIF are listed above.

### Source/build correspondence

The observed mtimes are consistent with the artifacts having been compiled after relevant sources: `connection.ex` 2026-10-13 02:28:08 UTC precedes `Connection.beam` 02:31:19 UTC; `turso_ex.ex` 02:31:10 precedes `TursoEx.beam` 02:31:19; `database_owner.ex` 02:54:50 precedes `DatabaseOwner.beam` 02:55:50; and `native/turso_ex/src/lib.rs` 2026-10-09 16:48:15 precedes `libturso_ex.so` 16:49:30. The existing Elixir compile manifest was timestamped 2026-10-13 02:55:50 UTC (SHA-256 `b541bdf16c2cb2c3ff110f0a8389695dd3251d871253a2b430f27b172c3474a4`).

This is timestamp evidence, not proof of exact source-to-binary identity: the probes reused pre-existing artifacts, and no build log or decoded source-checksum manifest establishes which source bytes produced each artifact. **Exact correspondence to the current source snapshot remains unverified.** No rebuild was made to strengthen that claim.

### Scheduler observation boundary

The close/query probe recorded `:erlang.system_info(:schedulers_online)` as **1** with `ELIXIR_ERL_OPTIONS=+S 1:1`, and **14** in the default run. A single heartbeat process was scheduled 100 ms after `Native.close_connection` began. In both runs its event was recorded at the close-return time (~1.68 s for one scheduler, ~1.65 s for 14); the query then returned. This is evidence that this probe’s BEAM heartbeat did not run until the blocking close returned. It is not a per-scheduler trace, an OS-wide liveness test, or proof of a race through normal managed DBConnection operation. The test deliberately shared the low-level `Native` connection resource across processes.

## 2026-10-13 implementation follow-up

The source snapshot reviewed above was intentionally frozen before the ongoing implementation. Subsequent changes address the scoped gaps, but do not make TursoEx feature-equivalent to Exqlite:

- Ordinary SQL query/execute operations now use operation IDs, a bounded Rust query timeout, a matching BEAM interrupt timer, and connection recovery. Synthetic recursive-query, rollback, and post-timeout recovery cases are in `test/turso_ex_query_timeout_test.exs`.
- Configurable per-connection busy timeout is implemented, defaults to 2 seconds, and is capped by the active SQL deadline. A synthetic two-pool write-lock test covers timeout and recovery.
- Ecto streaming is implemented for a single read-only `SELECT` or `EXPLAIN`, with incremental cursor fetch and per-chunk row/payload caps. The API does not accept writes, PRAGMA, semicolons, CTE-prefixed stream SQL, or multiple results. A payload cap is not a hard heap bound; large GPS datasets and memory profiles remain untested.
- Ecto file migrations now use a cross-process OS sidecar lock. A two-BEAM fixture covers run-once, failure release, retry, and restart. `:memory` and network-filesystem behavior have narrower or unverified guarantees.

These are implementation/test claims, not evidence for the final iOS NIF binary: the latest per-fetch Rust change still needs its target archives rebuilt and an arm64 Simulator app smoke. Physical-device execution, full production runtime packaging, and public Hex installation remain unverified. See the dated current acceptance table in `docs/verification.md`.
