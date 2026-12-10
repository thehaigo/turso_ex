#!/bin/sh
# Restore the published mobile archives to the paths used by the Mix asset projects.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
tag=$(cat "$root/native-assets/release-tag")
case "$tag" in
  native-assets-*[!a-f0-9]*|native-assets-|*[!a-z0-9-]*) echo "invalid native asset release tag" >&2; exit 1 ;;
  native-assets-*) ;;
  *) echo "invalid native asset release tag" >&2; exit 1 ;;
esac

usage() {
  echo "usage: $0 [all|ios-device|ios-simulator|android-arm64-v8a] [--from DIRECTORY]" >&2
  exit 2
}

target=all
if [ "$#" -gt 0 ] && [ "$1" != --from ]; then
  target=$1
  shift
fi

source_dir=
case "$#" in
  0) ;;
  2) [ "$1" = --from ] || usage; source_dir=$(CDPATH= cd -- "$2" && pwd -P) ;;
  *) usage ;;
esac

fetch() (
  key=$1
  triple=$2
  package="$root/native-assets/$key"
  dest="$package/priv/native/$triple/libturso_ex.a"
  manifest="$package/priv/native/native-artifact.manifest"
  asset="turso-ex-$key.a.gz"
  sha=$(awk -v asset="$asset" '$2 == asset {print $1; n++} END {if (n != 1) exit 1}'     "$root/native-assets/release-SHA256SUMS")
  [ "${#sha}" -eq 64 ] || { echo "invalid compressed checksum for $key" >&2; exit 1; }
  archive_sha=$(sed -n 's/^artifact_sha256=//p' "$manifest")
  archive_size=$(sed -n 's/^artifact_size_bytes=//p' "$manifest")

  check_archive() {
    [ "$(shasum -a 256 "$1" | awk '{print $1}')" = "$archive_sha" ] &&
      [ "$(wc -c < "$1" | tr -d '[:space:]')" = "$archive_size" ]
  }

  if [ -e "$dest" ] || [ -L "$dest" ]; then
    if [ ! -L "$dest" ] && [ -f "$dest" ] && check_archive "$dest"; then
      printf '%s already installed and verified\n' "$key"
      exit 0
    fi
    printf '%s already exists but does not match this revision; left untouched\n' "$dest" >&2
    exit 1
  fi

  mkdir -p "$(dirname "$dest")"
  work=$(mktemp -d "$(dirname "$dest")/.fetch-native-assets.XXXXXX")
  trap 'rm -rf -- "$work"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  if [ -n "$source_dir" ]; then
    cp "$source_dir/$asset" "$work/compressed"
  else
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
      --connect-timeout 20 --max-time 240 --max-filesize 67108864 \
      --output "$work/compressed" \
      "https://github.com/thehaigo/turso_ex/releases/download/$tag/$asset"
  fi

  [ "$(shasum -a 256 "$work/compressed" | awk '{print $1}')" = "$sha" ] || {
    echo "release checksum mismatch: $asset" >&2
    exit 1
  }
  gzip -dc "$work/compressed" > "$work/archive"
  check_archive "$work/archive" || { echo "archive checksum or size mismatch: $asset" >&2; exit 1; }
  mv -n "$work/archive" "$dest"
  [ ! -L "$dest" ] && [ -f "$dest" ] && check_archive "$dest"
  printf '%s downloaded and verified\n' "$key"
)

case "$target" in
  all)
    fetch ios-device ios/aarch64-apple-ios
    fetch ios-simulator ios/aarch64-apple-ios-sim
    fetch android-arm64-v8a android/aarch64-linux-android
    ;;
  ios-device) fetch ios-device ios/aarch64-apple-ios ;;
  ios-simulator) fetch ios-simulator ios/aarch64-apple-ios-sim ;;
  android-arm64-v8a) fetch android-arm64-v8a android/aarch64-linux-android ;;
  *) usage ;;
esac
