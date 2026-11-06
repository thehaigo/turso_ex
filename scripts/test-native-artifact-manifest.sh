#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
tmp_root=$(mktemp -d "/tmp/turso-native-manifest-test.XXXXXX")
trap 'rm -rf "$tmp_root"' EXIT HUP INT TERM

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

fixture="$tmp_root/source"
package="$fixture/native-assets/android-arm64-v8a/turso_ex_android_arm64-0.1.0"
crate="$fixture/native/turso_ex"
artifact="$package/priv/native/android/aarch64-linux-android/libturso_ex.a"
mkdir -p "$crate/src" "$crate/vendor/turso/src" "$crate/target" \
  "$package/priv/native/android/aarch64-linux-android"

printf 'package = "fixture"\n' > "$crate/Cargo.toml"
printf 'version = 4\n' > "$crate/Cargo.lock"
printf 'pub fn open() {}\n' > "$crate/src/lib.rs"
printf 'pub fn sync() {}\n' > "$crate/vendor/turso/src/sync.rs"
printf 'compiled output\n' > "$crate/target/libturso_ex.a"
printf 'generated package metadata\n' > "$package/hex_metadata.config"
printf 'static archive fixture\n' > "$artifact"

initial_hash=$("$script_dir/native-input-fingerprint.sh" "$fixture")
printf 'changed generated output\n' > "$crate/target/libturso_ex.a"
printf 'changed generated package metadata\n' > "$package/hex_metadata.config"
unchanged_hash=$("$script_dir/native-input-fingerprint.sh" "$fixture")
[ "$initial_hash" = "$unchanged_hash" ] || {
  echo "generated files changed the native-input fingerprint" >&2
  exit 1
}

printf 'pub fn open() { /* changed */ }\n' > "$crate/src/lib.rs"
changed_hash=$("$script_dir/native-input-fingerprint.sh" "$fixture")
[ "$initial_hash" != "$changed_hash" ] || {
  echo "Rust source change did not change the native-input fingerprint" >&2
  exit 1
}

artifact_hash=$(sha256_file "$artifact")
artifact_size=$(wc -c < "$artifact" | tr -d '[:space:]')
lock_hash=$(sha256_file "$crate/Cargo.lock")
{
  printf 'format=2\n'
  printf 'platform=android-arm64-v8a\n'
  printf 'target_triple=aarch64-linux-android\n'
  printf 'artifact=libturso_ex.a\n'
  printf 'artifact_kind=static-archive\n'
  printf 'artifact_sha256=%s\n' "$artifact_hash"
  printf 'artifact_size_bytes=%s\n' "$artifact_size"
  printf 'native_inputs_sha256=%s\n' "$changed_hash"
  printf 'cargo_lock_sha256=%s\n' "$lock_hash"
} > "$package/priv/native/native-artifact.manifest"
if command -v sha256sum >/dev/null 2>&1; then
  (cd "$package" && sha256sum \
    priv/native/android/aarch64-linux-android/libturso_ex.a \
    priv/native/native-artifact.manifest > priv/native/SHA256SUMS)
else
  (cd "$package" && shasum -a 256 \
    priv/native/android/aarch64-linux-android/libturso_ex.a \
    priv/native/native-artifact.manifest > priv/native/SHA256SUMS)
fi

"$script_dir/check-native-artifact-manifest.sh" "$package" "$fixture" >/dev/null
printf 'tampered archive\n' >> "$artifact"
if "$script_dir/check-native-artifact-manifest.sh" "$package" "$fixture" >"$tmp_root/archive-check.log" 2>&1; then
  echo "manifest check accepted a changed archive" >&2
  exit 1
fi
grep -q 'artifact SHA-256 does not match' "$tmp_root/archive-check.log" || {
  cat "$tmp_root/archive-check.log" >&2
  echo "manifest check failed for an unexpected artifact reason" >&2
  exit 1
}
printf 'static archive fixture\n' > "$artifact"

printf 'Rust source change\n' >> "$crate/src/lib.rs"
if "$script_dir/check-native-artifact-manifest.sh" "$package" "$fixture" >"$tmp_root/check.log" 2>&1; then
  echo "manifest check accepted changed native inputs" >&2
  exit 1
fi
grep -q 'native inputs SHA-256 does not match' "$tmp_root/check.log" || {
  cat "$tmp_root/check.log" >&2
  echo "manifest check failed for an unexpected reason" >&2
  exit 1
}

echo "PASS: generated outputs are excluded; source changes are detected; manifest tampering is rejected"
