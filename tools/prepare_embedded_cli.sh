#!/usr/bin/env bash
set -euo pipefail

name="$1"
platform="$2"
destination="$3"
source="${4:-}"
pull_patch="${5:-}"
neverest_builder="${6:-}"

if [[ "$name" != neverest ]]; then
  echo "Unknown embedded CLI: $name" >&2
  exit 1
fi

if [[ -z "$source" ]]; then
  bash "$neverest_builder" "$platform" "$destination" "$pull_patch"
else
  source="$(realpath "$source")"
  if ! file -b "$source" | grep -Eq 'Mach-O|ELF'; then
    source="$(dirname "$source")/.$name-wrapped"
  fi
  cp -L "$source" "$destination"
fi

chmod 700 "$destination"

description="$(file -b "$destination")"
case "$platform" in
  aarch64-darwin) [[ "$description" == *Mach-O*arm64* ]] ;;
  x86_64-darwin) [[ "$description" == *Mach-O*x86_64* ]] ;;
  aarch64-linux) [[ "$description" == *ELF*aarch64* && "$description" == *static* ]] ;;
  x86_64-linux) [[ "$description" == *ELF*x86-64* && "$description" == *static* ]] ;;
esac || { echo "Unexpected executable for $name ($platform): $description" >&2; exit 1; }

# Official macOS releases link only system libraries. Strip unused build-time
# rpaths and re-sign when building on macOS. Cross builds retain the verified
# upstream signature and unused rpaths.
if [[ "$platform" == *-darwin && "$(uname -s)" == Darwin ]]; then
  if ! otool -L "$destination" | awk 'NR > 1 && $1 !~ /^\/(usr\/lib|System\/Library)\// { print; bad=1 } END { exit bad }'; then
    echo "$name requires non-system dynamic libraries" >&2
    exit 1
  fi
  while IFS= read -r rpath; do
    install_name_tool -delete_rpath "$rpath" "$destination"
  done < <(otool -l "$destination" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }' | sort -u)
  codesign --force --sign - "$destination"
fi

if [[ "$name" == neverest ]]; then
  host_arch="$(uname -m)"
  [[ "$host_arch" != arm64 ]] || host_arch=aarch64
  host_platform="$host_arch-$(uname -s | tr '[:upper:]' '[:lower:]')"
  if [[ "$platform" == "$host_platform" ]]; then
    help_text="$("$destination" sync --help)"
    if ! grep -Eq '^[[:space:]]+--pull-only([[:space:]]|$)' <<< "$help_text"; then
      echo 'Embedded Neverest must support sync --pull-only.' >&2
      exit 1
    fi
  fi
fi
