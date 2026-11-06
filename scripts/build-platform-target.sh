#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo "usage: $0 macos-arm64|ios-device|ios-simulator-arm64|linux-x86_64-gnu|linux-aarch64-gnu|windows-x86_64-msvc|android-arm64-v8a" >&2
  exit 2
fi

root_override=$(printenv TURSO_EX_ROOT 2>/dev/null || true)
if [ -n "$root_override" ]; then
  root=$(CDPATH= cd -- "$root_override" && pwd)
else
  root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fi
crate="$root/native/turso_ex/Cargo.toml"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

sha256_stream() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum
  else
    shasum -a 256
  fi
}

key=$1
input_hash_before=$("$root/scripts/native-input-fingerprint.sh" "$root")
build_script_hash_before=$(sha256_file "$root/scripts/build-platform-target.sh")
fingerprint_script_hash_before=$(sha256_file "$root/scripts/native-input-fingerprint.sh")
source_artifact=

case "$key" in
  macos-arm64)
    triple=aarch64-apple-darwin
    artifact=libturso_ex.so
    source_artifact=libturso_ex.dylib
    kind=mach-o-dylib
    expected_host=$triple
    ;;
  ios-device)
    triple=aarch64-apple-ios
    artifact=libturso_ex.a
    source_artifact=$artifact
    kind=static-archive
    expected_host=
    ;;
  ios-simulator-arm64)
    triple=aarch64-apple-ios-sim
    artifact=libturso_ex.a
    source_artifact=$artifact
    kind=static-archive
    expected_host=
    ;;
  linux-x86_64-gnu)
    triple=x86_64-unknown-linux-gnu
    artifact=libturso_ex.so
    kind=elf-shared
    expected_host=$triple
    ;;
  linux-aarch64-gnu)
    triple=aarch64-unknown-linux-gnu
    artifact=libturso_ex.so
    kind=elf-shared
    expected_host=$triple
    ;;
  windows-x86_64-msvc)
    triple=x86_64-pc-windows-msvc
    artifact=turso_ex.dll
    kind=pe-shared
    expected_host=$triple
    ;;
  android-arm64-v8a)
    triple=aarch64-linux-android
    artifact=libturso_ex.a
    kind=static-archive
    expected_host=
    ;;
  *)
    echo "unsupported target: $key" >&2
    exit 2
    ;;
esac

if [ -z "$source_artifact" ]; then
  source_artifact=$artifact
fi

command -v cargo >/dev/null 2>&1 || { echo "cargo is required for maintainer builds" >&2; exit 1; }
command -v rustc >/dev/null 2>&1 || { echo "rustc is required for maintainer builds" >&2; exit 1; }
[ -f "$crate" ] || { echo "missing Cargo manifest: $crate" >&2; exit 1; }

host=$(rustc -vV | awk -F ': ' '$1 == "host" { print $2; exit }')
case "$key" in
  linux-*)
    [ "$host" = "$expected_host" ] || {
      echo "$key must be built in a native $expected_host Linux environment; current Rust host is $host" >&2
      exit 1
    }
    ;;
  windows-*)
    [ "$host" = "$expected_host" ] || {
      echo "$key must be built in a native x86_64-pc-windows-msvc environment; current Rust host is $host" >&2
      exit 1
    }
    ;;
  macos-*)
    [ "$host" = "$expected_host" ] || {
      echo "$key must be built in a native $expected_host environment; current Rust host is $host" >&2
      exit 1
    }
    ;;
  android-*)
    case "$host" in
      *-apple-darwin|*-unknown-linux-gnu) ;;
      *)
        echo "Android cross-build host must be macOS or Linux; current Rust host is $host" >&2
        exit 1
        ;;
    esac
    ;;
  ios-*)
    case "$host" in
      *-apple-darwin) ;;
      *)
        echo "iOS cross-build host must be macOS; current Rust host is $host" >&2
        exit 1
        ;;
    esac
    ;;
esac

target_libdir=$(rustc --print target-libdir --target "$triple")
[ -d "$target_libdir" ] || {
  echo "Rust target standard library is not installed: $triple" >&2
  echo "Install it with rustup target add $triple on the authorized build host." >&2
  exit 1
}

output_root=$(printenv TURSO_NATIVE_OUTPUT_DIR 2>/dev/null || true)
if [ -z "$output_root" ]; then
  temp_root=$(printenv TMPDIR 2>/dev/null || true)
  [ -n "$temp_root" ] || temp_root=/tmp
  output_root="$temp_root/turso-ex-platform-build"
fi

cargo_target_root=$(printenv CARGO_TARGET_DIR 2>/dev/null || true)
if [ -z "$cargo_target_root" ]; then
  cargo_target_root="$output_root/cargo-target"
fi
mkdir -p "$cargo_target_root"

ndk_version=none
ios_deployment_target=none
apple_sdk_version=none
xcode_version=none
linker_sha256=none
if [ "$key" = android-arm64-v8a ]; then
  ndk_root=$(printenv ANDROID_NDK_HOME 2>/dev/null || true)
  [ -n "$ndk_root" ] || ndk_root=$(printenv ANDROID_NDK_ROOT 2>/dev/null || true)
  [ -n "$ndk_root" ] && [ -d "$ndk_root/toolchains/llvm/prebuilt" ] || {
    echo "set ANDROID_NDK_HOME or ANDROID_NDK_ROOT to an installed NDK" >&2
    exit 1
  }

  ndk_bin=
  for candidate in "$ndk_root"/toolchains/llvm/prebuilt/*/bin; do
    if [ -x "$candidate/aarch64-linux-android26-clang" ]; then
      ndk_bin=$candidate
      break
    fi
  done
  [ -n "$ndk_bin" ] || {
    echo "NDK is missing aarch64-linux-android26-clang (Android API 26 target)" >&2
    exit 1
  }

  if [ -f "$ndk_root/source.properties" ]; then
    ndk_version=$(sed -n 's/^Pkg.Revision[[:space:]]*=[[:space:]]*//p' "$ndk_root/source.properties" | head -1)
  fi

  CARGO_TARGET_DIR="$cargo_target_root" \
  CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$ndk_bin/aarch64-linux-android26-clang" \
  CC_aarch64_linux_android="$ndk_bin/aarch64-linux-android26-clang" \
  AR_aarch64_linux_android="$ndk_bin/llvm-ar" \
    cargo build --manifest-path "$crate" --locked --release --target "$triple"
elif [ "$key" = ios-device ] || [ "$key" = ios-simulator-arm64 ]; then
  ios_deployment_target=$(printenv TURSO_IOS_DEPLOYMENT_TARGET 2>/dev/null || true)
  [ -n "$ios_deployment_target" ] || ios_deployment_target=17.4
  case "$ios_deployment_target" in
    *[!0-9.]*|.*|*.|*..*)
      echo "TURSO_IOS_DEPLOYMENT_TARGET must be a numeric version such as 17.4" >&2
      exit 1
      ;;
  esac
  if [ "$key" = ios-device ]; then
    sdk=iphoneos
    linker_variable=CARGO_TARGET_AARCH64_APPLE_IOS_LINKER
  else
    sdk=iphonesimulator
    linker_variable=CARGO_TARGET_AARCH64_APPLE_IOS_SIM_LINKER
  fi
  linker=$(xcrun --sdk "$sdk" --find clang)
  sdk_root=$(xcrun --sdk "$sdk" --show-sdk-path)
  apple_sdk_version=$(xcrun --sdk "$sdk" --show-sdk-version)
  xcode_version=$(xcodebuild -version | tr '\n' ' ')
  linker_sha256=$(sha256_file "$linker")
  env "$linker_variable=$linker" \
    SDKROOT="$sdk_root" \
    IPHONEOS_DEPLOYMENT_TARGET="$ios_deployment_target" \
    CARGO_TARGET_DIR="$cargo_target_root" \
    cargo build --manifest-path "$crate" --locked --release --target "$triple"
else
  CARGO_TARGET_DIR="$cargo_target_root" \
    cargo build --manifest-path "$crate" --locked --release --target "$triple"
fi

input_hash_after=$("$root/scripts/native-input-fingerprint.sh" "$root")
[ "$input_hash_before" = "$input_hash_after" ] || {
  echo "native build inputs changed during the build; discard this output and rerun after the inputs are frozen" >&2
  exit 1
}
build_script_hash_after=$(sha256_file "$root/scripts/build-platform-target.sh")
[ "$build_script_hash_before" = "$build_script_hash_after" ] || {
  echo "native build script changed during the build; discard this output and rerun after the scripts are frozen" >&2
  exit 1
}
fingerprint_script_hash_after=$(sha256_file "$root/scripts/native-input-fingerprint.sh")
[ "$fingerprint_script_hash_before" = "$fingerprint_script_hash_after" ] || {
  echo "native input fingerprint script changed during the build; discard this output and rerun after the scripts are frozen" >&2
  exit 1
}
input_hash=$input_hash_after
lock_hash=$(sha256_file "$root/native/turso_ex/Cargo.lock")
build_script_hash=$build_script_hash_after
built="$cargo_target_root/$triple/release/$source_artifact"
[ -f "$built" ] || {
  echo "build completed but expected artifact was not produced: $built" >&2
  exit 1
}

destination="$output_root/$key/${input_hash}-${build_script_hash}-${fingerprint_script_hash_after}"
[ ! -e "$destination" ] || {
  echo "refusing to overwrite existing artifact set: $destination" >&2
  exit 1
}
mkdir -p "$destination"
cp "$built" "$destination/$artifact"

artifact_hash=$(sha256_file "$destination/$artifact")
artifact_bytes=$(wc -c < "$destination/$artifact" | tr -d '[:space:]')
rustc_version=$(rustc --version)
cargo_version=$(cargo --version)
{
  printf 'format=2\n'
  printf 'platform=%s\n' "$key"
  printf 'target_triple=%s\n' "$triple"
  printf 'artifact=%s\n' "$artifact"
  printf 'artifact_kind=%s\n' "$kind"
  printf 'artifact_sha256=%s\n' "$artifact_hash"
  printf 'artifact_size_bytes=%s\n' "$artifact_bytes"
  printf 'native_inputs_sha256=%s\n' "$input_hash"
  printf 'build_script_sha256=%s\n' "$build_script_hash"
  printf 'fingerprint_script_sha256=%s\n' "$fingerprint_script_hash_after"
  printf 'cargo_lock_sha256=%s\n' "$lock_hash"
  printf 'rustc_host=%s\n' "$host"
  printf 'rustc_version=%s\n' "$rustc_version"
  printf 'cargo_version=%s\n' "$cargo_version"
  printf 'android_ndk_revision=%s\n' "$ndk_version"
  printf 'ios_deployment_target=%s\n' "$ios_deployment_target"
  printf 'apple_sdk_version=%s\n' "$apple_sdk_version"
  printf 'xcode_version=%s\n' "$xcode_version"
  printf 'linker_sha256=%s\n' "$linker_sha256"
} > "$destination/native-artifact.manifest"

(
  cd "$destination"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$artifact" native-artifact.manifest > SHA256SUMS
  else
    shasum -a 256 "$artifact" native-artifact.manifest > SHA256SUMS
  fi
)

printf 'Built %s for %s\n' "$artifact" "$triple"
printf 'Native inputs SHA-256: %s\n' "$input_hash"
printf 'Artifact: %s\n' "$destination/$artifact"
printf 'Manifest: %s\n' "$destination/native-artifact.manifest"
