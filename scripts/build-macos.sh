#!/bin/sh
# Builds build/AppleMusicRPD.app (universal: Apple Silicon + Intel) and a zip next to it.
set -e
cd "$(dirname "$0")/.."
APP=build/AppleMusicRPD.app

if [ "$1" = "--native" ]; then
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
(cd build && rm -f AppleMusicRPD-macOS.zip && ditto -c -k --keepParent AppleMusicRPD.app AppleMusicRPD-macOS.zip)
echo "OK: $APP ($(du -sh "$APP" | cut -f1))"
