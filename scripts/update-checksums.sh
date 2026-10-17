#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

cd "$root"

write_manifest() {
  package_root=$1
  manifest="$package_root/priv/native/SHA256SUMS"

  if [ "$package_root" = "$root" ]; then
    (cd "$package_root" &&
      find priv/native -type f ! -path 'priv/native/ios/*' ! -name SHA256SUMS -print | LC_ALL=C sort | while IFS= read -r file; do
        shasum -a 256 "$file"
      done) > "$manifest"
  else
    (cd "$package_root" &&
      find priv/native -type f ! -name SHA256SUMS -print | LC_ALL=C sort | while IFS= read -r file; do
        shasum -a 256 "$file"
      done) > "$manifest"
  fi
}

write_manifest "$root"
write_manifest "$root/native-assets/ios-device"
write_manifest "$root/native-assets/ios-simulator"
