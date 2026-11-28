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
/// No timers run unless a track is actually playing.
final class PresenceController {
    private let discord: DiscordIPC
    private let artwork = ArtworkLookup()

    /// Returns the live playback position in seconds, used to catch seeks while playing.
    var positionProvider: (() -> Double?)?
    /// UI hook: (current track if playing, Discord connected).
    var onChange: ((Track?, Bool) -> Void)?

    var enabled = true { didSet { schedule(after: 0) } }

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

    init(clientID: String) {
        discord = DiscordIPC(clientID: clientID)
        discord.onConnectionChange = { [weak self] up in
            guard let self else { return }
            self.connected = up
            if !up, self.lastKey != nil {
                // Discord went away while we were showing something: try again later.
                self.lastKey = nil
                if self.playing { self.startRetry() }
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
            startedAt = Date().addingTimeInterval(-max(0, position))
        case let .paused(t):
            if let t { track = t }
            playing = false
        case .stopped:
            track = nil
            playing = false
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
        guard enabled, playing, let track else {
            stopTimers()
            if lastKey != nil || connected {
                lastKey = nil
                discord.setActivity(nil)
            }
            return
        }
        let activity = buildActivity(track)
        let start = Int(startedAt.timeIntervalSince1970 / 2) // 2 s tolerance
        let key = "\(track.id)|\(start)|\(activity["assets"].map { "\($0)" } ?? "")"
        startDriftTimer()
        guard key != lastKey else { return }
        lastKey = key
        discord.setActivity(activity) { [weak self] ok in
            guard let self else { return }
            if ok {
                self.stopRetry()
            } else {
                if self.lastKey == key { self.lastKey = nil }
                if self.playing { self.startRetry() }
            }
        }
    }

    private func buildActivity(_ t: Track) -> [String: Any] {
        var a: [String: Any] = [
            "type": 2,               // "Listening to"
            "status_display_type": 1, // status shows the artist: "Listening to <artist>"; the card still says Apple Music
            "details": discordText(t.name) ?? L("Titre inconnu", "Unknown track"),
        ]
        if let artist = discordText(t.artist) { a["state"] = artist }

        let startMs = Int64(startedAt.timeIntervalSince1970 * 1000)
        var timestamps: [String: Any] = ["start": startMs]
        if let d = t.duration, d > 0 { timestamps["end"] = startMs + Int64(d * 1000) }
        a["timestamps"] = timestamps

        let info = (storeTrackID == t.id) ? store : nil
        var assets: [String: Any] = [:]
        if let image = validURL(info?.artworkURL) ?? validURL(t.artworkURL) {
            assets["large_image"] = image
            if let album = discordText(t.album) { assets["large_text"] = album }
            if let url = validURL(info?.albumURL) { assets["large_url"] = url }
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
            if self.playing { self.schedule(after: 0) }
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
            guard self.playing else { self.stopRetry(); return }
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
        onChange?(playing ? track : nil, connected)
    }
}
