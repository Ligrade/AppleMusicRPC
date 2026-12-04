import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct StoreInfo {
    var artworkURL: String?
    var trackURL: String?
    var albumURL: String?
    var artistURL: String?
}

/// Finds album artwork and Apple Music links through the public iTunes Search API (no key needed).
/// One request per new track, cached in memory.
final class ArtworkLookup {
    private var cache: [String: StoreInfo] = [:]
    private var order: [String] = []
    /// Tracks the store definitely does not have (every request answered), so replays skip the search.
    private var misses = Set<String>()
    /// One lookup at a time; a newer track makes the running one stop at its next request.
    private let queue = DispatchQueue(label: "artwork.lookup", qos: .utility)
    private let lock = NSLock()
    private var _generation = 0
    private var generation: Int {
        get { lock.lock(); defer { lock.unlock() }; return _generation }
        set { lock.lock(); _generation = newValue; lock.unlock() }
    }
    // Only touched on `queue`.
    private var jobGeneration = 0
    private var requestFailed = false
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private static let country: String = {
        if let c = setting("COUNTRY"), c.count == 2 { return c.lowercased() }
        // "fr_FR" / "en_US@rg=frzzzz" -> "fr"
        let id = Locale.current.identifier
        if let r = id.range(of: "rg=") { return String(id[r.upperBound...].prefix(2)).lowercased() }
        let parts = id.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "@" || $0 == "." })
        if parts.count >= 2, parts[1].count == 2 { return parts[1].lowercased() }
        return "us"
    }()

    /// Your own covers host (the "pochettes-musique" Worker that FLAC to AppleMusic uploads to), for albums
    /// the store does not have. Off unless set: AMRPC_COVERS_URL, or
    /// `defaults write io.github.ligrade.AppleMusicRPC CoversURL https://...` for the Mac app.
    private static let coversURL: String? = {
        let url = setting("COVERS_URL") ?? UserDefaults.standard.string(forKey: "CoversURL")
        guard let url, url.hasPrefix("https://") else { return nil }
        return url.hasSuffix("/") ? String(url.dropLast()) : url
    }()

    /// Calls back on the main queue. Runs at most a handful of requests per new track.
    func lookup(_ track: Track, completion: @escaping (StoreInfo?) -> Void) {
        let key = "\(track.artist)|\(track.album)|\(track.name)".lowercased()
        generation += 1 // also stops a lookup still running for the previous track
        let gen = generation
        if let hit = cache[key] { completion(hit); return }
        let knownMiss = misses.contains(key)
        if knownMiss && Self.coversURL == nil { completion(nil); return }
        queue.async {
            guard gen == self.generation else { return } // superseded before it started
            self.jobGeneration = gen
            self.requestFailed = false
            // Your own covers host wins: it holds the cover of the album you actually have, while
            // the store may only know the song from a compilation. Not cached as a miss, so a cover
            // uploaded while the app runs shows up the next time the track plays.
            let own = self.ownCover(track)
            let found = knownMiss ? nil : self.find(track)
            let storeMiss = !knownMiss && found == nil && !self.requestFailed
            var info = found
            if let own {
                // Keep the song link, drop the store's album (it may be another one).
                info = StoreInfo(artworkURL: own, trackURL: found?.trackURL, artistURL: found?.artistURL)
            }
            DispatchQueue.main.async {
                if let info { self.store(key, info) }
                if storeMiss {
                    if self.misses.count >= 500 { self.misses.removeAll() }
                    self.misses.insert(key)
                }
                completion(info)
            }
        }
    }

    /// FNV-1a 64-bit of "album artist\nalbum" (normalized), in hex. Must match FLAC to AppleMusic's cle_pochette().
    static func coverKey(albumArtist: String, album: String) -> String {
        func norm(_ s: String) -> String {
            s.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var h: UInt64 = 0xcbf29ce484222325
        for byte in (norm(albumArtist) + "\n" + norm(album)).utf8 {
            h = (h ^ UInt64(byte)) &* 0x100000001b3
        }
        let hex = String(h, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    /// URL of the track's cover in your covers host, if it is there (checked first: Discord shows
    /// a broken image for a missing one). Called on `queue`.
    private func ownCover(_ track: Track) -> String? {
        guard let base = Self.coversURL, jobGeneration == generation, !track.album.isEmpty else { return nil }
        let artist = (track.albumArtist?.isEmpty == false) ? track.albumArtist! : track.artist
        let url = "\(base)/\(Self.coverKey(albumArtist: artist, album: track.album)).jpg"
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 3 // runs before the store search: don't hold the presence back
        var ok = false
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { _, response, error in
            ok = error == nil && (response as? HTTPURLResponse)?.statusCode == 200
            done.signal()
        }.resume()
        done.wait()
        log("Own cover \(ok ? "found" : "missing"): \(url)")
        return ok ? url : nil
    }

    private func find(_ track: Track) -> StoreInfo? {
        // 1. Free-text song search: fast, finds most popular tracks.
        if let results = request("search", ["term": "\(Self.clean(track.name)) \(track.artist)", "entity": "song", "limit": "10"]),
           let info = Self.bestMatch(results, for: track) {
            return info
        }
        // 2. The search index misses many smaller artists: go artist -> albums -> tracks instead.
        // Several artists can share a name ("SMS"): try the first few exact matches.
        // Duets ("Stick Cmf & Swed") have no artist page of their own: also try each name.
        var tried = Set<Int>()
        var attempts = 0
        for name in Self.artistNames(track.artist) {
            guard let artists = request("search", ["term": name, "entity": "musicArtist", "limit": "15"]) else { continue }
            for artist in artists.filter({ Self.same($0["artistName"], name) }) {
                guard let id = artist["artistId"] as? Int, tried.insert(id).inserted else { continue }
                if let info = findInArtist(artist, track) { return info }
                attempts += 1
                if attempts >= 4 { return nil }
            }
        }
        return nil
    }

    /// "A & B, C feat. D" -> ["A & B, C feat. D", "A", "B", "C", "D"]
    static func artistNames(_ artist: String) -> [String] {
        let full = artist.trimmingCharacters(in: .whitespaces)
        guard !full.isEmpty else { return [] }
        let parts = full.replacingOccurrences(
            of: #"\s*(?:&|,|\+|/|\bfeat\.?|\bft\.?|\bfeaturing|\bx|\bet|\band)\s+"#,
            with: "\u{1}", options: [.regularExpression, .caseInsensitive]
        ).split(separator: "\u{1}").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var out = [full]
        for p in parts where !out.contains(where: { $0.caseInsensitiveCompare(p) == .orderedSame }) { out.append(p) }
        return out
    }

    private func findInArtist(_ artist: [String: Any], _ track: Track) -> StoreInfo? {
        guard let artistID = artist["artistId"] as? Int,
              let albums = request("lookup", ["id": String(artistID), "entity": "album", "limit": "200"])
        else { return nil }

        let wanted = Self.key(track.album)
        let collections = albums.filter { ($0["wrapperType"] as? String) == "collection" }
        guard let album = collections.first(where: { Self.same($0["collectionName"], track.album) })
                ?? collections.first(where: { !wanted.isEmpty && Self.key($0["collectionName"] as? String ?? "") == wanted })
        else {
            // The local album name often differs from the store's ("Un MC De Plus" vs "1 MC 2 plus"):
            // look for the title among all the artist's songs instead.
            return findInSongs(artistID, artist, track)
        }

        var info = StoreInfo(
            artworkURL: Self.bigArt(album["artworkUrl100"]),
            trackURL: nil,
            albumURL: album["collectionViewUrl"] as? String,
            artistURL: artist["artistLinkUrl"] as? String
        )
        if let albumID = album["collectionId"] as? Int,
           let songs = request("lookup", ["id": String(albumID), "entity": "song", "limit": "200"]) {
            info.trackURL = Self.pickSong(songs, track)?["trackViewUrl"] as? String
        }
        return info
    }

    private func findInSongs(_ artistID: Int, _ artist: [String: Any], _ track: Track) -> StoreInfo? {
        guard let songs = request("lookup", ["id": String(artistID), "entity": "song", "limit": "200"]),
              let song = Self.pickSong(songs, track)
        else { return nil }
        return StoreInfo(
            artworkURL: Self.bigArt(song["artworkUrl100"]),
            trackURL: song["trackViewUrl"] as? String,
            albumURL: song["collectionViewUrl"] as? String,
            artistURL: artist["artistLinkUrl"] as? String
        )
    }

    /// Same title (ignoring case, accents, punctuation, "(Remastered)"...); the closest duration wins.
    /// "Dégénéré(s)" locally vs "Dégénérés" on the store: also compare with the brackets kept,
    /// and accept a near-identical title when the duration matches to the second.
    private static func pickSong(_ results: [[String: Any]], _ track: Track) -> [String: Any]? {
        let names = keys(track.name)
        guard !names.isEmpty else { return nil }
        let d = track.duration ?? 0
        func gap(_ r: [String: Any]) -> Double {
            guard d > 0, let ms = (r["trackTimeMillis"] as? NSNumber)?.doubleValue else { return .infinity }
            return abs(ms / 1000 - d)
        }
        let tracks = results.filter { ($0["wrapperType"] as? String) == "track" }
        let exact = tracks.filter { !keys($0["trackName"] as? String ?? "").isDisjoint(with: names) }
        if !exact.isEmpty { return d > 0 ? exact.min(by: { gap($0) < gap($1) }) : exact.first }
        guard d > 0 else { return nil }
        return tracks.filter { r in
            gap(r) <= 1.5 && keys(r["trackName"] as? String ?? "").contains { k in
                names.contains { n in min(k.count, n.count) >= 4 && (k.hasPrefix(n) || n.hasPrefix(k)) }
            }
        }.min(by: { gap($0) < gap($1) })
    }

    private static func keys(_ s: String) -> Set<String> {
        Set([key(s), fold(s)].filter { !$0.isEmpty })
    }

    private static func bigArt(_ value: Any?) -> String? {
        (value as? String)?.replacingOccurrences(of: "100x100bb", with: "512x512bb")
    }

    /// "Pluie de Sang (Remastered)" -> "pluiedesang"
    static func key(_ s: String) -> String { fold(clean(s)) }

    /// Lowercase, no accents, letters and digits only.
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    private static func same(_ value: Any?, _ s: String) -> Bool {
        (value as? String)?.caseInsensitiveCompare(s) == .orderedSame
    }

    /// Synchronous GET on the iTunes Search API (called on `queue`).
    /// Returns nil, and marks the lookup as not definitive, on a network error or once a newer lookup was asked for.
    private func request(_ endpoint: String, _ params: [String: String]) -> [[String: Any]]? {
        guard jobGeneration == generation else { requestFailed = true; return nil }
        var comps = URLComponents(string: "https://itunes.apple.com/\(endpoint)")!
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
            + [URLQueryItem(name: "country", value: Self.country)]
        guard let url = comps.url else { return nil }
        var results: [[String: Any]]?
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: url) { data, _, error in
            if let data, error == nil,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                results = json["results"] as? [[String: Any]]
            }
            done.signal()
        }.resume()
        done.wait()
        if results == nil { requestFailed = true }
        return results
    }

    private func store(_ key: String, _ info: StoreInfo) {
        cache[key] = info
        order.append(key)
        if order.count > 200 { cache.removeValue(forKey: order.removeFirst()) }
    }

    private static func bestMatch(_ results: [[String: Any]], for track: Track) -> StoreInfo? {
        let album = clean(track.album).lowercased()
        let artist = track.artist.lowercased()
        let names = artistNames(track.artist).map { $0.lowercased() }
        /// Same artist, or one of the names of a duet: an album title alone ("Greatest Hits") is not enough.
        func artistMatches(_ r: [String: Any]) -> Bool {
            let rArtist = (r["artistName"] as? String ?? "").lowercased()
            guard !names.isEmpty else { return true }
            guard !rArtist.isEmpty else { return false }
            return names.contains { rArtist.contains($0) || $0.contains(rArtist) }
        }
        func score(_ r: [String: Any]) -> Int {
            var s = 0
            if (r["collectionName"] as? String)?.lowercased() == track.album.lowercased() { s += 3 }
            let rAlbum = clean(r["collectionName"] as? String ?? "").lowercased()
            let rArtist = (r["artistName"] as? String ?? "").lowercased()
            if !album.isEmpty, rAlbum == album { s += 4 }
            else if !album.isEmpty, rAlbum.contains(album) || album.contains(rAlbum) { s += 2 }
            if rArtist == artist { s += 2 } else if rArtist.contains(artist) || artist.contains(rArtist) { s += 1 }
            return s
        }
        guard let best = results.filter(artistMatches).max(by: { score($0) < score($1) }), score(best) >= 4 else { return nil }
        let art = (best["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100bb", with: "512x512bb")
        return StoreInfo(
            artworkURL: art,
            trackURL: best["trackViewUrl"] as? String,
            albumURL: best["collectionViewUrl"] as? String,
            artistURL: best["artistViewUrl"] as? String
        )
    }

    /// "Insight (2019 Digital Master)" -> "Insight", "Album - Single" -> "Album"
    static func clean(_ s: String) -> String {
        var out = s
        for pattern in [#"\s*[\(\[][^\)\]]*[\)\]]"#, #"\s+-\s+(Single|EP)$"#] {
            out = out.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        out = out.trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? s : out
    }
}
