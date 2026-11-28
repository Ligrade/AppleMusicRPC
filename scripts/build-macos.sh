#!/bin/sh
# Builds the app (universal: Apple Silicon + Intel) into .build/app/ (hidden, so Launchpad/Spotlight
# don't list a second copy) and build/AppleMusicRPC-macOS.zip. `--install` also copies it to /Applications.
set -e
cd "$(dirname "$0")/.."
APP=.build/app/AppleMusicRPC.app

if [ "$1" = "--native" ] || [ "$2" = "--native" ]; then
  swift build -c release
  BIN=.build/release/AppleMusicRPC
else
  swift build -c release --arch arm64 --arch x86_64
  BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/AppleMusicRPC"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AppleMusicRPC"
cp packaging/macos/Info.plist "$APP/Contents/Info.plist"
[ -f packaging/macos/AppIcon.icns ] && cp packaging/macos/AppIcon.icns "$APP/Contents/Resources/" || true
strip -x "$APP/Contents/MacOS/AppleMusicRPC" 2>/dev/null || true
codesign --force --sign "${SIGN_IDENTITY:--}" --options runtime \
  --entitlements packaging/macos/AppleMusicRPC.entitlements "$APP"
mkdir -p build && rm -f build/AppleMusicRPC-macOS.zip
ditto -c -k --keepParent "$APP" build/AppleMusicRPC-macOS.zip
echo "OK: $APP ($(du -sh "$APP" | cut -f1)) + build/AppleMusicRPC-macOS.zip"

if [ "$1" = "--install" ]; then
  osascript -e 'quit app id "io.github.ligrade.AppleMusicRPC"' 2>/dev/null || true
  sleep 1
  rm -rf /Applications/AppleMusicRPC.app
  ditto "$APP" /Applications/AppleMusicRPC.app
  open /Applications/AppleMusicRPC.app
  echo "Installed: /Applications/AppleMusicRPC.app"
fi
