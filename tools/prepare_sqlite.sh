#!/usr/bin/env bash
set -euo pipefail

destination="$1"
version=3530400
# SQLite 3.53.4, checked against the official release SHA3-256.
digest=1e71ddf93849c6a6ecf58b827c0692073d2dd7ee40196158068f7b29f422e87d
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT
archive="$temp_dir/sqlite.zip"
curl -fsSL --retry 3 "https://www.sqlite.org/2026/sqlite-amalgamation-$version.zip" -o "$archive"
if command -v sha256sum >/dev/null; then
  actual="$(sha256sum "$archive" | awk '{print $1}')"
else
  actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
fi
if [[ "$actual" != "$digest" ]]; then
  echo "Checksum mismatch for SQLite $version" >&2
  exit 1
fi
unzip -p "$archive" "sqlite-amalgamation-$version/sqlite3.c" > "$destination"
