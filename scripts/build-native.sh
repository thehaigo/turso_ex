#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
crate="$root/native/turso_ex/Cargo.toml"
target=${1:-host}

case "$target" in
  host)
    cargo build --manifest-path "$crate" --release
    built="$root/native/turso_ex/target/release/libturso_ex.dylib"
    [ -f "$built" ] || built="$root/native/turso_ex/target/release/libturso_ex.so"
    mkdir -p "$root/priv/native"
    cp "$built" "$root/priv/native/libturso_ex.so"
    if [ "$(uname -s)" = "Darwin" ]; then
      codesign --force --sign - "$root/priv/native/libturso_ex.so"
      codesign --verify --strict "$root/priv/native/libturso_ex.so"
    fi
    ;;
  aarch64-apple-ios|aarch64-apple-ios-sim)
    IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET:-17.4} \
      cargo build --manifest-path "$crate" --release --target "$target"
    package=ios-device
    [ "$target" = aarch64-apple-ios-sim ] && package=ios-simulator
    destination="$root/native-assets/$package/priv/native/ios/$target"
    mkdir -p "$destination"
    cp "$root/native/turso_ex/target/$target/release/libturso_ex.a" "$destination/libturso_ex.a"
    ;;
  *)
    echo "unsupported target: $target" >&2
    exit 2
    ;;
esac
