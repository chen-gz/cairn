#!/usr/bin/env bash
set -euo pipefail

name="$1"
platform="$2"
destination="$3"
source="${4:-}"
pull_patch="${5:-}"
neverest_builder="${6:-}"

case "$name" in
  neverest) version=v1.0.0 ;;
  himalaya) version=v3.0.0 ;;
  carillon) version=v1.0.0 ;;
  *) echo "Unknown embedded CLI: $name" >&2; exit 1 ;;
esac

# Digests from the pinned upstream GitHub release assets.
case "$name.$platform" in
  neverest.aarch64-darwin|neverest.x86_64-darwin|neverest.aarch64-linux|neverest.x86_64-linux) ;;
  himalaya.aarch64-darwin) digest=9668e824c7d518ce0db4f01a10aa2f6a8d6c631b03a4ad20c4aba58f19d85ccb ;;
  himalaya.x86_64-darwin) digest=1e25542b573d23072b03cf24869ecf44daad33ed5813f8fd4d6f8ca905e3c882 ;;
  himalaya.aarch64-linux) digest=2045bb610f8c6829866a5f89f5e0e91606c3612c66533ff93c7eebbf36c1815f ;;
  himalaya.x86_64-linux) digest=508514408465f03578b36d2c57e7ad5bbcfd023193931d7524a3a36664a2128b ;;
  carillon.aarch64-darwin) digest=34e1d046c28e03ce635770b6123e68303386d33d27cc0fe4004fca80de92c4f7 ;;
  carillon.x86_64-darwin) digest=36994e4a04b5291802176c2845bc8d4e85e5bb4b1f0abc842ca7083165de0d59f ;;
  carillon.aarch64-linux) digest=2d98394f57cf9959c98a041f3aa3a49928a0ac492c111eeff8199b93f7d266ed ;;
  carillon.x86_64-linux) digest=9878f4f58f0f1a300a9eb2845bc8d4e85e5bb4b1f0abc842ca7083165de0d59f ;;
  *) echo "No embedded $name release for $platform" >&2; exit 1 ;;
esac

if [[ -z "$source" && "$name" == neverest ]]; then
  bash "$neverest_builder" "$platform" "$destination" "$pull_patch"
elif [[ -z "$source" ]]; then
  temp_dir="$(mktemp -d)"
  trap 'rm -rf "$temp_dir"' EXIT
  archive="$temp_dir/$name.tgz"
  curl -fsSL --retry 3 \
    "https://github.com/pimalaya/$name/releases/download/$version/$name.$platform.tgz" \
    -o "$archive"
  if command -v sha256sum >/dev/null; then
    actual="$(sha256sum "$archive" | awk '{print $1}')"
  else
    actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
  fi
  if [[ "$actual" != "$digest" ]]; then
    echo "Checksum mismatch for $name $version ($platform)" >&2
    exit 1
  fi
  tar -xOf "$archive" "$name" > "$destination"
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
