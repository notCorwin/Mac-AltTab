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
TOOLS_DIR="$ROOT_DIR/scripts"
if [[ -f "$ROOT_DIR/../mono" && -f "$ROOT_DIR/../Shared/Build/swift-app.sh" ]]; then
    TOOLS_DIR="$ROOT_DIR/../Shared/Build"
fi
source "$TOOLS_DIR/swift-app.sh"

echo "==> Building $APP_BUNDLE..."
build_swift_app "$ROOT_DIR" "$BIN_NAME" "$APP_BUNDLE" "$APP_NAME"
rm -rf "$BUILD_DIR/$BIN_NAME.app"

echo "==> Generating AppIcon.icns..."
build_svg_icon "$ROOT_DIR/assets/icon.svg" "$CONTENTS_DIR/Resources/AppIcon.icns"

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
