# turso_ex_ios_simulator

Prebuilt static Rustler NIF archive for the `aarch64-apple-ios-sim` target. This package is an asset dependency for `turso_ex`; it is not an Elixir database adapter by itself.

The archive is built with the official Rust `turso` crate pinned to `=0.8.2` and the `sync` feature. Its minimum iOS Simulator version is 17.4. `priv/native/SHA256SUMS` records the archive checksum.

From the source checkout root, run `scripts/fetch-native-assets.sh ios-simulator` to restore the verified archive.

From the TursoEx source checkout, build it with:

```sh
CARGO_BUILD_JOBS=2 scripts/build-native.sh aarch64-apple-ios-sim
sh scripts/update-checksums.sh
```

Apps consume the packaged archive through ElixirDesktop's iOS static NIF runtime task. Runtime consumers do not need Rust or Cargo.
