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
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private static let country: String = {
        if let c = ProcessInfo.processInfo.environment["AMRPD_COUNTRY"], c.count == 2 { return c.lowercased() }
        // "fr_FR" / "en_US@rg=frzzzz" -> "fr"
        let id = Locale.current.identifier
        if let r = id.range(of: "rg=") { return String(id[r.upperBound...].prefix(2)).lowercased() }
        let parts = id.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "@" || $0 == "." })
        if parts.count >= 2, parts[1].count == 2 { return parts[1].lowercased() }
        return "us"
    }()

    /// Calls back on the main queue. Runs at most a handful of requests per new track.
    func lookup(_ track: Track, completion: @escaping (StoreInfo?) -> Void) {
        let key = "\(track.artist)|\(track.album)|\(track.name)".lowercased()
        if let hit = cache[key] { completion(hit); return }
        DispatchQueue.global(qos: .utility).async {
            let info = self.find(track)
            DispatchQueue.main.async {
                if let info { self.store(key, info) }
                completion(info)
            }
        }
    }

    private func find(_ track: Track) -> StoreInfo? {
        // 1. Free-text song search: fast, finds most popular tracks.
        if let results = request("search", ["term": "\(Self.clean(track.name)) \(track.artist)", "entity": "song", "limit": "10"]),
           let info = Self.bestMatch(results, for: track) {
            return info
        }
        // 2. The search index misses many smaller artists: go artist -> albums -> tracks instead.
        // Several artists can share a name ("SMS"): try the first few exact matches.
        guard !track.artist.isEmpty,
              let artists = request("search", ["term": track.artist, "entity": "musicArtist", "limit": "15"])
        else { return nil }
        for artist in artists.filter({ Self.same($0["artistName"], track.artist) }).prefix(4) {
            if let info = findInArtist(artist, track) { return info }
        }
        return nil
    }

    private func findInArtist(_ artist: [String: Any], _ track: Track) -> StoreInfo? {
        guard let artistID = artist["artistId"] as? Int,
              let albums = request("lookup", ["id": String(artistID), "entity": "album", "limit": "200"])
        else { return nil }

        let wanted = Self.clean(track.album).lowercased()
        let collections = albums.filter { ($0["wrapperType"] as? String) == "collection" }
        guard let album = collections.first(where: { Self.same($0["collectionName"], track.album) })
                ?? collections.first(where: { Self.clean($0["collectionName"] as? String ?? "").lowercased() == wanted })
        else { return nil }

        var info = StoreInfo(
            artworkURL: (album["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100bb", with: "512x512bb"),
            trackURL: nil,
            albumURL: album["collectionViewUrl"] as? String,
            artistURL: artist["artistLinkUrl"] as? String
        )
        if let albumID = album["collectionId"] as? Int,
           let songs = request("lookup", ["id": String(albumID), "entity": "song", "limit": "200"]) {
            let name = Self.clean(track.name).lowercased()
            let song = songs.first(where: { Self.same($0["trackName"], track.name) })
                ?? songs.first(where: { Self.clean($0["trackName"] as? String ?? "").lowercased() == name })
            info.trackURL = song?["trackViewUrl"] as? String
        }
        return info
    }

    private static func same(_ value: Any?, _ s: String) -> Bool {
        (value as? String)?.caseInsensitiveCompare(s) == .orderedSame
    }

    /// Synchronous GET on the iTunes Search API (called off the main thread).
    private func request(_ endpoint: String, _ params: [String: String]) -> [[String: Any]]? {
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
        guard let best = results.max(by: { score($0) < score($1) }), score(best) >= 4 else { return nil }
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
