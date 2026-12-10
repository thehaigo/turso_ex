# ElixirDesktop iOS integration

## App dependency and runtime profile

Before using a local TursoEx checkout, run
`scripts/fetch-native-assets.sh` from its root. It verifies the pinned release
and materializes the archives in the existing asset-package paths. This is not
needed when using already-provisioned asset packages.


Hex limits a compressed package to 16 MiB, while each Rust iOS archive compresses to about 14.9 MiB. The native artifacts therefore live in separate asset-only Hex packages. The app must depend on turso_ex, turso_ex_ios_device, and turso_ex_ios_simulator before packaging its iOS runtime. The runtime task reads each archive and its checksum from the matching dependency directory under RUNTIMES_APP_ROOT/deps.

Add this marker to the generated app root:

    format=1
    database=turso
    nifs=turso_ex

The app dependencies include:

    {:turso_ex, "~> 0.1"},
    {:turso_ex_ios_device, "~> 0.1", runtime: false},
    {:turso_ex_ios_simulator, "~> 0.1", runtime: false}

Run:

    RUNTIMES_APP_ROOT=/path/to/app mix package.ios.runtime

The Turso profile selects ios-arm64 and iossimulator-arm64. It omits x86_64 Simulator because no package provides that archive. The task verifies each asset package checksum and arm64 architecture, copies the archive into the target runtime input tree, then supplies it to OTP's --enable-static-nifs configuration. Missing or changed artifacts fail the task; it does not compile the Rust source or invoke Cargo.

## Static NIF loading

OTP's static NIF table associates the BEAM module atom Elixir.TursoEx.Native with the registered NIF entry. Rustler exports turso_ex_nif_init. OTP derives the static initializer symbol from the archive basename, so the runtime task stages the packaged libturso_ex.a as turso_ex.a before generating the static NIF table. The original Hex asset name and checksum remain unchanged. TursoEx.Native.load_nif/0 calls :erlang.load_nif/2; when the module is in OTP's static table, OTP selects that entry and does not need a dynamic .so on iOS.

An earlier app-level proof passed on the existing iPhone 16 Pro / iOS 18.5 Simulator (arm64), statically loading the NIF and completing disposable SQL/BLOB read-write. The consumer release was built without Cargo/Rustc. That archive predates the current Rust per-fetch SQL-timeout/cursor changes and is historical evidence only. For final source fingerprint a308a7d0b270db6e19c6a87c8293c67e4c1704b90f2385d3a5d3fdbdc2f1f2dd, a test-only runtime assembly replaced all 246 Rust archive members with the final packaged Simulator archive. A one-job Xcode arm64 Simulator link succeeded; the app binary has _erts_static_nif_tab and _turso_ex_nif_init, and vtool reports IOSSIMULATOR, minOS 17.4. The corrected test harness completed SQL create/insert/select, a 4-byte BLOB readback, close, reopen, second read, and close on the existing iPhone 16 Pro Simulator. A separate app process then opened the same preserved data-container DB and read the same committed ID/BLOB using a SELECT-only data query; managed connection startup also applied its connection-local foreign-key PRAGMA. The seed and verify PIDs differed, and the main database plus WAL were retained as evidence. No TursoEx library or native archive change was needed. The production mix package.ios.runtime task and liberlang.xcframework rebuild remain unverified.

The physical iOS device remains unverified because no device was connected. Cross-compilation and archive metadata are not substitutes for that run.

The previous Simulator smoke used the then-current simulator archive (package SHA-256 39f0c89267fb937a7c93a3845401a41337a0eccb59745cc867f2b4dd07effc83; inner static archive SHA-256 4b7a8aadff73f9f5fccfe561067b153f0ace7d8fa98600e069f7bc1da8f1ccb8). Its linked test-only OTP archive SHA-256 was 68d6b78993593d2e4eeaf9f875031184f686af90d6407470fda31c266e6fe09e. The final-source asset archives are device bc35ecbb09c2ec2917b1cbd90bf0007c7651df91ccd0b69104a9d16f5c1478bc and Simulator aadf1a652db62e968b0836ede704ad7c196a77df030d304486ae98f1d0d207ad. The 2026-10-13 corrected harness result is recorded above. The separate 2026-10-11 IEx/reload probe reached the target prompt but its first snapshot request failed with target_request_send_failed; no retry was made. Production runtime integration and physical-device execution remain unverified.

## iOS release payload and host-NIF pruning

ElixirDesktop's generated iOS `native/ios/run_mix` runs this cleanup automatically after `mix release` succeeds and before `app.zip` is created. It removes only the host-built regular file `lib/<app>/priv/native/libturso_ex.so`; the source package's macOS NIF remains available for host development.

For a consumer that creates a release manually, run this from the app root before packaging:

    MIX_ENV=dev MIX_TARGET=ios mix desktop.ios.release_assets --release-dir /path/to/release

The task is provided by `desktop_setup`. It accepts only `MIX_TARGET=ios`; non-iOS targets do not prune. The supplied release root and its `lib` child must be real directories. Every application directory, `priv`, and `native` component on a candidate path must also be a real directory, and the matching Turso NIF must be a regular file. Symlinks at any of those locations are refused. The task preflights all candidates before deleting any, so a symlink anywhere in the release scan prevents partial pruning. It fails closed on unexpected file types and does not invoke Cargo or use a source fallback.

The iOS `run_mix` already excludes `.so` files from `app.zip`; this cleanup also removes the unused Turso host artifact from the staged raw release. Other native assets and the static `.a` archive are not removed by this task.

## Current scope

- The package contains arm64 iOS device and arm64 iOS Simulator archives, each built with minimum OS 17.4.
- Runtime consumers on those supported iOS targets do not need Rust or Cargo. The local package-tree consumer release confirms this path. The root package also includes native source for development; unsupported platforms are not claimed to be Cargo-free.
- ElixirDesktop runtime integration is limited to the assigned iOS runtime task and does not add Android archives.
- RUNTIMES_APP_ROOT must point to the app's generated project root, not to the turso_ex dependency directory.
- The production runtime task, full liberlang.xcframework rebuild, and physical-device NIF run remain pending.

## 2026-10-17 — refreshed archive status

The latest source fingerprint is `2c986f70d4371d8e79a2dd9bab3ef4d7663af4c3e3ef921726ea71593f023dbc` (Cargo.lock SHA-256 `19fa166344d5deea998411d4f1b17f5f22187b64bb7808e2f4470dc61f2768ac`). The iOS device archive SHA-256 is `1f1b59303533d7137ebbdd37a0f93d0a5c927987ff47dc1a9821768b93c344c5`; the iOS Simulator archive SHA-256 is `36fdeb988ca59dd536be221382f54265402ada58f271ef2a5eb6ad3497efc2bd`. Their Hex asset tar checksums are `ac0234dc2f77c092a0edc4e64736abafe89c45ec64552e068bc7571e744eedef` and `f7d73b656608a8f1b0cdd55b3d8d1005d3808ffe359a80b21a8daeff8adc86ff`, respectively. The manifests and archive bytes agree; both archives are arm64, with iOS minimum 17.4.

These checksum/build checks do not establish current-source NIF loading in an ElixirDesktop app. The only app-level Simulator proof is for an earlier source fingerprint. The current-source app smoke, production `mix package.ios.runtime` / `liberlang.xcframework` path, and physical iPhone NIF run remain pending. The host Hex package consumer can run with Cargo and Rustc absent, but the supported iOS consumer app path is not yet verified without Rust/Cargo. Do not boot another Simulator; use only the existing approved Simulator after the shared runtime owner releases the tree and a low-load slot is available.
