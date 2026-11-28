import Foundation

struct Track: Equatable {
    var id: String
    var name: String
    var artist: String
    var album: String
    /// Seconds. nil for radio / live streams.
    var duration: Double?
    /// Artwork URL given by the player itself (MPRIS on Linux), if any.
    var artworkURL: String?
}

enum Playback {
    case playing(Track, position: Double)
    case paused(Track?)
    case stopped
}

/// Turns player events into Discord activities. Lives on the main queue.
/// No timers run unless a track is playing (or was paused less than 15 minutes ago).
final class PresenceController {
    private let discord: DiscordIPC
    private let artwork = ArtworkLookup()

    /// Returns the live playback position in seconds, used to catch seeks while playing.
    var positionProvider: (() -> Double?)?
    /// UI hook: (current track if playing, Discord connected).
    var onChange: ((Track?, Bool) -> Void)?

    var enabled = true { didSet { schedule(after: 0) } }
    /// Keep the presence (without progress bar) for a while after pausing.
    var keepOnPause = true { didSet { schedule(after: 0) } }
    static let pauseGrace: TimeInterval = {
        if let v = ProcessInfo.processInfo.environment["AMRPD_PAUSE_MINUTES"], let m = Double(v), m >= 0 { return m * 60 }
        return 15 * 60
    }()
    static let pauseIconURL = "https://raw.githubusercontent.com/Ligrade/AppleMusicRPD/main/assets/pause.png"

    private(set) var track: Track?
    private(set) var playing = false
    private(set) var connected = false
    private var startedAt = Date()
    private var store: StoreInfo?
    private var storeTrackID: String?
    private var lastKey: String?
    private var pending: DispatchWorkItem?
    private var driftTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var pausedSince: Date?
    private var pauseExpiry: DispatchWorkItem?

    /// Paused less than `pauseGrace` ago and the option is on.
    var showingPaused: Bool {
        guard keepOnPause, !playing, track != nil, let since = pausedSince else { return false }
        return Date().timeIntervalSince(since) < Self.pauseGrace
    }
    private var active: Bool { playing || showingPaused }

    init(clientID: String) {
        discord = DiscordIPC(clientID: clientID)
        discord.onConnectionChange = { [weak self] up in
            guard let self else { return }
            self.connected = up
            if !up, self.lastKey != nil {
                // Discord went away while we were showing something: try again later.
                self.lastKey = nil
                if self.active { self.startRetry() }
            }
            self.notifyUI()
        }
    }

    func update(_ playback: Playback) {
        switch playback {
        case let .playing(t, position):
            if t.id != storeTrackID { fetchStoreInfo(for: t) }
            track = t
            playing = true
            pausedSince = nil
            startedAt = Date().addingTimeInterval(-max(0, position))
        case let .paused(t):
            if playing { pausedSince = Date() } // only a real play -> pause transition
            if let t, t.id != track?.id { track = t; pausedSince = nil }
            playing = false
        case .stopped:
            track = nil
            playing = false
            pausedSince = nil
        }
        notifyUI()
        schedule(after: 0.6) // coalesce bursts of player notifications
    }

    // MARK: - Sending

    private func schedule(after delay: TimeInterval) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func flush() {
        guard enabled, active, let track else {
            stopTimers()
            pauseExpiry?.cancel()
            pauseExpiry = nil
            if lastKey != nil || connected {
                lastKey = nil
                discord.setActivity(nil)
            }
            return
        }
        let activity = buildActivity(track, paused: !playing)
        let key: String
        if playing {
            let start = Int(startedAt.timeIntervalSince1970 / 2) // 2 s tolerance
            key = "\(track.id)|\(start)|\(activity["assets"].map { "\($0)" } ?? "")"
            pauseExpiry?.cancel()
            pauseExpiry = nil
            startDriftTimer()
        } else {
            key = "paused|\(track.id)|\(activity["assets"].map { "\($0)" } ?? "")"
            driftTimer?.cancel()
            driftTimer = nil
            schedulePauseExpiry()
        }
        guard key != lastKey else { return }
        lastKey = key
        discord.setActivity(activity) { [weak self] ok in
            guard let self else { return }
            if ok {
                self.stopRetry()
            } else {
                if self.lastKey == key { self.lastKey = nil }
                if self.active { self.startRetry() }
            }
        }
    }

    /// One-shot: clears the paused presence when the grace period ends.
    private func schedulePauseExpiry() {
        guard pauseExpiry == nil, let since = pausedSince else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pauseExpiry = nil
            self?.notifyUI()
            self?.flush()
        }
        pauseExpiry = work
        let remaining = max(0, Self.pauseGrace - Date().timeIntervalSince(since)) + 1
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    private func buildActivity(_ t: Track, paused: Bool) -> [String: Any] {
        var a: [String: Any] = [
            "type": 2,               // "Listening to"
            "status_display_type": 1, // status shows the artist: "Listening to <artist>"; the card still says Apple Music
            "details": discordText(t.name) ?? L("Titre inconnu", "Unknown track"),
        ]
        if let artist = discordText(t.artist) { a["state"] = artist }

        if !paused {
            let startMs = Int64(startedAt.timeIntervalSince1970 * 1000)
            var timestamps: [String: Any] = ["start": startMs]
            if let d = t.duration, d > 0 { timestamps["end"] = startMs + Int64(d * 1000) }
            a["timestamps"] = timestamps
        } else if let since = pausedSince {
            // Discord counts up from `start`: the card reads "En pause depuis" / "♫ 2:13".
            a["timestamps"] = ["start": Int64(since.timeIntervalSince1970 * 1000)]
        }

        let info = (storeTrackID == t.id) ? store : nil
        var assets: [String: Any] = [:]
        if let image = validURL(info?.artworkURL) ?? validURL(t.artworkURL) {
            assets["large_image"] = image
            if let album = discordText(t.album) { assets["large_text"] = album }
            if let url = validURL(info?.albumURL) { assets["large_url"] = url }
        }
        if paused {
            assets["small_image"] = Self.pauseIconURL
            assets["small_text"] = L("En pause", "Paused")
            assets["large_text"] = L("En pause depuis", "Paused for")
        }
        if !assets.isEmpty { a["assets"] = assets }

        if let url = validURL(info?.trackURL) {
            a["details_url"] = url
            a["buttons"] = [["label": L("Écouter sur Apple Music", "Listen on Apple Music"), "url": url]]
        }
        if let url = validURL(info?.artistURL) { a["state_url"] = url }
        return a
    }

    private func fetchStoreInfo(for t: Track) {
        storeTrackID = t.id
        store = nil
        artwork.lookup(t) { [weak self] info in
            guard let self, self.storeTrackID == t.id, let info else { return }
            self.store = info
            if self.active { self.schedule(after: 0) }
        }
    }

    // MARK: - Timers (only while playing)

    /// Music.app does not announce seeks, so while playing we compare the real position
    /// with the expected one every 15 s and resend if it drifted.
    private func startDriftTimer() {
        guard driftTimer == nil, positionProvider != nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(3))
        t.setEventHandler { [weak self] in
            guard let self, self.playing, let pos = self.positionProvider?() else { return }
            let expected = Date().timeIntervalSince(self.startedAt)
            if abs(expected - pos) > 2.5 {
                log("Drift \(Int(expected - pos)) s, resyncing")
                self.startedAt = Date().addingTimeInterval(-pos)
                self.flush()
            }
        }
        t.resume()
        driftTimer = t
    }

    private func startRetry() {
        guard retryTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.active else { self.stopRetry(); return }
            self.lastKey = nil
            self.flush()
        }
        t.resume()
        retryTimer = t
    }

    private func stopRetry() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func stopTimers() {
        driftTimer?.cancel()
        driftTimer = nil
        stopRetry()
    }

    private func notifyUI() {
        onChange?(active ? track : nil, connected)
    }
}
