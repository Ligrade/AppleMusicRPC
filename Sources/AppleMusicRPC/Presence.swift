import Foundation

struct Track: Equatable {
    var id: String
    var name: String
    var artist: String
    var album: String
    /// Seconds. nil for radio / live streams.
    var duration: Double?
    /// Artwork URL given by the player itself (MPRIS on Linux), if any.
    var artworkURL: String? = nil
    /// Album artist, when the player gives it (used to find covers in your own covers host).
    var albumArtist: String? = nil
}

/// What happens to the Discord presence when the music is paused.
enum PauseMode: String, CaseIterable {
    case off      // clear immediately
    case short    // keep 15 minutes (AMRPC_PAUSE_MINUTES)
    case always   // keep until the player quits

    var title: String {
        switch self {
        case .off: return L("Effacer tout de suite", "Clear immediately")
        case .short: return L("Garder 15 minutes", "Keep for 15 minutes")
        case .always: return L("Garder tant que Musique est ouverte", "Keep while Music is open")
        }
    }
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
    /// What to show after pausing (frozen card with a pause badge, or nothing).
    var pauseMode: PauseMode = .short {
        didSet {
            pauseExpiry?.cancel()
            pauseExpiry = nil
            notifyUI()
            schedule(after: 0)
        }
    }
    static let pauseGrace: TimeInterval = {
        if let v = setting("PAUSE_MINUTES"), let m = Double(v), m >= 0 { return m * 60 }
        return 15 * 60
    }()
    static let pauseIconURL = "https://cdn.jsdelivr.net/gh/Ligrade/AppleMusicRPC@main/assets/pause.png"
    /// Shown when no artwork is found: the white Music icon, instead of the Discord application's red one.
    static let musicIconURL = "https://cdn.jsdelivr.net/gh/Ligrade/AppleMusicRPC@main/assets/music.png"

    private(set) var track: Track?
    private(set) var playing = false
    private(set) var connected = false
    private var startedAt = Date()
    private var store: StoreInfo?
    private var storeTrackID: String?
    private var lastKey: String?
    /// Key of the latest activity handed to Discord (nil once the presence was cleared).
    private var sentKey: String?
    private var pending: DispatchWorkItem?
    private var driftTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    /// Next retry delay: doubles after each failed attempt, reset once Discord accepts an update.
    private var retryDelay: TimeInterval = 15
    /// Discord drops updates beyond ~5 per 20 s: keep sends at least this far apart.
    private static let minSendInterval: TimeInterval = 4
    private var lastSend: Date?
    private var pausedSince: Date?
    /// Set while the artwork of the current track is being looked up.
    private var lookupStarted: Date?
    /// Discord drops updates beyond ~5 per 20 s, so a new track waits (briefly) for its artwork
    /// and goes out in one update instead of two.
    private static let artworkWait: TimeInterval = 3
    private var pauseExpiry: DispatchWorkItem?

    /// Paused, and the pause mode still wants the card shown.
    var showingPaused: Bool {
        guard !playing, track != nil, let since = pausedSince else { return false }
        switch pauseMode {
        case .off: return false
        case .always: return true
        case .short: return Date().timeIntervalSince(since) < Self.pauseGrace
        }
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
            let start = Date().addingTimeInterval(-max(0, position))
            // Repeated notifications for the same track: ignore position jitter so the
            // dedup key stays the same and no extra update goes out.
            let sameTrack = playing && track?.id == t.id
            if !sameTrack || abs(start.timeIntervalSince(startedAt)) >= 2 { startedAt = start }
            track = t
            playing = true
            pausedSince = nil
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
            sentKey = nil
            if lastKey != nil || connected {
                lastKey = nil
                discord.setActivity(nil)
            }
            return
        }
        if let started = lookupStarted {
            let waited = Date().timeIntervalSince(started)
            if waited < Self.artworkWait {
                schedule(after: Self.artworkWait - waited)
                return
            }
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
        if let last = lastSend, Date().timeIntervalSince(last) < Self.minSendInterval {
            // Too soon after the previous update: send the latest state at the end of the window.
            schedule(after: Self.minSendInterval - Date().timeIntervalSince(last))
            return
        }
        lastKey = key
        sentKey = key
        lastSend = Date()
        discord.setActivity(activity) { [weak self] result in
            guard let self else { return }
            switch result {
            case .ok, .rejected:
                // A reconnect during this send may have cleared lastKey: it was delivered (or
                // will never be accepted), so do not send it again.
                if self.lastKey == nil, self.sentKey == key { self.lastKey = key }
                self.stopRetry()
            case .failed:
                if self.lastKey == key { self.lastKey = nil }
                if self.active { self.startRetry() }
            }
        }
    }

    /// One-shot: clears the paused presence when the grace period ends.
    private func schedulePauseExpiry() {
        guard pauseMode == .short, pauseExpiry == nil, let since = pausedSince else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pauseExpiry = nil
            self?.notifyUI()
            self?.flush()
        }
        pauseExpiry = work
        let remaining = max(0, Self.pauseGrace - Date().timeIntervalSince(since)) + 1
        // Wall clock, so time spent asleep counts toward the grace period.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + remaining, execute: work)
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
            // Without timestamps Discord runs its own elapsed counter. A start date far in the
            // future freezes the card on an empty bar at 0:00 instead.
            let farMs = Int64((since.timeIntervalSince1970 + 10 * 365 * 86_400) * 1000)
            var timestamps: [String: Any] = ["start": farMs]
            if let d = t.duration, d > 0 { timestamps["end"] = farMs + Int64(d * 1000) }
            a["timestamps"] = timestamps
        }

        let info = (storeTrackID == t.id) ? store : nil
        var assets: [String: Any] = [:]
        assets["large_image"] = validURL(info?.artworkURL) ?? validURL(t.artworkURL) ?? Self.musicIconURL
        if let album = discordText(t.album) { assets["large_text"] = album }
        if let url = validURL(info?.albumURL) { assets["large_url"] = url }
        if paused {
            assets["small_image"] = Self.pauseIconURL
            assets["small_text"] = L("En pause", "Paused")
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
        lookupStarted = Date()
        artwork.lookup(t) { [weak self] info in
            guard let self, self.storeTrackID == t.id else { return }
            self.lookupStarted = nil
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

    /// One-shot timer with exponential backoff (15 s up to 5 min) while Discord is unreachable.
    private func startRetry() {
        guard retryTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + retryDelay, leeway: .seconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.retryTimer?.cancel()
            self.retryTimer = nil
            guard self.active else { return }
            self.retryDelay = min(self.retryDelay * 2, 300)
            self.lastKey = nil
            self.flush()
        }
        t.resume()
        retryTimer = t
    }

    private func stopRetry() {
        retryTimer?.cancel()
        retryTimer = nil
        retryDelay = 15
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
