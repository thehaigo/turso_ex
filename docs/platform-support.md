# Native platform support

Status recorded 2026-10-13. A target is supported only after its packaged artifact is tied to the final Rust source hash, passes ABI/architecture/dependency checks, installs from an unpacked package without Cargo/Rust, and completes a DB open/SQL/type/BLOB/close smoke on that OS and CPU.

## Small target matrix

| OS | CPU / ABI | Native output | Status |
| --- | --- | --- | --- |
| macOS | Apple Silicon arm64 | dynamic NIF (priv/native/libturso_ex.so, Mach-O) | Existing artifact; rebuild against final source hash and rerun consumer smoke |
| iOS device | arm64 | static archive | Existing asset package; rebuild against final source hash and preserve |
| iOS Simulator | arm64 | static archive | Existing asset package; rebuild against final source hash and preserve |
| Linux GNU | x86_64 | dynamic NIF | Requested; no local target toolchain/runtime yet |
| Linux GNU | aarch64 | dynamic NIF | Requested; Docker Desktop exposes a local Linux ARM64 daemon, but no Rust build image or Rust target is installed |
| Windows MSVC | x86_64 | dynamic NIF DLL | Requested; no Windows VM, Windows host, or Windows cross-linker is available |
| Android | arm64-v8a / API 26+ | Rust static NIF archive linked into embedded OTP | Verified on Pixel_9_API_35 arm64 AVD, API 35; other ABIs and physical Android devices remain unverified |

This matrix does not claim Linux musl, Linux 32-bit, Windows ARM64, Android x86_64, Android armeabi-v7a, iOS x86_64 Simulator, or Apple Intel support.

## Build and distribution rules

- Record the native input fingerprint with Cargo.lock, target triple, toolchain versions, NDK revision (Android), artifact hash, and byte size. Format 2 narrows the fingerprint to `native/turso_ex`, excluding generated Cargo output and packaged assets; build and fingerprint scripts are recorded separately. This checkout has no Git metadata, so git diff and commit identity are unavailable.
- scripts/build-platform-target.sh builds only the requested target and writes the binary plus a text manifest and SHA256SUMS below /tmp/turso-ex-platform-build (or TURSO_NATIVE_OUTPUT_DIR). It uses cargo --locked and a separate CARGO_TARGET_DIR; it never edits Cargo.lock or installs the artifact into priv/.
- Format 2 manifests fingerprint only `native/turso_ex` build inputs, excluding Cargo's generated `target/` output and package outputs. Generated Hex metadata and tar files therefore cannot change an archive's input identity. They record separate hashes for the target build script and fingerprint script. `scripts/check-native-artifact-manifest.sh` verifies the input fingerprint, scripts, Cargo.lock, artifact checksum/size, and package checksum file; `scripts/test-native-artifact-manifest.sh` exercises generated-output exclusion and source-change detection.
- Format 1 manifests have a whole-checkout `source_tree_sha256` and remain legacy provenance records. `scripts/check-native.sh` verifies their package byte checksums, but they do not pass the format 2 input-provenance check until the packages are restamped and repacked.
- Linux GNU builds must run on a native Linux builder for the requested CPU. Record and test the chosen glibc baseline. Do not treat an aarch64 macOS cross-link or an ELF inspection as Linux execution evidence.
- Build Windows x86_64 on a native x86_64 Windows/MSVC host. A PE/DLL produced elsewhere does not prove it loads under the supported Windows runtime.
- Android uses Rust target aarch64-linux-android and NDK linker aarch64-linux-android26-clang. Its deliverable is libturso_ex.a, not a standalone .so.
- Package each new binary target separately until unpacked tar size is measured. Existing local root/device/simulator tar files are about 10.6/14.9/14.9 MB, so adding multiple large native binaries to one Hex package risks the 16 MiB package limit. These existing tars predate the in-progress source and are not final release artifacts.
- The root Mix package currently lists the macOS NIF, and TursoEx.Native.load_nif/0 resolves priv/native/libturso_ex. The target asset packages and loader selection need a coordinated mix.exs/lib change before Linux or Windows can be installed by consumers. Those shared files are outside this platform-only change.

## Android embedded-BEAM path and arm64 acceptance

The Android path is verified for **arm64-v8a on the Pixel_9_API_35 AVD (API 35)**. The packaged native archive is a prebuilt static NIF, embedded by OTP static-NIF registration into `liberlang.a` and then linked into JNI `liberlang.so`. Android API 26 is the archive's minimum target; runtime execution was checked at API 35.

The normal integration path now selects the checksum-backed `turso_ex_android_arm64` asset package, stages the archive for OTP's static-NIF configuration, namespaces the Turso Zstandard globals to avoid collisions with OTP's bundled Zstd symbols (including `g_debuglevel`), and records the original archive, transformed archive, and NDK tool provenance in the runtime manifest/build ID. `desktop_setup` accepts `database=turso,nifs=turso_ex`, the generated Bridge sets `RUSTLER_BEAM_LIBRARY_PATH` to `liberlang.so` before BEAM startup, and JNI symbol mangling is derived from the generated Java package name.

### Frozen build input and archive provenance

- Build-time Turso content-tree fingerprint: `4c75663fa65ebd0e00cbaa499eccc1d88c07ab9a26e0c44a30a18907f4fcd832`. `Cargo.lock` SHA-256: `19fa166344d5deea998411d4f1b17f5f22187b64bb7808e2f4470dc61f2768ac`.
- The build-time fingerprint identifies the frozen input snapshot (including the documentation state at that time). This acceptance text was updated after the archive build; it is a documentation update, not a new source/build fingerprint. The runtime manifest separately records the NIF input SHA and transformed output SHA, so this later documentation edit does not change artifact provenance.
- Input package: `turso_ex_android_arm64`, archive SHA-256 `325e94ef3e1b12b040f51c675980985ecb68c9c24794381179c481e4b8a5dc26`, 68,319,862 bytes.
- Namespaced archive: SHA-256 `ac78c4216fcdaaca9cecbe3b7bf39589c366939678288643aa3a723fecacd3a6`, 68,348,338 bytes; transform `turso-zstd-symbol-namespace-v1`, 552 symbols across 40 object members. The manifest records NDK 29.0.14206865 `llvm-ar`, `llvm-nm`, and `llvm-objcopy` paths and hashes.
- `liberlang.a`: SHA-256 `6a476e587d16e0037b041a30da365097f2aac030de991e25b14cbe48ef6a8d8d`, 87,763,756 bytes. Runtime build ID `b5f42ac13497b10b488c29d4e1c6cd084ba6315058272851f00fbe5e5e4c69db`; stage ID `9d599de44c00532d74501068809a9bb38884bcff4c397392857a5a84d4ccbaf6`. Preflight verified ABI arm64-v8a, OTP 28 / ERTS 16.2, profile `turso_ex`.
- APK `org.tursoex.smoke`: 61,149,089 bytes, SHA-256 `8eba2a7f97569b4ab396556dbb106c10a63c04bed5182893c471e68d595dd5bb`.

### Runtime acceptance result

The generated Android project was built through the normal generator, runtime stage/preflight, and Gradle APK flow. The APK was installed over the existing `org.tursoex.smoke` package with `adb install -r`; app data was retained. Event log records the prior app process PID 12265 stopped and a fresh process PID 13580 started on the approved AVD. From PID 13580, the NIF loaded and a read-only query returned the existing row `id=1, integer=42, text=android, BLOB=0001ff80`; the smoke then closed and reopened the database and repeated the query successfully. The existing database remained 4,096 bytes with its original modification time. No reseed, schema change, database write, uninstall, data clear, or AVD reset was performed.

The complete `runtimes` suite passed 96 tests and the complete `desktop_setup` suite passed 385 tests, each run sequentially with one ExUnit case at a time. Added coverage verifies invalid input hashes, mutated source archives, tampered transformed output hashes, preservation of non-Zstd Turso symbols, namespace tool provenance, and nested JNI package names containing underscores.

This result does not establish support for Linux, Windows, Android x86_64, Android armeabi-v7a, Android on physical hardware, or other unlisted ABIs. No cloud resources or paid environments were created. No Hex release, Git commit, or push was performed.

## Cargo target dependencies to verify

The pinned Turso 0.8.2 crate sources show that turso_sdk_kit defaults to encryption and pure-rust-crypto; the vendored turso crate does not disable those dependency defaults. Its sdk-kit dependencies also request turso_core features conn_raw_api, io_uring, and experimental_win_iocp. turso_core declares io-uring only under target_os=linux, so Linux builds need to exercise that feature path while Android and Windows builds must resolve their own target paths.

turso_core itself selects aegis with pure-rust on Android and macOS, and without that target-specific feature elsewhere. The sdk-kit default feature also enables turso_core/pure-rust-crypto, including for iOS. Both SDK kits have bindgen 0.69.5 as a host build dependency; the cross-build host needs libclang even when the target linker comes from the Android NDK. The Android arm64 release archive was rebuilt with `cargo --locked` from the frozen input fingerprint recorded above; Android dependency resolution and the static NIF link completed. Linux and Windows target dependency/link paths remain unverified.

## Verification after the core source is frozen

For every target, use the same source-tree hash in the artifact manifest, unpacked Hex package, and consumer smoke report.

1. Build with scripts/build-platform-target.sh and one matrix key.
2. Verify SHA-256, NIF init symbols, target architecture, and native dependencies (readelf/ldd for Linux, dumpbin for Windows, NDK llvm-readelf for Android).
3. Run mix hex.build --unpack for the root and per-target asset packages; record unpacked tar bytes and package hash.
4. Build a minimal consumer with PATH excluding cargo and rustc, then run DB open, create/insert/select, typed-value and BLOB round-trip, and close.
5. Run that smoke on each claimed target OS. A successful cross-build, ELF/PE inspection, or checksum alone is not runtime support evidence.

## Existing artifact inventory (interim snapshots, not a final-source manifest)

| Artifact snapshot | Bytes | SHA-256 | Check |
| --- | ---: | --- | --- |
| macOS arm64 host NIF, first observation | 26,342,304 | fc56eb08f6aad1c7cfc97fc4689da5b05dcfb078d4fc7e2e60d75b980344dc03 | Mach-O arm64; root SHA256SUMS expects 29812df5e88a60c6767874e3d6ddb89a2d86b26aa4994adf31b49ef4510625e4, so scripts/check-native.sh fails |
| macOS arm64 host NIF, later observation while source was still changing | Not captured | 84d2b087a50d43a3fdb99e1e9f51432370fb55c09fed22955fb54de478321167 | Also differs from the root SHA256SUMS value; no stable final digest is recorded |
| iOS device arm64 archive | 45,680,816 | dcfd4971e5003280e941b1cdbb87655902c229bc04b445cd31ea173558a9937f | arm64 and asset-package checksum passes |
| iOS Simulator arm64 archive | 45,543,264 | 4b7a8aadff73f9f5fccfe561067b153f0ace7d8fa98600e069f7bc1da8f1ccb8 | arm64 and asset-package checksum passes |

The three binaries above were observed while Rust source was still changing. Their integrity status is not evidence that they match the final source hash. Do not regenerate the root checksum from an interim binary; rebuild and update all Apple checksums after the source is frozen.

Existing tar sizes and SHA-256: root 10,647,552 bytes / e29315794a42a79c2a71394d1c887d7790524cf2e10dada7c64ec91e8f1814b7; iOS device 14,893,056 bytes / 6199a6d2aa1535e0abd828f2ac8b49efaccb41f935e6f1758e528f56ec23d47c; iOS Simulator 14,868,992 bytes / 39f0c89267fb937a7c93a3845401a41337a0eccb59745cc867f2b4dd07effc83. These archives also predate the in-progress source and must be regenerated before release.

## Environment findings and blockers

- This machine is Apple Silicon macOS 26.6 with Rust 1.99.0. Installed targets are aarch64-apple-darwin, aarch64-apple-ios, aarch64-apple-ios-sim, and (added with authorization) aarch64-linux-android.
- Docker Desktop 29.4.1 is available and its Linux daemon is aarch64. Pulling the official `rust:1.99.0` arm64 image failed with Docker daemon `no space left on device`; the Mac host still reported 483 GiB free. No image/cache cleanup was done. No Linux x86_64 VM, Windows VM, mingw, Zig, or QEMU compiler is installed.
- This checkout has no .github/ CI workflow, and no authorized existing Linux/Windows runner was available. No hosted runner or other cloud resource was created for this task.
- Android SDK platforms 33–36 and NDK 25.1 through 29.0 are present. NDK 29.0.14206865 provides the arm64-v8a API 26 toolchain used for the frozen-input static archive and OTP runtime build. The final local runtime/JNI/DB smoke passed on the existing Pixel_9_API_35 arm64 AVD at API 35; this does not cover physical Android hardware or additional ABIs.
- The pinned dependency sources expose the pure-rust-crypto, bindgen, and Linux-only io_uring paths documented below. Android dependency resolution, `cargo --locked` archive compilation, and the OTP static-NIF runtime link completed from the frozen input recorded above; Linux and Windows target builds remain unverified. No Cargo source or lockfile changes were made by this platform task.
- The authorized runtime smoke used only the already-existing Pixel_9_API_35 AVD. No Android IEx session was opened; no other AVD or physical device was used.
- Linux GNU builds/runtime smoke, Windows MSVC build/runtime smoke, Linux/Windows package unpacks, Android x86_64/armeabi-v7a and physical-device smoke, and other unlisted ABIs remain unverified. Android arm64-v8a is verified only at API 35 on the approved AVD.
