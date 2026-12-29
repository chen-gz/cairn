#!/usr/bin/env bash
set -euo pipefail

platform="$1"
destination="$2"
pull_patch="$(realpath "$3")"
revision=83115f3a1e07f74d51ae2a648d3873100e9a4e41

if ! command -v cargo >/dev/null; then
  echo 'Building the embedded Neverest requires Rust and Cargo; alternatively provide a pull-only capable binary with -Dembedded-neverest.' >&2
  exit 1
fi

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
source_dir="$work_dir/neverest"
git init -q "$source_dir"
git -C "$source_dir" fetch -q --depth 1 https://github.com/pimalaya/neverest.git "$revision"
git -C "$source_dir" checkout -q --detach FETCH_HEAD
test "$(git -C "$source_dir" rev-parse HEAD)" = "$revision"
patch -d "$source_dir" -p1 < "$pull_patch"

case "$platform" in
  aarch64-darwin) rust_target=aarch64-apple-darwin ;;
  x86_64-darwin) rust_target=x86_64-apple-darwin ;;
  aarch64-linux) rust_target=aarch64-unknown-linux-musl ;;
  x86_64-linux) rust_target=x86_64-unknown-linux-musl ;;
  *) echo "Unsupported Neverest build target: $platform" >&2; exit 1 ;;
esac

if [[ "$platform" == *-linux ]]; then
  # Use Zig for the C code of the vendored libraries. Rust's own self-contained
  # musl linker and startup objects handle the final link, so Zig must not add
  # a second copy of the C runtime.
  zig_exe="$(command -v zig)"
  rust_host="$(rustc -vV | awk '/^host:/ { print $2 }')"
  rust_lld="$(rustc --print sysroot)/lib/rustlib/$rust_host/bin/rust-lld"
  zig_target="${platform}-musl"
  cat > "$work_dir/cc" <<EOF
#!/usr/bin/env bash
# cc-rs detects Clang and supplies Rust's four-part target triple.
# Zig expects its own three-part spelling, which we already provide.
args=()
for arg in "\$@"; do
  case "\$arg" in
    --target=$rust_target) ;;
    *) args+=("\$arg") ;;
  esac
done
exec "$zig_exe" cc -target "$zig_target" "\${args[@]}"
EOF
  cat > "$work_dir/ar" <<EOF
#!/usr/bin/env bash
exec "$zig_exe" ar "\$@"
EOF
  chmod +x "$work_dir/cc" "$work_dir/ar"
  target_key="${rust_target//-/_}"
  linker_key="$(printf '%s' "$target_key" | tr '[:lower:]' '[:upper:]')"
  env "CARGO_TARGET_${linker_key}_LINKER=$rust_lld" \
      "CARGO_TARGET_${linker_key}_RUSTFLAGS=-C linker-flavor=ld.lld -C link-self-contained=yes" \
      "CC_${target_key}=$work_dir/cc" "AR_${target_key}=$work_dir/ar" \
      cargo build --manifest-path "$source_dir/Cargo.toml" --target-dir "$work_dir/target" \
        --target "$rust_target" --release --locked --bin neverest
else
  MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --manifest-path "$source_dir/Cargo.toml" \
    --target-dir "$work_dir/target" --target "$rust_target" --release --locked --bin neverest
fi

cp "$work_dir/target/$rust_target/release/neverest" "$destination"
