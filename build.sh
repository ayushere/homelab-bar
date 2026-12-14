#!/bin/sh
# Builds HomelabBar.app and installs it to /Applications.
set -e
cd "$(dirname "$0")"
swift build -c release
app=build/HomelabBar.app
rm -rf "$app"; mkdir -p "$app/Contents/MacOS"
cp .build/release/HomelabBar "$app/Contents/MacOS/"
cp Info.plist "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources" && cp Resources/AppIcon.icns "$app/Contents/Resources/"
codesign --force --sign - "$app"
pkill -x HomelabBar 2>/dev/null || true
rm -rf /Applications/HomelabBar.app && cp -R "$app" /Applications/
open /Applications/HomelabBar.app
echo "Installed /Applications/HomelabBar.app"
