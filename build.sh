#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="Claudometer"
BUNDLE_ID="com.kutay.claudometer"
BUILD_DIR=".build/release"
APP_DIR="${APP_NAME}.app"

echo "Building release binary..."
swift build -c release

echo "Assembling ${APP_DIR}..."
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"
cp "${BUILD_DIR}/${APP_NAME}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
cp -R "${BUILD_DIR}/${APP_NAME}_${APP_NAME}.bundle" "${APP_DIR}/Contents/Resources/"

# App (Finder/DMG) icon: build a multi-resolution AppIcon.icns from AppIcon.png
# (1024x1024) if present. This is the bundle icon, NOT the menu bar icon.
ICON_PLIST=""
if [ -f "AppIcon.png" ]; then
  echo "Generating app icon..."
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "${ICONSET}"
  sips -z 16 16     AppIcon.png --out "${ICONSET}/icon_16x16.png"      >/dev/null
  sips -z 32 32     AppIcon.png --out "${ICONSET}/icon_16x16@2x.png"   >/dev/null
  sips -z 32 32     AppIcon.png --out "${ICONSET}/icon_32x32.png"      >/dev/null
  sips -z 64 64     AppIcon.png --out "${ICONSET}/icon_32x32@2x.png"   >/dev/null
  sips -z 128 128   AppIcon.png --out "${ICONSET}/icon_128x128.png"    >/dev/null
  sips -z 256 256   AppIcon.png --out "${ICONSET}/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   AppIcon.png --out "${ICONSET}/icon_256x256.png"    >/dev/null
  sips -z 512 512   AppIcon.png --out "${ICONSET}/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   AppIcon.png --out "${ICONSET}/icon_512x512.png"    >/dev/null
  cp AppIcon.png "${ICONSET}/icon_512x512@2x.png"
  iconutil -c icns "${ICONSET}" -o "${APP_DIR}/Contents/Resources/AppIcon.icns"
  rm -rf "$(dirname "${ICONSET}")"
  ICON_PLIST="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
fi

cat > "${APP_DIR}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>Claudometer</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
${ICON_PLIST}
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

echo "Ad-hoc signing..."
codesign --force --deep --sign - "${APP_DIR}" 2>&1 || echo "(codesign skipped/failed, app should still run locally)"

echo "Done: $(pwd)/${APP_DIR}"
