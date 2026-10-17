# Upstream patch notes

This directory is the crates.io `turso` 0.8.2 source, whose Cargo VCS metadata pins upstream commit `5c168be5ef6a32ac966daf5983502a4f694b37ad` (`bindings/rust`). The only source change is in `src/connection.rs`: forwarding `interrupt` and `set_query_timeout` to the already-public `turso_sdk_kit::rsapi::TursoConnection` methods. It does not change engine or sync behavior. It exists because the top-level crate keeps its SDK-kit connection field private and does not currently forward those methods.

The canonical engine dependency remains Turso 0.8.2 with the explicit `sync` feature; no libSQL crate is used. See the registry source and its `Cargo.toml`/license for the exact upstream package.
