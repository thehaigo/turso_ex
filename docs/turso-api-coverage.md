# Turso 0.8.2 Rust API と TursoEx の公開範囲

## 要約

TursoEx は公式Rust crateの公開API全体をElixirへ移植する互換driverではなく、ローカルSQL・Ecto/DBConnection・限定された同期経路を持つ薄いNIF driverである。通常のSQL CRUD、基本的なトランザクション、選択したEcto schema/migration操作は使える。一方、Rust高位API自体にある batch/prepared-statement/metadata と sync 統計・checkpoint・partial-sync設定の多くは、基準時点のTursoEx APIに対応する公開入口がない。

未実装wrapperとして扱わない項目もある。`EXPLAIN [QUERY PLAN]`、engineが実装するPRAGMA、SQL関数は通常のSQL経路で要求できる。JSON/vector等は該当関数・compile featureがそのengine buildに存在する場合にSQLから呼べる。SQLから使えるものに対し、同じ機能名のElixir関数を追加する必要はない。

## 固定した upstream とレビュー範囲

- 対象は crates.io の `turso = 0.8.2`。公開crateに同梱の `.cargo_vcs_info.json` は upstream commit `5c168be5ef6a32ac966daf5983502a4f694b37ad`、VCS内のRust binding位置を `bindings/rust` と記録している。`Cargo.lock` のregistry checksumは `a2ebd8a76c2b005a9f42de15e0fe232cd9c17d7c8acb571ddfa294e6c9fa1e44`。Cargo feature `sync` が明示的に有効で、crate defaultの `mimalloc` と `fts` も有効。
- 公式APIの根拠は固定commitの [`bindings/rust/src/lib.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/bindings/rust/src/lib.rs)、[`connection.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/bindings/rust/src/connection.rs)、[`transaction.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/bindings/rust/src/transaction.rs)、[`rows.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/bindings/rust/src/rows.rs)、[`sync.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/bindings/rust/src/sync.rs)。低位APIは同commitの [`sdk-kit`](https://github.com/tursodatabase/turso/tree/5c168be5ef6a32ac966daf5983502a4f694b37ad/sdk-kit) と [`sync/sdk-kit`](https://github.com/tursodatabase/turso/tree/5c168be5ef6a32ac966daf5983502a4f694b37ad/sync/sdk-kit) を参照した。
- TursoExの基準manifestは2026-10-13 16:57 JST時点の19ファイル、SHA-256 `d857c78fec01186604958195372d82a9d8ee2d5d772566f42dcd34b90dfbe7cf`。manifestは `/tmp/turso-api-coverage-snapshot.tsv` に置いた。別タスクが進行中のため、このmanifest取得後に `lib/turso_ex.ex`、`connection.ex`、`native.ex`、`sync_deadline.ex`、`native/turso_ex/src/lib.rs`、`Cargo.lock` と `native/turso_ex/vendor/turso/src/connection.rs` の変更を確認した。したがって進行中6機能は基準時点の不足と混同せず、後述の別表にした。
- Cargo.tomlは `vendor/turso` を `[patch.crates-io]` で使う構成。監査した upstream truth はregistry公開ソースである。レビュー中に見つけたvendored `connection.rs` の追加差分は `interrupt` と `set_query_timeout` のforwardingで、公式高位crate 0.8.2に元からあるAPIとは扱わない。この差分と6機能の完成・検証状態は本API棚卸しの受入対象外。
- この監査はソースと文書の読み取りが中心。Rust build、Hex build、実DB、cloud sync、credential、Simulator/実機を実行していない。APIが公開されている事実を、TursoEx経由の動作やクラウド同期成功の証明へ拡大しない。

## 5層の分類

### 1. 公式Rust高位crate `turso` の公開API

| API領域 | v0.8.2の公開面 | 基準時点のTursoExとの関係 |
| --- | --- | --- |
| local Builder / Database | `Builder::new_local`, `build`, `Database::connect`。Builderには `read_only`、`with_io` / `with_io_impl`、`with_encryption` / `experimental_encryption`、attach/custom types/generated columns/index method/materialized views/vacuum/multiprocess WAL/without-rowid/MVCC checkpoint等のfeature togglesがある。 | TursoExは通常pathからDBを開く入口に絞る。read-only、独自I/O/VFS、local at-rest encryption、個々のexperimental engine featureをElixir設定として選ぶ入口は基準時点で見当たらない。`experimental_triggers` と `experimental_strict` は当該ソースでは引数を使わず、builderを変えないstub。 |
| Connection | `query`, `execute`, `execute_batch`, `batch`, `transactional_batch`, `prepare`, `prepare_cached`, `pragma_query`, `pragma_update`, `last_insert_rowid`, `cacheflush`, `is_autocommit`, `busy_timeout`。 | 通常SQLとtransaction経路はある。公開Elixir面にはRust batch/transactional_batch、prepare/cache API、cacheflush/autocommit、busy_timeoutの1:1 wrapperがない。local `Connection`に名前付きcheckpoint methodもないが、engine対応のcheckpoint PRAGMAはSQL経路で使える。remote sync `Database::checkpoint`とは別操作である。busy timeoutは進行中6機能に含まれるため基準時点との差分として扱う。 |
| Statement / Rows | Statementの再利用query/execute、positional/named parameter、column count/name/index/declared type/metadata、reset、change count、query_row。`Rows::next` は非同期で1行ずつ読み出す。 | 基準時点のNIFはSQLを実行し、query結果全体をBEAM値の行配列へ読み切って返す。Rust Statementの独立resource、statement cache、declared typeなどrich metadata、逐次RowsはTursoExの公開面にない。逐次stream wrapperは進行中6機能の対象。 |
| Transactions | deferred/immediate/exclusive transaction、nested savepoint、commit/rollback/finish、drop behavior。 | Ecto/DBConnectionがSQL transaction命令で基本transaction/savepointを提供する。Rust `Transaction`型やbehavior/drop-policyを直接Elixirへ公開してはいない。 |
| Batch | `batch`は複数statementを実行し、`transactional_batch`は一括rollbackを含むtransaction batch。`BatchResult`はcolumns/rows/affected rows/last rowidと、任意のread/write/time metric accessorを持つ。 | バッチAPIは未公開。さらにv0.8.2のembedded `BatchResult` constructorは `rows_read`、`rows_written`、`query_duration_ms` をいずれも `None` に設定する。高位のmethod名だけを追加してメトリクス値が取れると約束しない。 |
| Sync Builder | `sync::Builder::new_remote(path)`, remote URL、static tokenまたは `with_auth_token_fn`、client name、long-poll timeout、`bootstrap_if_empty`、experimental partial-sync options、remote encryption cipher/key、logical-MVCC pull、複数engine feature toggle。`build` はsync `create()`を実行する。 | TursoExはremote URL/tokenを受けてsync DBを開き、基準時点では空ローカルDBの自動bootstrapを `false` にしていた。client name、long-poll、partial bootstrap/segment/prefetch、remote encryption、logical-MVCCのElixir設定は未公開。 |
| Sync Database | `push`, `pull`, `checkpoint`, `stats`, `connect`。partial bootstrap strategyはPrefixまたはQuery、PartialSyncOptsはstrategy/segment size/prefetch。statsはCDC operation数、WALサイズ、last pull/push時刻、revision、network bytes等を含む。 | TursoExは単一 `sync` 経路にまとめ、NIFでpull→pushの順に呼ぶ。独立push/pull/checkpoint/stats/partial-bootstrap操作をElixir利用者に公開していない。 |

**同期の認証・bootstrap上の注意:** Rustの `with_auth_token_fn` callbackは各HTTP requestの前に呼ばれる。Rust高位の `Database` 自体にはtoken setter/refresh methodがない。TursoEx側の `update_token` はcallbackが参照するtokenを差し替えるための独自bridgeで、Rust標準methodではない。build時のcreateと `bootstrap_if_empty(false)` の組み合わせは、起動時の初回remote bootstrapを避けるための経路だが、ここではoffline起動や後日の認証syncの実機成功までは検証していない。

### 2. 公開されているが高位driverに包まれていないRust SDK-kit API

`turso_sdk_kit 0.8.2` の `rsapi` は公開Rust APIだが、高位 `turso::Connection` が保持するSDK connection fieldはprivateで、これらのmethodは高位driverからforwardされていない。利用するRustアプリは通常、自身のCargo dependenciesにSDK-kitを加える必要がある。Hex利用者に直接公開されるElixir APIでもない。

- `TursoConnection`: `interrupt`、`set_query_timeout` / `get_query_timeout`、busy timeout、autocommit/last rowid、prepare-single/first/cached、close/cacheflush。
- statement lifecycle: positional/named binding、parameter name/count/index、step/execute/run-IO、reset/finalize、row values、column metadataと詳細type情報。
- 接続拡張: external scalar/aggregate function、collationの登録/解除、extension loadingのenable/load。
- Database / I/O: SDKが公開する低位のopen/connectとcustom I/O/backend操作。
- sync SDK: raw `create/open/connect/stats/checkpoint/push_changes/wait_changes/apply_changes` とasync I/O queue。`TursoDatabaseSyncConfig`には `push_operations_threshold` と `pull_bytes_threshold` があるが、Rust高位 `sync::Builder::build` は両方を `None` に固定する。

低位SDKの `close` safetyは呼出側が進行中操作の不存在を保証する設計である。これをElixirへ直接透過するだけでは、OTP resource寿命の安全性は解決しない。

### 3. engine coreの低位API

高位crateは [`turso_core`を`turso::core`としてpublic re-export](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/bindings/rust/src/lib.rs#L68)している。このため「core機能はすべて非公開」と分類するのは誤り。固定commitの[core `lib.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/core/lib.rs)、[`connection.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/core/connection.rs)、[`statement.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/core/statement.rs)、[`incremental_blob.rs`](https://github.com/tursodatabase/turso/blob/5c168be5ef6a32ac966daf5983502a4f694b37ad/core/incremental_blob.rs)にはincremental `Blob`、statement metrics/status、progress handler、低位checkpoint primitiveがある。ただし、これらは通常の高位driver surfaceとは異なり、coreの型・lifecycleを直接扱うAPIで、TursoExのElixir resourceとしては基準時点で公開されていない。低位coreの可視性を安定した利用者向けwrapper契約と同一視しない。

`BatchResult`のread/write/duration accessorとcore `Statement`のstatus metricは別物。前者のembedded valueはv0.8.2で`None`のため、core側にmetrics機能があることからbatch reportに値が入るとは推論できない。

### 4. 他言語SDK固有の入口

ここではJS SDKの`transform`、`remoteWrites`、URLを動的に決めるcallbackを、固定commitのRust高位APIに存在するものとして扱わない。Rust sync高位APIにはstatic remote URL、token callback、push/pull操作はあるが、これらJS option名と同一の設定面は確認できない。JS SDK側での意味・保証はこのRust API棚卸しの範囲外であり、同等Rust機能があるとも、全SDKでの不存在とも断定しない。

### 5. 既存SQL / PRAGMAで到達できる機能

Rust高位 `Connection::query/execute` とTursoExのraw SQL経路が利用できるため、次は固有のElixir関数がなくてもSQLから要求できる。実行可否は当該engine version、ビルドfeature、SQL文の制約に従う。

- query plan: `EXPLAIN` / `EXPLAIN QUERY PLAN`
- engine対応のPRAGMA: journal/cache/foreign key/checkpoint等の設定・参照
- SQL関数・演算子: JSON/vector等、当該buildに実装・有効化されたもの
- 通常のSQL DDL/DML、CTE、`RETURNING`などengineがサポートする構文

`load_extension()`だけは例外扱いに注意する。SQL関数呼出しの可否はSDKの `enable_load_extension` gateにも依存し、raw SQL APIがあるだけでextension loadが有効になるとは限らない。

## Ecto / DBConnectionで保証する範囲

これはRust crateの機能ではなくTursoExのElixir adapterの範囲。

- 型のDDL mapping: `id/serial/bigserial/integer/bigint`は`INTEGER`、booleanも`INTEGER`、string/date/time/datetime系は`TEXT`、floatは`NUMERIC`、binaryは`BLOB`、decimalは`DECIMAL(precision,scale)`。array/map/uuid/binary_idの一部は設定により`TEXT`または`BLOB`へ保存する。
- Codec: booleanは0/1、JSON/mapは設定したJSON library（既定Jason）でencode/decode、Decimalは文字列表現、date/time/datetimeはISO-8601または設定されたtext形式を使う。DDLのsize/precision等は通常無視し、DECIMALが例外。Turso/SQLiteの宣言typeは強いschema coercionを意味しない。
- Query: adapterはSQLite互換dialectでEcto SQLを生成し、select/insert/update/delete/CTE/`RETURNING`等の一般操作をquery/executeへ渡す。これはPostgreSQL等のEcto SQL全機能保証ではない。複数結果queryは非対応。
- Streaming: 基準snapshotではDBConnection cursor callbackとEcto `stream/4` は非対応（進行中6機能の一項目）。今のcheckoutでstreamが存在する場合も、ここでの基準との差分として扱う。
- Migration: DDL transactionをサポートする宣言がある。基準時点の `lock_for_migrations` は`fun.()`をそのまま呼ぶだけで、並列migrationを排他しない。migration lockは進行中6機能の一項目。
- schema dump/load: `sqlite3` CLIを起動する経路があり、Hex依存解決だけではその外部binaryを配布しない。

## 別タスクで進行中の6機能

以下は基準時点の未提供機能として数えず、別タスクが変更中のため状態を分離する。レビュー中に関係source/lock/vendorファイルのhashが変わった。現時点のdiffを完成済み・正しい・公開済みとは判定しない。

| # | 進行中の項目 | upstream側の位置づけ | 棚卸しでの扱い |
| --- | --- | --- | --- |
| 1 | SQL query timeout | `turso_sdk_kit::TursoConnection`にpublic、upstream高位`Connection`から未forward | SDK-kit専用機能とbaseline欠落を記録。vendored高位crate forwardingを含む実装は別タスク |
| 2 | SQL interrupt/cancel | `turso_sdk_kit::TursoConnection::interrupt`にpublic、upstream高位から未forward | 同上。cancel semantics/cleanup検証は別途必要 |
| 3 | connection closeと進行中操作の安全性 | SDK-kitのclose safetyはcaller側の排他責任 | OTP/NIF resource寿命はTursoEx独自要件。高位crate API対応の有無だけでは合否を出さない |
| 4 | incremental stream / cursor | Rust高位 `Rows::next` はpublic。TursoExがNIF cursorを公開するかは別問題 | 初期TursoExは全行buffering。stream adapter改修・backpressure検証は別タスク |
| 5 | configurable busy timeout | Rust高位`Connection::busy_timeout`にもSDK kitにもpublic methodあり | 基準時点TursoExにない。別タスクの設定名/default/error対応を照合対象外とする |
| 6 | migration mutual exclusion | Turso Rust SQL engineのAPIではなく、Elixir/Ecto adapter・filesystemの責務 | 初期adapterはlock no-op。複数process/platformでの排他保証は別検証 |

## 優先度と利用価値

1. **Trareco向けの直接価値:** 一般SQL CRUD、既存Ecto schema/query、transaction、offline local DB、認証後syncはTursoExの中核。sync成功・failure回復・token rotationを含む実運用保証は本棚卸しからは証明されない。進行中のtimeout/cancel・busy timeout・stream・migration lockは、今回の基礎API一覧では未検証。
2. **汎用Hexの高い価値:** Rust high-levelに既にあるprepared/cache API、transactional batch、incremental rowsを安定したElixir contractとして必要最小限に写すこと。raw SQLだけで足りる機能は追加しない。6項目の進行中実装を先に固め、APIの重複を避ける。
3. **要件がある場合の追加候補:** high-level sync stats/checkpoint/個別push/pull/partial-sync設定とclient/long-poll設定。これらはバックグラウンド同期の可視性・データ量・ネットワーク制御に直結するため、Trarecoの診断/UX要件があるとき優先度を上げる。
4. **汎用だが後順位:** local readonly/encryption/custom IO、SDK UDF/collation/extension gate、core progress handler/metrics/incremental blob。実装面・安全なresource契約が広くなり、対象アプリで要件が確認されるまで必須Hex APIとみなさない。
5. **wrapper不要:** `EXPLAIN`, PRAGMA, SQL JSON/vector functions等、通常SQLから使える機能は利用例とengine support条件をdocumentする。直接Rust methodと同名のElixir関数は作らない。

## 結論

TursoExを「Turso Rust crateのElixir移植/完全feature parity」と説明するのは不正確。現実的な説明は「0.8.2 engineを使う、ローカルSQL/Ectoと限定的なremote syncを提供するElixir/NIF driver」。高位 Rust APIで既に安定した使い勝手を持つ batch/cache/row streaming とsync可視性・調整ノブが主な一般化余地である。SQLで表現できる機能はraw SQLを利用し、SDK-kit/coreのみの機能は低位lifecycleを含む別APIとして評価する。Hex公開、cloud同期、Android/iOS実機での互換性や全Ecto互換性はこの資料の受入対象に含めない。

## 2026-10-13 — scoped implementation update

The baseline above is retained as a source/API snapshot. The following four scoped gaps have since been implemented in the working tree and have focused disposable-fixture coverage: operation-scoped SQL timeout/interrupt and recovery; incremental bounded read-only Ecto streams; configurable connection busy timeout; and file-backed OS migration locking. This does not imply general API parity: prepared-statement/batch APIs, full stream grammar, all Ecto behavior, and broad result-memory bounds remain outside the wrapper contract. See `docs/verification.md` for current evidence and the final-source binary/package status.
