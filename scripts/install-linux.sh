#!/bin/sh
# Builds and installs AppleMusicRPD as a systemd user service.
set -e
cd "$(dirname "$0")/.."
command -v playerctl >/dev/null || echo "⚠ playerctl is missing: install it (apt/dnf/pacman install playerctl)"
swift build -c release
install -s -Dm755 .build/release/AppleMusicRPD "$HOME/.local/bin/AppleMusicRPD"
install -Dm644 packaging/linux/apple-music-rpd.service "$HOME/.config/systemd/user/apple-music-rpd.service"
systemctl --user daemon-reload
systemctl --user enable --now apple-music-rpd.service
echo "OK: systemctl --user status apple-music-rpd"
