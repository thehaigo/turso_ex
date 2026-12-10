# turso_ex_android_arm64

Prebuilt static Rustler NIF archive for Android `arm64-v8a` (`aarch64-linux-android`, API 26). This asset package is consumed by TursoEx Android runtime packaging; it is not an Elixir database adapter. Runtime consumers do not need Rust or Cargo.

The archive is built with the official Rust `turso` crate pinned to `=0.8.2` and the `sync` feature. `priv/native/SHA256SUMS` records its checksum, and `priv/native/native-artifact.manifest` records the frozen source and toolchain provenance.

From the source checkout root, run `scripts/fetch-native-assets.sh android-arm64-v8a` to restore the verified archive.

Maintainers can reproduce it from the TursoEx source checkout with an Android NDK installed:

```sh
ANDROID_NDK_HOME=/path/to/ndk CARGO_BUILD_JOBS=2 scripts/build-platform-target.sh android-arm64-v8a
```

The target linker uses Android API 26. The static archive is embedded into the Android BEAM runtime by the static NIF packaging flow.
