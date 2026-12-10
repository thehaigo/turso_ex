# turso_ex

An early-stage Elixir Hex library that exposes the official Rust Turso engine through Rustler, DBConnection, and an optional Ecto SQL adapter.

The Rust dependency is pinned to the official `turso` crate 0.8.2 with the `sync` feature enabled. This is the Turso engine, not the legacy `libsql` crate. DBConnection/Ecto, all 32 Trareco numeric migrations, and representative Trareco Repo operations have been exercised with synthetic data in disposable databases. The official local sync protocol passed first sync, bidirectional updates, recovery after server loss, and fresh-VM restart with no duplicate primary keys. The user reported a basic authenticated Cloud sync smoke passing on Mac; this confirms a library API round-trip, not per-user authorization boundaries or token lifecycle. An earlier arm64 iOS Simulator app-level static NIF test passed SQL/BLOB read-write against a Turso host-NIF-pruned payload (`PASS read_write=42 blob_roundtrip=4`). This used a test-only ElixirDesktop runtime assembly and predates the final per-fetch timeout source; it is historical evidence. Current-source Simulator status is below. The full production runtime packaging task and physical device remain unverified. Do not use with real user data or publish this package yet.

## Status

See the [implementation plan](docs/implementation-plan.md), [verification log](docs/verification.md), and [Trareco compatibility matrix](docs/trareco-compatibility.md). A database that may sync later must use the sync engine from its first write. Open it with `sync_enabled: true` and no `remote_url` when signup/purchase has not supplied an endpoint yet; after closing every handle, reopen the same file with the first `remote_url` and then set the authenticated token. A plain local-only database is not retroactively sync-tracked.

A prior arm64 iOS Simulator app smoke passed static NIF SQL/BLOB read-write against an earlier package snapshot. It is historical evidence and does not cover the latest per-fetch SQL-timeout source.

On 2026-11-06, the current TursoEx native inputs (`e75a48c445f1b5527005712657f0f8e116b0ca2e3d23b0294b22d05f6f0d0f2d`; Cargo.lock `72fb1319a4a87de66080bf866a3101bf80ccd46d599254ca4a38b3dbdc18a471`) were built offline for macOS arm64, iOS arm64 device and Simulator, and Android arm64. Format-2 artifact manifests and checksums pass for every packaged target. This proves compilation and package integrity only: the updated mobile artifacts have not been loaded or exercised in Simulator/device runtime, the full production runtime packaging task is unverified, and no real Cloud push was run. Physical iPhone sync, Android JNI/runtime, and authenticated per-user authorization remain unverified. Keep this package unpublished and do not use it with real user data until the platform runtime and sync acceptance gates pass.

The separate 2026-10-11 IEx/reload probe reached the target prompt but its first snapshot request failed to send (target_request_send_failed), producing no evaluation result.

## Development build

Host development builds use Rust/Cargo explicitly:

    scripts/build-native.sh host
    mix deps.get
    mix test

The Hex distribution uses three packages because each iOS archive approaches Hex's 16 MiB compressed package limit: the turso_ex library/host NIF, turso_ex_ios_device, and turso_ex_ios_simulator. Each iOS asset package carries one archive and its own SHA-256 manifest. Runtime consumers on the supported arm64 iOS device and arm64 iOS Simulator targets do not need Rust or Cargo. A local consumer release built from the unpacked package trees also completed without Cargo. Other host OS/CPU combinations are not claimed as supported by this package set. Missing or invalid archives fail the ElixirDesktop runtime task; it does not invoke Cargo as a fallback.

## Get the mobile native archives

The Android arm64 and both iOS arm64 static archives are distributed through
GitHub Releases rather than tracked in new Git commits. From this checkout
run:

    scripts/fetch-native-assets.sh

The script downloads the release pinned in `native-assets/release-tag`,
checks the compressed and unpacked SHA-256 digests and restores the original
asset-package paths. To fetch just one target, pass `ios-device`,
`ios-simulator`, or `android-arm64-v8a`. To use previously downloaded release
assets, add `--from DIRECTORY`. Existing non-matching archives are left
untouched.

Run this before using this checkout with `mix mobile.new --turso-ex-path` or
staging the mobile runtimes. The released legacy artifacts mirror binaries
already in Git; this migration does not publish a new Hex package or certify
the binaries for production use. The macOS development NIF is unchanged.

## iOS targets

The iOS static archives target arm64 device and arm64 Simulator, with minimum OS 17.4. They are built one target at a time:

    scripts/build-native.sh aarch64-apple-ios
    scripts/build-native.sh aarch64-apple-ios-sim

Build outputs are stored in the matching native-assets/ios-device or native-assets/ios-simulator Hex package. The ElixirDesktop runtimes integration uses these prebuilt archives to register turso_ex_nif_init in OTP's static NIF table. The app needs all three Hex dependencies:

    {:turso_ex, "~> 0.1"},
    {:turso_ex_ios_device, "~> 0.1", runtime: false},
    {:turso_ex_ios_simulator, "~> 0.1", runtime: false}

Put this profile in the app root as .desktop-runtime-profile:

    format=1
    database=turso
    nifs=turso_ex

Then run RUNTIMES_APP_ROOT=/path/to/app mix package.ios.runtime. The Turso profile reads the asset packages under deps/turso_ex_ios_device and deps/turso_ex_ios_simulator, packages arm64 device and arm64 Simulator targets, and omits x86_64 Simulator. This runtime packaging path does not build Rust. See [ElixirDesktop iOS integration](docs/elixir-desktop-ios.md).

Cross-compilation and archive inspection alone do not prove BEAM can load the NIF. A corrected test-only runtime assembly passed final-source arm64 Simulator static NIF load and SQL/BLOB create/insert/select. A new app process also read back the committed ID/BLOB from the same preserved data container using a SELECT-only data query after the seed process exited; the managed connection still applies its connection-local foreign-key PRAGMA. The full production mix package.ios.runtime build and a physical iOS device run remain unverified.

## iOS release payload

The generated ElixirDesktop iOS `native/ios/run_mix` invokes `mix desktop.ios.release_assets` after `mix release` and before creating `app.zip`. This removes only a regular `lib/<app>/priv/native/libturso_ex.so` from the temporary iOS release tree; the macOS development NIF in the source package is preserved. If a consumer creates the release manually, run this task from the app root before packaging:

    MIX_ENV=dev MIX_TARGET=ios mix desktop.ios.release_assets --release-dir /path/to/release

The task requires the release root, its `lib` directory, application directories, `priv/native` path, and matching Turso NIF to contain no symlink. It preflights all candidates before removal and fails closed if a symlink or unexpected file type appears. It does not invoke Cargo or Rust.

## Sync setup

When the endpoint is not known until signup or purchase, select the sync engine at the first open and omit both endpoint and token:

    deferred_opts = [database: "notes.db", sync_enabled: true]
    {:ok, pool} = TursoEx.start_link(deferred_opts)

    # Local SQL runs offline. The Turso sync engine records changes from the start.
    {:ok, _} = TursoEx.execute(pool, "CREATE TABLE notes (id TEXT PRIMARY KEY, body TEXT NOT NULL)")
    :ok = Supervisor.stop(pool)

After the endpoint is supplied, close all handles first, reopen with the same file and endpoint, then set the token and sync:

    sync_opts = [database: "notes.db", sync_enabled: true, remote_url: endpoint, auth_token: nil]
    {:ok, pool} = TursoEx.start_link(sync_opts)

    # After authentication:
    :ok = TursoEx.update_token(sync_opts, access_token)
    :ok = TursoEx.sync(pool)

The offline open/write path, first endpoint assignment after a separate BEAM restart, official local sync server first pull/push, bidirectional updates, recovery after server loss, and process restart have passed synthetic tests. A delay-proxy test also confirmed Rust-side timeout cancellation and retry using the same pool. The official local server does not enforce user permissions, so the library-side Cloud smoke remains a separate, explicitly user-run check. Its successful basic round-trip is recorded from user-provided output; per-user authorization and token lifecycle remain unverified. The regular test suite never connects to Cloud. A plain local-only database opened without `sync_enabled: true` cannot use `update_token/2` or `sync/1` later, and its earlier writes are not guaranteed to be sync-tracked after an endpoint is added. Authentication, token refresh policy, and remote database provisioning remain the host application's responsibility. The current owner keeps the latest token in process memory across native-handle reconnect; it is not persisted to disk.

sync/1 shares the caller's absolute monotonic deadline with DBConnection and the Rust future. Its caller timeout defaults to DBConnection's 15 seconds; sync_timeout defaults to 30 seconds and is shortened to leave a small return margin. An explicit timeout or deadline is honored. When caller timeout is infinity with no deadline, sync_timeout bounds the Rust call.

To rerun the synthetic timeout/cancel/retry acceptance against an already available official tursodb 0.8.2 binary, set TURSODB_BIN and run:

    TURSODB_BIN=/path/to/tursodb python3 scripts/local_sync_timeout_retry.py

The script verifies the CLI version, starts a fresh loopback-only local sync server and a dynamic-port delay proxy, and uses only temporary databases and synthetic rows/token strings. It does not download software, contact Turso Cloud, or validate user authorization. It reports any turso_sync_last_change_id diagnostic and verifies peer row-count and distinct-primary-key parity after retry.

The Ecto adapter supports bounded, incremental read-only streams for a single `SELECT` or `EXPLAIN` statement. Each fetch is limited to at most 10,000 rows and 8 MiB of SQL value payload; defaults are 500 rows and 1 MiB. A row larger than the selected byte cap fails the stream. Streams do not accept PRAGMA, CTE-prefixed SQL, semicolons, writes/`RETURNING`, or multiple statements. This bounds returned SQL value payload per chunk, not total BEAM heap usage. Multi-result queries remain unsupported. Structure dump/load require the sqlite3 command-line tool; this is separate from normal Ecto migrations.

## SQL timeouts, busy timeout, and migration locking

Managed SQL calls use a 15-second caller deadline by default. The deadline interrupts native execution and releases the DBConnection worker; `query_timeout:` can set a separate operation cap up to five minutes, while the DBConnection `timeout:` remains the caller/checkout bound. The per-connection `busy_timeout:` defaults to 2 seconds and is capped at five minutes; a shorter SQL deadline temporarily caps lock waiting and is restored afterwards. Timed-out work inside a transaction rolls back with the transaction.

File-backed Ecto migrations take an OS lock beside the canonical database path, for up to 60 seconds by default (`migration_lock_timeout:` can configure it up to five minutes). Pass `database:` to `Ecto.Migrator` when the Repo path is supplied dynamically so the adapter can lock the same file. In-memory databases are process-local and do not use a cross-process lock. Network filesystems have not been validated.

## Database path ownership and foreign keys

Managed DBConnection connections canonicalize file paths (including symlinked parent/file paths) and pass that same canonical path to the native open call. Opening the path concurrently with a different local/sync mode or remote endpoint fails. A path that has been opened for sync remains sync-managed for the lifetime of the `DatabaseOwner` process; always pass `sync_enabled: true` after reconnect or application restart, and pass `remote_url` once an endpoint has been assigned. This in-process guard does not coordinate separate BEAM VMs, so do not open one database file from multiple VMs. It assumes the application-controlled database directory is not concurrently replaced or retargeted by another process between canonicalization and the filesystem open; it is not an inter-process filesystem lock.

After every handle for a file is closed, explicitly reopening it with a different `remote_url` is allowed. That changes the configured sync endpoint only. It does not switch the signed-in account, isolate the file's existing rows, or safely migrate data between users/endpoints. The host application must provide the required authorization, data segregation, and any migration policy. Use a separate file when endpoint/user data must remain isolated.

Each managed DBConnection worker enables `PRAGMA foreign_keys = ON` and verifies that it reads back as `1` when connecting. The `:memory` and `":memory:"` sentinels are passed as in-memory paths and are not canonicalized as filesystem paths. Direct `TursoEx.Native` calls bypass this policy and retain the Rust engine default; direct Native users must enable foreign keys themselves and must not open a file concurrently with a managed pool. Do not deliberately disable foreign keys on a managed connection.

The engine reports a foreign-key violation only as the generic `FOREIGN KEY constraint failed` message, without identifying a constraint or field. Ecto raw SQL/DBConnection callers receive that error. The adapter cannot reliably map it to a particular field for `Ecto.Changeset.foreign_key_constraint/3`; such a changeset can raise `Ecto.ConstraintError`. This remains unsupported, especially for tables with multiple foreign keys, and should be resolved before claiming complete Ecto constraint compatibility.


## Library-side sync acceptance

The normal `mix test` suite uses an in-process FakeAdapter for the Cloud smoke workflow and does not open sockets to Turso Cloud. To run the real library-side Cloud round-trip yourself, use `scripts/cloud_sync_acceptance.sh` from this checkout. It calls the public `TursoEx.start_link/1`, `execute/3`, `update_token/2`, `sync/1`, and `query/3` APIs, writes one generated table and row, opens a second temporary local database for readback, then drops the generated Cloud table. The shell script asks for the Cloud URL, explicit confirmation, and token through hidden terminal input. It never starts the Cloud run automatically; the user must enter the URL and token.

For a non-Cloud auth-recovery check, run `TURSODB_BIN=/path/to/already-installed/tursodb python3 scripts/local_sync_auth_recovery.py`. It requires official `tursodb` 0.8.2 already installed, uses only loopback listeners and fixed synthetic token strings, deliberately rejects the first token with HTTP 401, then verifies token replacement, retry, and independent local-database pull/readback. It does not download/build software or contact Cloud. `scripts/local_sync_timeout_retry.py` separately covers timeout/network failure and retry. The iOS fresh-process test recorded in `docs/verification.md` is the OS-process restart evidence; neither host sync script claims that restart result.
