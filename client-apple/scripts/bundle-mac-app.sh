#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APPLE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULT_DIR="/Applications/Kagami.app"
if [ ! -w "/Applications" ]; then
  DEFAULT_DIR="$HOME/Applications/Kagami.app"
fi
APP_DIR="${1:-$DEFAULT_DIR}"

cd "$APPLE_DIR"
swift build -c release

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp -f ".build/release/KagamiMac" "$APP_DIR/Contents/MacOS/KagamiMac"

# Build multi-resolution macOS .icns from the transparent C1 Dual Optical Glass Panes 1024px master
ICON_SRC="$APPLE_DIR/Resources/AppIcon-1024.png"
ICONSET="$(mktemp -d)/Kagami.iconset"
mkdir -p "$ICONSET"

if [ -f "$ICON_SRC" ]; then
  sips -z 16 16     "$ICON_SRC" --out "$ICONSET/icon_16x16.png"      >/dev/null
  sips -z 32 32     "$ICON_SRC" --out "$ICONSET/icon_16x16@2x.png"   >/dev/null
  sips -z 32 32     "$ICON_SRC" --out "$ICONSET/icon_32x32.png"      >/dev/null
  sips -z 64 64     "$ICON_SRC" --out "$ICONSET/icon_32x32@2x.png"   >/dev/null
  sips -z 128 128   "$ICON_SRC" --out "$ICONSET/icon_128x128.png"    >/dev/null
  sips -z 256 256   "$ICON_SRC" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "$ICON_SRC" --out "$ICONSET/icon_256x256.png"    >/dev/null
  sips -z 512 512   "$ICON_SRC" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "$ICON_SRC" --out "$ICONSET/icon_512x512.png"    >/dev/null
  cp -f "$ICON_SRC" "$ICONSET/icon_512x512@2x.png"
  iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/Kagami.icns"
else
  echo "Warning: $ICON_SRC not found; skipping .icns generation" >&2
fi
rm -rf "$(dirname "$ICONSET")"

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Kagami</string>
    <key>CFBundleDisplayName</key>
    <string>Kagami</string>
    <key>CFBundleIdentifier</key>
    <string>dev.nolanho.kagami</string>
    <key>CFBundleVersion</key>
    <string>1.0.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleExecutable</key>
    <string>KagamiMac</string>
    <key>CFBundleIconFile</key>
    <string>Kagami</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true
# Touch the bundle so Finder / LaunchServices / Dock refreshes the new icon immediately
touch "$APP_DIR"
echo "Installed macOS app bundle: $APP_DIR"
