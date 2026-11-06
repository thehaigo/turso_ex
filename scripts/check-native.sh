#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

check_package() {
  package_root=$1
  manifest="$package_root/priv/native/SHA256SUMS"
  [ -f "$manifest" ] || { echo "missing native checksum manifest: $manifest" >&2; exit 1; }
  (cd "$package_root" && shasum -a 256 -c "priv/native/SHA256SUMS")
}

check_package "$root"

if [ -d "$root/native-assets" ]; then
  check_package "$root/native-assets/ios-device"
  check_package "$root/native-assets/ios-simulator"
  check_package "$root/native-assets/android-arm64-v8a"
fi
