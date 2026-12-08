<p align="center"><img src="packaging/icon/AppIcon-1024.png" width="160" alt=""></p>

# AppleMusicRPC

Discord Rich Presence for Apple Music, on **macOS** and **Linux**.
Your status shows *Listening to &lt;artist&gt;*. The profile card shows Apple Music, with the track, artist, album artwork, a live progress bar and a "Listen on Apple Music" button.

*🇫🇷 Rich Presence Discord pour Apple Music : ton statut affiche « Écoute &lt;artiste&gt; », avec le titre, la pochette, une barre de progression et un bouton « Écouter sur Apple Music ». Voir la section en français plus bas.*

## Why it's light

- **Event-driven, no polling.** On macOS it listens to Music.app's own notifications; on Linux it waits on MPRIS D-Bus signals through `playerctl --follow`.
- **Nothing runs when nothing plays.** After a pause the presence stays 15 minutes with a pause badge (one single timer), then everything closes: no timers, no Discord connection. While a track plays, one position check every 15 s catches seeks.
- **Never launches Music.** It never sends an Apple Event to Music unless Music is already open.
- **Tiny.** A ~300 KB universal macOS app, about 25 MB of RAM and 0% CPU when idle. No Electron, no runtime.

Two separate builds, each with its own install and its own release file:

| Platform | Release file | What it follows |
|---|---|---|
| macOS 13+ | `AppleMusicRPC-macOS-vX.Y.Z.zip` (MusicRPC.app, universal) | Music.app notifications |
| Linux x86_64 | `AppleMusicRPC-linux-x86_64-vX.Y.Z.tar.gz` (binary + systemd unit + installer) | MPRIS players (Cider) via `playerctl --follow` |

## macOS

### Install

1. Download `AppleMusicRPC-macOS-vX.Y.Z.zip` from the [Releases](../../releases), unzip it and move **MusicRPC.app** to `/Applications`.
2. Open it. The app is not notarized, so macOS blocks the first launch. Go to **System Settings → Privacy & Security** and click **Open Anyway**, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/MusicRPC.app
   ```
3. Allow access to **Music** when macOS asks. It only reads the playback position, for an accurate progress bar.

### Settings

A ♪ icon appears in the menu bar. From it you can pause the presence, choose what happens on pause (clear, keep 15 minutes, or keep while Music is open), toggle *Open at login* (on by default) or hide the icon (open the app again to bring it back).

Advanced settings use `defaults`:

```bash
defaults write io.github.ligrade.AppleMusicRPC CoversURL https://covers.example.com   # your own covers host
```

`DISCORD_CLIENT_ID`, `AMRPC_COUNTRY` and `AMRPC_DEBUG` (see the Linux table) also work when you launch the binary from a terminal: `/Applications/MusicRPC.app/Contents/MacOS/AppleMusicRPC --verbose`.

### Uninstall

```bash
/Applications/MusicRPC.app/Contents/MacOS/AppleMusicRPC --remove-login-item
rm -rf /Applications/MusicRPC.app
```

### Build from source

```bash
./scripts/build-macos.sh --install   # universal arm64/x86_64, zip in build/, installs to /Applications
```

## Linux

Apple Music has no native Linux app. AppleMusicRPC follows MPRIS players that play Apple Music, such as **[Cider](https://cider.sh)**, and runs as a systemd user service.

### Install from the release (no Swift needed)

```bash
sudo apt install playerctl        # or: dnf / pacman / zypper install playerctl
tar -xzf AppleMusicRPC-linux-x86_64-vX.Y.Z.tar.gz
cd AppleMusicRPC-linux-x86_64-vX.Y.Z
./install-linux.sh                # installs to ~/.local/bin and enables apple-music-rpc.service
```

### Install from source (Swift 5.9+, swift.org/install)

```bash
sudo apt install playerctl
git clone https://github.com/Ligrade/AppleMusicRPC && cd AppleMusicRPC
./scripts/install-linux.sh        # builds, then installs like above
```

The unit file lives in `packaging/linux.noindex/` (the `.noindex` suffix keeps it out of Spotlight when the repo sits on a Mac).

### Settings

Discord stable, PTB, Canary, Flatpak, Snap and Vesktop sockets are detected. Settings are environment variables, set with `systemctl --user edit apple-music-rpc`:

```ini
[Service]
Environment=AMRPC_PLAYERS=cider,chromium
Environment=AMRPC_PAUSE=always
```

| Variable | Default | Purpose |
|---|---|---|
| `DISCORD_CLIENT_ID` | `773825528921849856` ("Apple Music") | Use your own Discord application. Its name and icon appear on the profile card. |
| `AMRPC_PLAYERS` | `cider,Cider,AppleMusic,apple-music,apple-music-desktop` | MPRIS players to follow, comma separated. |
| `AMRPC_COUNTRY` | system region | iTunes Store country used to find artwork and links. |
| `AMRPC_PAUSE` | `short` | On pause: `off` clears the presence, `short` keeps it 15 min with a pause badge, `always` keeps it until the player quits. |
| `AMRPC_PAUSE_MINUTES` | `15` | Duration of the `short` pause mode. |
| `AMRPC_COVERS_URL` | off | Your own covers host, for albums Apple Music doesn't have (see [FLAC to AppleMusic](https://github.com/Ligrade/flac-to-apple)). |
| `AMRPC_DEBUG` | off | Log to stderr (or pass `--verbose`). Logs: `journalctl --user -u apple-music-rpc -f`. |

### Uninstall

```bash
./install-linux.sh --uninstall           # from the release folder
./scripts/install-linux.sh --uninstall   # from the source tree
```

## How it works

- **macOS:** `com.apple.Music.playerInfo` distributed notifications give the track and state. AppleScript reads `player position` only when a track starts or resumes.
- **Linux:** `playerctl --follow metadata` gives status, track, duration and artwork URL.
- **Artwork and links:** the public iTunes Search API, cached in memory.
- **Discord:** the local IPC socket. It connects when a track plays and disconnects on pause or stop, which clears the presence.

---

## 🇫🇷 En français

**macOS :** télécharge `AppleMusicRPC-macOS-vX.Y.Z.zip`, mets l'app dans Applications, ouvre-la puis valide dans Réglages → Confidentialité et sécurité → « Ouvrir quand même » (app non notarisée), puis autorise l'accès à Musique. L'icône ♪ dans la barre des menus permet de couper la présence, de choisir ce qui se passe en pause (effacer, garder 15 min ou tant que Musique est ouverte), de gérer l'ouverture au démarrage ou de masquer l'icône.

**Linux :** il faut un lecteur Apple Music compatible MPRIS (Cider) et `playerctl`. Télécharge `AppleMusicRPC-linux-x86_64-vX.Y.Z.tar.gz`, décompresse-le et lance `./install-linux.sh` (service systemd utilisateur, réglages via `systemctl --user edit apple-music-rpc`). Depuis les sources, avec Swift : `./scripts/install-linux.sh`.

L'app ne tourne que sur événements. Quand rien ne joue, elle n'a ni minuteur ni connexion Discord, et elle consomme 0 % de CPU.

## Credits

The default Discord application ("Apple Music", `773825528921849856`) is the one used by [NextFire/apple-music-discord-rpc](https://github.com/NextFire/apple-music-discord-rpc). Thanks to them. Set `DISCORD_CLIENT_ID` to use your own.

## License

MIT. Not affiliated with Apple or Discord. Apple Music is a trademark of Apple Inc.
