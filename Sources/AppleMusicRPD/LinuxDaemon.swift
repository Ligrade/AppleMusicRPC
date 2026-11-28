#if os(Linux)
import Foundation
import Glibc

/// Apple Music has no native Linux app, so we follow MPRIS players that play Apple Music
/// (Cider, Apple Music web wrappers…) through `playerctl --follow`, which blocks on D-Bus
/// signals: no polling, no CPU while nothing changes.
final class LinuxMusicSource {
    private let controller: PresenceController
    private let players: String
    private let sep = "\u{1F}"
    private let lock = NSLock()
    private var _currentPlayer: String?
    private var currentPlayer: String? {
        get { lock.lock(); defer { lock.unlock() }; return _currentPlayer }
        set { lock.lock(); _currentPlayer = newValue; lock.unlock() }
    }

    init(controller: PresenceController) {
        self.controller = controller
        players = ProcessInfo.processInfo.environment["AMRPD_PLAYERS"]
            ?? "cider,Cider,AppleMusic,apple-music,apple-music-desktop"
        controller.positionProvider = { [weak self] in self?.position() }
    }

    func start() {
        Thread.detachNewThread { [self] in
            var delay: TimeInterval = 5
            while true {
                let started = Date()
                follow()
                // playerctl died: restart it, backing off while it keeps failing right away
                // (no D-Bus session yet, playerctl missing…).
                if Date().timeIntervalSince(started) > 30 { delay = 5 }
                Thread.sleep(forTimeInterval: delay)
                delay = min(delay * 2, 300)
            }
        }
    }

    private var stopped = true
    private var warnedMissing = false

    private func follow() {
        let fields = ["{{status}}", "{{mpris:trackid}}", "{{xesam:title}}", "{{xesam:artist}}",
                      "{{xesam:album}}", "{{mpris:length}}", "{{mpris:artUrl}}", "{{playerName}}"]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["playerctl", "--player=\(players)", "--follow", "metadata", "--format", fields.joined(separator: sep)]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            warn("playerctl not found. Install it (apt/dnf/pacman install playerctl).")
            exit(1)
        }
        log("Following MPRIS players: \(players)")
        let fd = pipe.fileHandleForReading.fileDescriptor
        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[0..<nl], as: UTF8.self)
                buffer.removeSubrange(0...nl)
                handle(line)
            }
        }
        p.waitUntilExit()
        if p.terminationStatus == 127, !warnedMissing { // /usr/bin/env: command not found
            warnedMissing = true
            warn("playerctl not found. Install it (apt/dnf/pacman install playerctl).")
        }
        if !stopped {
            stopped = true
            DispatchQueue.main.async { self.controller.update(.stopped) }
        }
    }

    private func handle(_ line: String) {
        let f = line.components(separatedBy: sep)
        guard f.count >= 8, !f[2].isEmpty else {
            stopped = true
            DispatchQueue.main.async { self.controller.update(.stopped) }
            return
        }
        stopped = false
        let lengthUs = Double(f[5]) ?? 0
        let track = Track(
            // Some players keep one trackid for every song (".../TrackList/NoTrack"): the
            // metadata is part of the identity so a new song always counts as a new track.
            id: "\(f[1])|\(f[2])|\(f[3])|\(f[4])",
            name: f[2],
            artist: f[3],
            album: f[4],
            duration: lengthUs > 0 ? lengthUs / 1_000_000 : nil,
            artworkURL: f[6].hasPrefix("http") ? f[6] : nil
        )
        currentPlayer = f[7]
        let status = f[0]
        let pos = status == "Playing" ? (position() ?? 0) : 0
        log("\(f[7]): \(status) \(track.name)")
        DispatchQueue.main.async {
            switch status {
            case "Playing": self.controller.update(.playing(track, position: pos))
            case "Paused": self.controller.update(.paused(track))
            default: self.controller.update(.stopped)
            }
        }
    }

    /// Seconds, read on demand (track change, and every 15 s while playing to catch seeks).
    private func position() -> Double? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["playerctl", "--player=\(currentPlayer ?? players)", "position"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        // A hung player would block the caller (the main queue) for the D-Bus timeout (~25 s).
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Double(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

func runLinuxDaemon() -> Never {
    let controller = PresenceController(clientID: AppInfo.clientID)
    let env = ProcessInfo.processInfo.environment
    if let v = env["AMRPD_PAUSE"], let mode = PauseMode(rawValue: v.lowercased()) {
        controller.pauseMode = mode
    } else if let v = env["AMRPD_KEEP_ON_PAUSE"], ["0", "false", "no"].contains(v.lowercased()) {
        controller.pauseMode = .off
    }
    let source = LinuxMusicSource(controller: controller)
    source.start()
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler { exit(0) } // closing the socket clears the presence
        s.resume()
        signalSources.append(s)
    }
    dispatchMain()
}

private var signalSources: [DispatchSourceSignal] = []
#endif
