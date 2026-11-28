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

    /// Calls back on the main queue.
    func lookup(_ track: Track, completion: @escaping (StoreInfo?) -> Void) {
        let key = "\(track.artist)|\(track.album)|\(track.name)".lowercased()
        if let hit = cache[key] { completion(hit); return }

        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            .init(name: "term", value: "\(Self.clean(track.name)) \(track.artist)"),
            .init(name: "entity", value: "song"),
            .init(name: "limit", value: "10"),
            .init(name: "country", value: Self.country),
        ]
        guard let url = comps.url else { completion(nil); return }

        session.dataTask(with: url) { data, _, error in
            var info: StoreInfo?
            if let data, error == nil,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let results = json["results"] as? [[String: Any]] {
                info = Self.bestMatch(results, for: track)
            }
            DispatchQueue.main.async {
                if let info { self.store(key, info) }
                completion(info)
            }
        }.resume()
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
        guard let best = results.max(by: { score($0) < score($1) }), score(best) >= 2 else { return nil }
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
