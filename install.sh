#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="Claudometer"

# 1. Build + assemble a fresh, signed .app in the project folder.
./build.sh

# 2. Quit any running instance. This is the step that's easy to forget:
#    `open` on an already-running app is a no-op, so without this you keep
#    seeing the OLD version even after copying the new one over.
echo "Stopping running instance (if any)..."
pkill -f "${APP_NAME}.app/Contents/MacOS/${APP_NAME}" 2>/dev/null || true
sleep 1   # let it release the menu bar item

# 3. Replace the installed copy in /Applications.
echo "Installing to /Applications..."
rm -rf "/Applications/${APP_NAME}.app"
cp -R "${APP_NAME}.app" "/Applications/${APP_NAME}.app"
codesign --force --deep --sign - "/Applications/${APP_NAME}.app" >/dev/null 2>&1 || true

# 4. Launch the freshly installed version.
echo "Launching..."
open "/Applications/${APP_NAME}.app"

echo "Done — ${APP_NAME} is now running the latest build."
