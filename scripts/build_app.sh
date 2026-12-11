#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Mac AltTab"
BIN_NAME="MacAltTab"
BUNDLE_ID="com.local.MacAltTab"
VERSION_FILE="$ROOT_DIR/VERSION"
if [[ -n "${APP_VERSION:-}" ]]; then
    VERSION="${APP_VERSION}"
elif [[ -f "$VERSION_FILE" ]]; then
    VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
    VERSION="1.1.0"
fi
if [[ -z "$VERSION" ]]; then
    echo "Error: VERSION file is empty" >&2
    exit 1
fi

BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Building release binary..."
cd "$ROOT_DIR"
mkdir -p "$BUILD_DIR"
if [[ -n "${BUILD_ARCHS:-}" ]]; then
    BUILT_BINS=()
    for arch in $BUILD_ARCHS; do
        echo "    Building arch: $arch..."
        swift build -c release --arch "$arch"
        ARCH_BIN="$(swift build -c release --arch "$arch" --show-bin-path)/$BIN_NAME"
        if [[ ! -f "$ARCH_BIN" ]]; then
            echo "Error: release binary not found at $ARCH_BIN" >&2
            exit 1
        fi
        BUILT_BINS+=("$ARCH_BIN")
    done

    if [[ "${#BUILT_BINS[@]}" -eq 1 ]]; then
        BIN_PATH="${BUILT_BINS[0]}"
    else
        BIN_PATH="$BUILD_DIR/${BIN_NAME}-universal"
        echo "    Combining architectures into universal binary..."
        lipo -create "${BUILT_BINS[@]}" -output "$BIN_PATH"
    fi
else
    swift build -c release
    BIN_PATH="$(swift build -c release --show-bin-path)/$BIN_NAME"
fi
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: release binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE" "$BUILD_DIR/$BIN_NAME.app"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
if [[ "$BIN_PATH" == "$BUILD_DIR/${BIN_NAME}-universal" ]]; then
    rm -f "$BIN_PATH"
fi

echo "==> Generating AppIcon.icns..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$ROOT_DIR/assets/icon.svg" "$ICONSET_DIR" <<'SWIFT'
import AppKit

let iconPath = CommandLine.arguments[1]
let iconset = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard let icon = NSImage(contentsOfFile: iconPath), icon.isValid else {
    fputs("Error: Could not load app icon at \(iconPath)\n", stderr)
    exit(1)
}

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
    ("icon_512x512@2x.png", 1024)
]

func renderIcon(_ icon: NSImage, size: Int) -> Data? {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    icon.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero, operation: .copy, fraction: 1)
    return bitmap.representation(using: .png, properties: [:])
}

for (name, size) in sizes {
    guard let data = renderIcon(icon, size: size) else {
        fputs("Error: Could not render \(name) from \(iconPath)\n", stderr)
        exit(1)
    }
    try data.write(to: iconset.appendingPathComponent(name))
}
SWIFT

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> Writing Info.plist..."
cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>Mac AltTab 需要辅助功能权限以拦截 Cmd + Tab 快捷键并枚举、切换各个应用窗口。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Mac AltTab 可选使用录屏权限来在切换面板中显示窗口实时缩略图预览。</string>
</dict>
</plist>
PLIST

echo "==> Code signing..."
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    # Prefer a stable local Apple Development / Developer ID certificate so macOS TCC
    # (Accessibility & Screen Recording) remembers permissions across rebuilds and launches.
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Apple Development|Developer ID Application/ { print $2; exit }')"
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "    Using signing identity: $SIGN_IDENTITY"
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
    echo "    No local signing certificate found; falling back to ad-hoc signature (-)"
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "==> Done! App bundle created at:"
echo "    $APP_BUNDLE"
echo ""
echo "Run with:"
echo "    open \"$APP_BUNDLE\""
echo "Or install to /Applications:"
echo "    cp -R \"$APP_BUNDLE\" /Applications/"
