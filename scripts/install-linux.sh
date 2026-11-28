#!/bin/sh
# Builds and installs AppleMusicRPC as a systemd user service.
set -e
cd "$(dirname "$0")/.."
command -v playerctl >/dev/null || echo "⚠ playerctl is missing: install it (apt/dnf/pacman install playerctl)"
swift build -c release
install -s -Dm755 .build/release/AppleMusicRPC "$HOME/.local/bin/AppleMusicRPC"
install -Dm644 packaging/linux/apple-music-rpc.service "$HOME/.config/systemd/user/apple-music-rpc.service"
systemctl --user daemon-reload
systemctl --user enable --now apple-music-rpc.service
echo "OK: systemctl --user status apple-music-rpc"
