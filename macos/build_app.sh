#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Cairn"
BUILD_DIR="$ROOT_DIR/zig-out"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
APP_VERSION="$(sed -nE 's/^[[:space:]]*\.version = "([0-9]+\.[0-9]+\.[0-9]+)",[[:space:]]*$/\1/p' "$ROOT_DIR/build.zig.zon")"
if [[ -z "$APP_VERSION" ]]; then
  echo "Could not read Cairn version from build.zig.zon" >&2
  exit 1
fi

# The embedded Neverest and Himalaya releases require macOS 14.
MIN_MACOS_VERSION=14.0
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  arm64) ZIG_ARCH=aarch64 ;;
  x86_64) ZIG_ARCH=x86_64 ;;
  *) echo "Unsupported macOS architecture: $HOST_ARCH" >&2; exit 1 ;;
esac
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
TEMP_DIR="$(mktemp -d)"
ICONSET_DIR="$TEMP_DIR/AppIcon.iconset"

cleanup() {
  rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

echo "1/5 Building Zig server binary..."

build_args=(-Doptimize=ReleaseSafe "-Dtarget=$ZIG_ARCH-macos.$MIN_MACOS_VERSION" -Diconv=true --search-prefix "$SDK_PATH/usr")
if [[ -n "${NEVEREST_BIN:-}" ]]; then
  build_args+=("-Dembedded-neverest=$NEVEREST_BIN")
fi
if [[ -n "${HIMALAYA_BIN:-}" ]]; then
  build_args+=("-Dembedded-himalaya=$HIMALAYA_BIN")
fi
(cd "$ROOT_DIR" && zig build "${build_args[@]}")

echo "2/5 Preparing ${APP_NAME}.app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BUILD_DIR/bin/cairn" "$MACOS_DIR/cairn-server"
chmod +x "$MACOS_DIR/cairn-server"

echo "3/5 Compiling native Swift WKWebView shell..."
swiftc -O \
  -target "$HOST_ARCH-apple-macosx$MIN_MACOS_VERSION" \
  -framework AppKit \
  -framework WebKit \
  -framework UserNotifications \
  "$ROOT_DIR/macos/CairnApp.swift" \
  "$ROOT_DIR/macos/CairnBackendState.swift" \
  -o "$MACOS_DIR/$APP_NAME"

echo "4/5 Generating AppIcon.icns..."
swift "$ROOT_DIR/macos/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>Cairn</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.cairn.desktop</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Cairn</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$APP_VERSION</string>
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_MACOS_VERSION</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
EOF

echo "5/5 Ad-hoc signing ${APP_NAME}.app..."
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null

echo "Done: $APP_BUNDLE"
du -sh "$APP_BUNDLE"
