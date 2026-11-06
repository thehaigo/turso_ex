#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "usage: $0 package-root [turso-ex-root]" >&2
  exit 2
fi

package_root=$(CDPATH= cd -- "$1" && pwd)
if [ "$#" -eq 2 ]; then
  source_root=$(CDPATH= cd -- "$2" && pwd)
else
  source_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fi
manifest="$package_root/priv/native/native-artifact.manifest"
checksums="$package_root/priv/native/SHA256SUMS"
[ -f "$manifest" ] || { echo "missing native artifact manifest: $manifest" >&2; exit 1; }
[ -f "$checksums" ] || { echo "missing native checksum manifest: $checksums" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

manifest_value() {
  awk -F= -v key="$1" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$manifest"
}

format=$(manifest_value format)
[ "$format" = "2" ] || {
  echo "unsupported or legacy manifest format '$format'; native-input provenance requires format=2" >&2
  exit 1
}

artifact=$(manifest_value artifact)
case "$artifact" in
  ""|*[!A-Za-z0-9._-]*) echo "invalid artifact name in manifest" >&2; exit 1 ;;
esac
artifact_paths=$(find "$package_root/priv/native" -type f -name "$artifact" -print | LC_ALL=C sort)
[ "$(printf '%s\n' "$artifact_paths" | wc -l | tr -d '[:space:]')" = "1" ] || {
  echo "expected exactly one packaged artifact named $artifact" >&2
  exit 1
}
artifact_path=$artifact_paths

expected_artifact_hash=$(manifest_value artifact_sha256)
expected_artifact_size=$(manifest_value artifact_size_bytes)
actual_artifact_hash=$(sha256_file "$artifact_path")
actual_artifact_size=$(wc -c < "$artifact_path" | tr -d '[:space:]')
[ "$actual_artifact_hash" = "$expected_artifact_hash" ] || {
  echo "artifact SHA-256 does not match native-artifact.manifest" >&2
  exit 1
}
[ "$actual_artifact_size" = "$expected_artifact_size" ] || {
  echo "artifact size does not match native-artifact.manifest" >&2
  exit 1
}

expected_inputs_hash=$(manifest_value native_inputs_sha256)
actual_inputs_hash=$("$(dirname -- "$0")/native-input-fingerprint.sh" "$source_root")
[ "$actual_inputs_hash" = "$expected_inputs_hash" ] || {
  echo "native inputs SHA-256 does not match native-artifact.manifest" >&2
  exit 1
}

expected_lock_hash=$(manifest_value cargo_lock_sha256)
actual_lock_hash=$(sha256_file "$source_root/native/turso_ex/Cargo.lock")
[ "$actual_lock_hash" = "$expected_lock_hash" ] || {
  echo "Cargo.lock SHA-256 does not match native-artifact.manifest" >&2
  exit 1
}

expected_build_script_hash=$(manifest_value build_script_sha256)
if [ -n "$expected_build_script_hash" ]; then
  actual_build_script_hash=$(sha256_file "$source_root/scripts/build-platform-target.sh")
  [ "$actual_build_script_hash" = "$expected_build_script_hash" ] || {
    echo "build script SHA-256 does not match native-artifact.manifest" >&2
    exit 1
  }
fi

expected_fingerprint_script_hash=$(manifest_value fingerprint_script_sha256)
if [ -n "$expected_fingerprint_script_hash" ]; then
  actual_fingerprint_script_hash=$(sha256_file "$source_root/scripts/native-input-fingerprint.sh")
  [ "$actual_fingerprint_script_hash" = "$expected_fingerprint_script_hash" ] || {
    echo "fingerprint script SHA-256 does not match native-artifact.manifest" >&2
    exit 1
  }
fi

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$package_root" && sha256sum -c "priv/native/SHA256SUMS")
else
  (cd "$package_root" && shasum -a 256 -c "priv/native/SHA256SUMS")
fi

printf 'PASS: native inputs, Cargo.lock, artifact hash/size, and package checksums\n'
