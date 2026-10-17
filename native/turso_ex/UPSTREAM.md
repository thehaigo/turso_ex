# Rust dependency provenance

- Engine: official `turso` crate, pinned to `=0.8.2` in Cargo.toml.
- Sync: explicit Cargo feature `sync`.
- Source tag: <https://github.com/tursodatabase/turso/tree/v0.8.2>.
- NIF bindings: Rustler `=0.38.0`.
- Do not substitute `libsql` or the legacy libSQL engine.
- Cargo.lock is the resolved transitive dependency and checksum record. Regenerate only with an explicit dependency review.

The package version pin and source tag were independently checked on 2026-10-09. The Cargo.lock and target binaries are still pending.
