import Foundation

if CommandLine.arguments.contains("--version") {
    print("\(AppInfo.name) \(AppInfo.version)")
    exit(0)
}

// Debug: AppleMusicRPC --lookup "<title>" "<artist>" "<album>"
if let i = CommandLine.arguments.firstIndex(of: "--lookup"), CommandLine.arguments.count >= i + 4 {
    let a = CommandLine.arguments
    let t = Track(id: "debug", name: a[i + 1], artist: a[i + 2], album: a[i + 3], duration: nil)
    ArtworkLookup().lookup(t) { info in
        print(info.map { "art: \($0.artworkURL ?? "-")\ntrack: \($0.trackURL ?? "-")\nalbum: \($0.albumURL ?? "-")" } ?? "not found")
        exit(0)
    }
    dispatchMain()
}

#if os(macOS)
runMacApp()
#else
runLinuxDaemon()
#endif
