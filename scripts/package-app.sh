#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/macos/.build/direct-release"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/BookmarkBridge.app"
VERSION="${APP_VERSION:-0.1.0}"

"$ROOT_DIR/scripts/build-macos.sh" release

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Frameworks" "$APP_BUNDLE/Contents/Resources"

cp "$BUILD_DIR/BookmarkBridgeApp" "$APP_BUNDLE/Contents/MacOS/BookmarkBridgeApp"
cp "$BUILD_DIR/BookmarkBridgeHost" "$APP_BUNDLE/Contents/MacOS/BookmarkBridgeHost"
cp "$BUILD_DIR/libBookmarkBridgeCore.dylib" "$APP_BUNDLE/Contents/Frameworks/libBookmarkBridgeCore.dylib"
if [[ -f "$ROOT_DIR/assets/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>BookmarkBridgeApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.bookmarkbridge.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>BookmarkBridge</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Detect signing identity: explicit env var -> local Keychain identity -> ad-hoc fallback
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]] && command -v security >/dev/null 2>&1; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -E "BookmarkBridge|Apple Development" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "[package-app] Signing with Keychain identity: $SIGN_IDENTITY (preserves Full Disk Access across rebuilds)"
  codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Frameworks/libBookmarkBridgeCore.dylib"
  codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/MacOS/BookmarkBridgeHost"
  codesign --force --sign "$SIGN_IDENTITY" --deep "$APP_BUNDLE"
else
  echo "[package-app] No Keychain signing certificate found; applying ad-hoc signature (-)."
  echo "[package-app] Tip: Create a self-signed Code Signing cert named 'BookmarkBridge' in Keychain Access to keep TCC permissions across rebuilds."
  codesign --force --sign - "$APP_BUNDLE/Contents/Frameworks/libBookmarkBridgeCore.dylib"
  codesign --force --sign - "$APP_BUNDLE/Contents/MacOS/BookmarkBridgeHost"
  codesign --force --sign - --deep "$APP_BUNDLE"
fi

echo "[package-app] Packaged -> $APP_BUNDLE"
