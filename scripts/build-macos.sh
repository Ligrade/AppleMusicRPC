#!/bin/sh
# Builds the app (universal: Apple Silicon + Intel) into .build/app/ (hidden, so Launchpad/Spotlight
# don't list a second copy) and build/AppleMusicRPD-macOS.zip. `--install` also copies it to /Applications.
set -e
cd "$(dirname "$0")/.."
APP=.build/app/AppleMusicRPD.app

if [ "$1" = "--native" ] || [ "$2" = "--native" ]; then
  swift build -c release
  BIN=.build/release/AppleMusicRPD
else
  swift build -c release --arch arm64 --arch x86_64
  BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/AppleMusicRPD"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AppleMusicRPD"
cp packaging/macos/Info.plist "$APP/Contents/Info.plist"
[ -f packaging/macos/AppIcon.icns ] && cp packaging/macos/AppIcon.icns "$APP/Contents/Resources/" || true
strip -x "$APP/Contents/MacOS/AppleMusicRPD" 2>/dev/null || true
codesign --force --sign "${SIGN_IDENTITY:--}" --options runtime \
  --entitlements packaging/macos/AppleMusicRPD.entitlements "$APP"
mkdir -p build && rm -f build/AppleMusicRPD-macOS.zip
ditto -c -k --keepParent "$APP" build/AppleMusicRPD-macOS.zip
echo "OK: $APP ($(du -sh "$APP" | cut -f1)) + build/AppleMusicRPD-macOS.zip"

if [ "$1" = "--install" ]; then
  osascript -e 'quit app id "io.github.ligrade.AppleMusicRPD"' 2>/dev/null || true
  sleep 1
  rm -rf /Applications/AppleMusicRPD.app
  ditto "$APP" /Applications/AppleMusicRPD.app
  open /Applications/AppleMusicRPD.app
  echo "Installed: /Applications/AppleMusicRPD.app"
fi
