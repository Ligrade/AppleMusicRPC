#!/bin/sh
# macOS only. Builds MusicRPC.app (universal: Apple Silicon + Intel) into .build/app/ (hidden, so
# Launchpad/Spotlight don't list a second copy) and build/AppleMusicRPC-macOS-v<version>.zip.
# `--install` also copies it to /Applications and opens it.
set -e
cd "$(dirname "$0")/.."
if [ "$(uname -s)" != "Darwin" ]; then
  echo "This script is for macOS. On Linux, use scripts/install-linux.sh." >&2
  exit 1
fi
APP=.build/app/MusicRPC.app
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' packaging/macos/Info.plist)"
ZIP="build/AppleMusicRPC-macOS-v$VERSION.zip"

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
mkdir -p build && rm -f build/AppleMusicRPC-macOS-v*.zip
ditto -c -k --keepParent "$APP" "$ZIP"
echo "OK: $APP ($(du -sh "$APP" | cut -f1)) + $ZIP"

if [ "$1" = "--install" ]; then
  osascript -e 'quit app id "io.github.ligrade.AppleMusicRPC"' 2>/dev/null || true
  sleep 1
  rm -rf /Applications/AppleMusicRPC.app /Applications/MusicRPC.app # AppleMusicRPC.app: name before 0.2.2
  ditto "$APP" /Applications/MusicRPC.app
  open /Applications/MusicRPC.app
  echo "Installed: /Applications/MusicRPC.app"
fi
