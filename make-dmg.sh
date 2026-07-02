#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="Claudometer"
VOL_NAME="Claudometer"
APP_DIR="${APP_NAME}.app"
DMG_OUT="${APP_NAME}.dmg"
STAGING=".dmg-staging"

# Always rebuild so the packaged app is fresh and ad-hoc signed (required for
# arm64 apps to run at all).
./build.sh

echo "Staging DMG contents..."
rm -rf "${STAGING}" "${DMG_OUT}"
mkdir -p "${STAGING}"
cp -R "${APP_DIR}" "${STAGING}/"
ln -s /Applications "${STAGING}/Applications"

cat > "${STAGING}/READ ME - First Launch.txt" <<'TXT'
Claudometer — menu bar app for your Claude Code usage limits
============================================================

INSTALL
  1. Drag "Claudometer.app" onto the Applications folder (shown in this window).

FIRST LAUNCH (one time)
  This app is not signed with a paid Apple Developer certificate, so macOS
  blocks it the first time:
  2. Open Applications and double-click Claudometer.
  3. macOS says it "cannot be opened because Apple cannot check it..." — click Done.
  4. Open  System Settings > Privacy & Security , scroll to the bottom, and
     click "Open Anyway" next to the Claudometer message, then confirm.
  5. It launches and appears in the menu bar as:  [* S x% . W y%]

  (Technical alternative to steps 2-4: in Terminal run
     xattr -dr com.apple.quarantine /Applications/Claudometer.app
   then open the app normally.)

REQUIREMENTS
  The Claude Code CLI must be installed and logged in on this Mac — the app
  reads your usage by running `claude` in the background every few minutes.

USAGE
  Click the menu bar item for details (reset times), to Refresh Now, or to
  change how often it checks.
TXT

echo "Creating ${DMG_OUT}..."
hdiutil create \
  -volname "${VOL_NAME}" \
  -srcfolder "${STAGING}" \
  -ov -format UDZO \
  "${DMG_OUT}" >/dev/null

rm -rf "${STAGING}"
SIZE=$(du -h "${DMG_OUT}" | cut -f1)
echo "Done: $(pwd)/${DMG_OUT} (${SIZE})"
