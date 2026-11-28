// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AppleMusicRPC",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "AppleMusicRPC",
            path: "Sources/AppleMusicRPC"
        )
    ],
    swiftLanguageVersions: [.v5]
)
