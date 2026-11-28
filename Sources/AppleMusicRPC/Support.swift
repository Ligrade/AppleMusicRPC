import Foundation

enum AppInfo {
    static let name = "AppleMusicRPC"
    static let version = "0.2.2"

    /// Public Discord application named "Apple Music" (so Discord shows "Listening to Apple Music").
    /// Override with the DISCORD_CLIENT_ID environment variable.
    static let defaultClientID = "773825528921849856"

    static var clientID: String {
        if let id = ProcessInfo.processInfo.environment["DISCORD_CLIENT_ID"], !id.isEmpty { return id }
        return defaultClientID
    }
}

/// Minimal FR/EN localisation, based on the user's preferred language.
let isFrench: Bool = (Locale.preferredLanguages.first ?? "en").hasPrefix("fr")
func L(_ fr: String, _ en: String) -> String { isFrench ? fr : en }

let verbose = setting("DEBUG") != nil
    || CommandLine.arguments.contains("--verbose")

func log(_ message: @autoclosure () -> String) {
    guard verbose else { return }
    let line = "[\(AppInfo.name)] \(message())\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
}

func warn(_ message: String) {
    FileHandle.standardError.write("[\(AppInfo.name)] \(message)\n".data(using: .utf8)!)
}

/// Discord requires 2...limit characters for text fields. It counts code units, not visible
/// characters, so measure in UTF-16 (the stricter count) and cut on whole characters.
func discordText(_ s: String?, limit: Int = 128) -> String? {
    guard var s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    if s.utf16.count > limit {
        var out = ""
        var units = 0
        for c in s {
            let n = c.utf16.count
            if units + n > limit - 1 { break }
            out.append(c)
            units += n
        }
        s = out + "…"
    }
    if s.unicodeScalars.count < 2 { s += " " + String(repeating: "\u{2800}", count: 1) } // pad with an invisible braille blank
    return s
}

func validURL(_ s: String?, limit: Int = 256) -> String? {
    guard let s, s.hasPrefix("https://") || s.hasPrefix("http://"), s.utf8.count <= limit else { return nil }
    return s
}

/// AMRPC_<name> environment variable (AMRPD_<name>, the pre-0.1.5 name, still works).
func setting(_ name: String) -> String? {
    let env = ProcessInfo.processInfo.environment
    return env["AMRPC_" + name] ?? env["AMRPD_" + name]
}
