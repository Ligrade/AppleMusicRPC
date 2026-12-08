#!/bin/sh
# Linux only. Installs AppleMusicRPC to ~/.local/bin and enables a systemd user service.
#
#   From the release archive (no Swift needed):  ./install-linux.sh
#   From the source tree (needs Swift 5.9+):      ./scripts/install-linux.sh
#   Remove everything:                            ./install-linux.sh --uninstall
set -e

if [ "$(uname -s)" != "Linux" ]; then
  echo "This script is for Linux. On macOS, use MusicRPC.app (see README)." >&2
  exit 1
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
BIN_DEST="$HOME/.local/bin/AppleMusicRPC"
UNIT_DEST="$HOME/.config/systemd/user/apple-music-rpc.service"

if [ "$1" = "--uninstall" ]; then
  systemctl --user disable --now apple-music-rpc.service 2>/dev/null || true
  rm -f "$BIN_DEST" "$UNIT_DEST"
  rm -rf "$UNIT_DEST.d"
  systemctl --user daemon-reload 2>/dev/null || true
  echo "Removed AppleMusicRPC."
  exit 0
fi

if [ -f "$HERE/AppleMusicRPC" ] && [ -f "$HERE/apple-music-rpc.service" ]; then
  # Release archive: binary and unit sit next to this script.
  BIN="$HERE/AppleMusicRPC"
  UNIT="$HERE/apple-music-rpc.service"
else
  # Source tree: build it.
  ROOT="$(cd "$HERE/.." && pwd)"
  command -v swift >/dev/null || { echo "Swift is missing (swift.org/install), or use the release archive." >&2; exit 1; }
  (cd "$ROOT" && swift build -c release --static-swift-stdlib)
  BIN="$ROOT/.build/release/AppleMusicRPC"
  UNIT="$ROOT/packaging/linux.noindex/apple-music-rpc.service"
fi

command -v playerctl >/dev/null || echo "⚠ playerctl is missing: install it (apt/dnf/pacman/zypper install playerctl)"

install -Dm755 "$BIN" "$BIN_DEST"
strip "$BIN_DEST" 2>/dev/null || true
install -Dm644 "$UNIT" "$UNIT_DEST"
systemctl --user daemon-reload
systemctl --user enable apple-music-rpc.service
if systemctl --user restart apple-music-rpc.service; then
  echo "OK: $("$BIN_DEST" --version). Status: systemctl --user status apple-music-rpc"
else
  echo "Installed $("$BIN_DEST" --version), but the service did not start (no graphical session?). It will start at your next login."
fi
