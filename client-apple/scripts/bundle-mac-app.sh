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

# Render a crisp native macOS purple-indigo glass mirror icon (.icns) via Swift + iconutil
ICONSET="$(mktemp -d)/Kagami.iconset"
mkdir -p "$ICONSET"
swift - "$ICONSET" << 'SWIFT'
import AppKit
import CoreGraphics

let outDir = CommandLine.arguments[1]
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let inset = CGFloat(px) * 0.08
    let card = rect.insetBy(dx: inset, dy: inset)
    let radius = CGFloat(px) * 0.22

    // Warm Japanese Washi paper squircle
    let path = NSBezierPath(roundedRect: card, xRadius: radius, yRadius: radius)
    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.980, green: 0.976, blue: 0.960, alpha: 1.0),
        NSColor(calibratedRed: 0.945, green: 0.935, blue: 0.910, alpha: 1.0),
    ])!
    grad.draw(in: path, angle: -90)

    // Delicate stone hairline border
    NSColor(calibratedRed: 0.82, green: 0.80, blue: 0.76, alpha: 1.0).setStroke()
    path.lineWidth = max(1.0, CGFloat(px) * 0.018)
    path.stroke()

    // Crisp Sumi-ink serif calligraphy "鏡"
    let font = NSFont(name: "Hiragino Mincho ProN W6", size: CGFloat(px) * 0.44)
        ?? NSFont.systemFont(ofSize: CGFloat(px) * 0.44, weight: .semibold)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor(calibratedRed: 0.114, green: 0.110, blue: 0.102, alpha: 1.0),
    ]
    let glyph = NSAttributedString(string: "鏡", attributes: attrs)
    let textSize = glyph.size()
    let textOrigin = NSPoint(
        x: card.midX - textSize.width / 2.0 - CGFloat(px) * 0.025,
        y: card.midY - textSize.height / 2.0 + CGFloat(px) * 0.03
    )
    glyph.draw(at: textOrigin)

    // Miniature traditional Vermilion Hanko seal in bottom-right margin (non-overlapping)
    let sealSize = CGFloat(px) * 0.125
    let sealRect = NSRect(
        x: card.maxX - sealSize - CGFloat(px) * 0.115,
        y: card.minY + CGFloat(px) * 0.115,
        width: sealSize,
        height: sealSize
    )
    let sealPath = NSBezierPath(
        roundedRect: sealRect,
        xRadius: sealSize * 0.22,
        yRadius: sealSize * 0.22
    )
    NSColor(calibratedRed: 0.784, green: 0.243, blue: 0.169, alpha: 1.0).setFill()
    sealPath.fill()

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try! png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
SWIFT

iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/Kagami.icns" 2>/dev/null || true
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
    <string>0.3.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.0</string>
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
echo "Installed macOS app bundle: $APP_DIR"
