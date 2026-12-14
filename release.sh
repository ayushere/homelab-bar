#!/bin/sh
# Builds a universal (Apple Silicon + Intel) HomelabBar.app and packages build/HomelabBar-<version>.dmg.
# Signs with $SIGN_IDENTITY (a "Developer ID Application" identity) if set, otherwise ad-hoc.
set -e
cd "$(dirname "$0")"
version=${1:?usage: ./release.sh <version, e.g. 1.0.0>}
swift build -c release --arch arm64 --arch x86_64
bin="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/HomelabBar"
app=build/HomelabBar.app
rm -rf build && mkdir -p "$app/Contents/MacOS"
cp "$bin" "$app/Contents/MacOS/"
sed "s/<string>1.0<\/string>/<string>$version<\/string>/" Info.plist > "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources" && cp Resources/AppIcon.icns "$app/Contents/Resources/"
if [ -n "$SIGN_IDENTITY" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$app"
else
  codesign --force --sign - "$app"
fi
stage=build/dmg && mkdir -p "$stage" && cp -R "$app" "$stage/" && ln -s /Applications "$stage/Applications"
hdiutil create -volname "HomelabBar $version" -srcfolder "$stage" -format UDZO -ov "build/HomelabBar-$version.dmg" >/dev/null
rm -rf "$stage"
shasum -a 256 "build/HomelabBar-$version.dmg"
