#!/bin/sh
set -eu

if [ "$#" -gt 1 ]; then
  echo "usage: $0 [turso-ex-root]" >&2
  exit 2
fi

if [ "$#" -eq 1 ]; then
  root=$1
else
  root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fi
root=$(CDPATH= cd -- "$root" && pwd)
crate="$root/native/turso_ex"
[ -d "$crate" ] || { echo "missing Rust crate: $crate" >&2; exit 1; }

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

(
  cd "$root"
  find native/turso_ex \
    \( -type d \( -name .git -o -name target \) \) -prune \
    -o -type f ! -name '.DS_Store' -print |
    LC_ALL=C sort |
    while IFS= read -r path; do
      printf '%s  %s\n' "$(sha256_file "$path")" "$path"
    done
) | sha256_stream | awk '{print $1}'
