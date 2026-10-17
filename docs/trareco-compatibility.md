# Trareco compatibility matrix

This is a disposable-harness compatibility check, not an adapter switch or a production Trareco run. The source inventory was read-only. The harness copied actual Trareco migrations/schema/context code to `/tmp`, started a test Repo against fresh synthetic Turso databases, and did not read or alter the live database.

## Evidence by area

| Trareco source area | Operations observed in source | Exercised with TursoEx | Status / boundary |
| --- | --- | --- | --- |
| `accounts`, `accounts/user_token` | user insert, token join/query, token insert, password update/expired-token transaction | session token insert/readback, password update and expired token retrieval/delete through actual Repo functions | PASS for Repo behavior. Harness used a test-only Pbkdf2 stub, so password hashing/verification is not covered. |
| `folders`, `spots` | windowed folder listing, joins, association preload, exists?, insert and delete transaction | create folder/spot, association conflict policy, window query, joined preload, exists?, folder delete and join cleanup | PASS for exercised paths. |
| `inventory` | nested preloads, joins, projections, aggregates, association transaction, item usage | actual item/set/usage CRUD, nested preload, counts, route association transaction, joined lookups and item update | PASS for exercised paths. |
| `loggers` | route/checkpoint/position/expense writes, joins, subqueries, aggregates, fragments, dynamic filters | route/checkpoint/position/expense CRUD, expense totals, route stats with join/subquery/group/coalesce and lower/LIKE fragment | PASS for exercised paths. |
| `sync/outbox`, `sync/local_changes` | outbox creation, pending list, failure/applied transitions | actual Outbox record and LocalChanges pending/failed/applied functions | PASS for local synthetic state. |
| `sync/initial_pull` | primary-key upsert using `:replace_all_except`; join upsert with selected replace fields | actual conflict policies were exercised with corresponding actual schemas and fields | PARTIAL: policy and Repo path passed; full authenticated InitialPull orchestration is unverified. |
| `local_identities`, `local_data` | additional Repo and platform/file paths | migration schemas loaded; full context APIs not exercised | NOT VERIFIED. Some local identity code is tied to app config and SQLite-specific exception branches. |
| migrations | 32 numbered migrations | all 32 actual files run on a fresh DB; 17 tables and 32 migration rows | PASS. |

## Query/API inventory

The read-only source inventory found calls such as `all`, `all_by`, `delete`, `delete_all`, `exists?`, `get`, `get!`, `get_by`, `get_by!`, `insert`, `insert!`, `one`, `one!`, `preload`, `transaction`, `transact`, and `update`. It found no `Repo.insert_all/3`, `Repo.update_all/3`, or `Repo.stream/2`; these are not presented as Trareco source requirements. Conflict handling uses `Repo.insert` with `on_conflict` options.

Observed SQL/Ecto constructs include window `row_number()` and subqueries, inner/left joins, many-to-many and nested preloads, `where ... in`, dynamic order/limit/projection, `exists?`, `group_by`, distinct counts, `sum`/`coalesce`, and a `lower(...) LIKE` fragment. The NIF also maps the adapter's tagged `{:blob, binary}` parameter to the official Turso `Value::Blob` representation. A regression test covers CTE `UPDATE` and `DELETE` classification because treating all `WITH` statements as reads caused Ecto bulk operation counts to be wrong.

## Reproduce the bounded acceptance

The temporary script was `/tmp/trareco-turso-migrations.TLUyk4/run_context_acceptance.exs`. It used only synthetic values and a new path supplied via `TRARECO_TURSO_DB`. Expected markers are recorded in [the verification log](verification.md). The harness's test-only Pbkdf2 shim is not suitable for application security tests.

No compatibility result in this file authorizes switching the live Trareco adapter, opening an existing database, copying user rows, or claiming data migration parity.
