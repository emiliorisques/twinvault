// swift-tools-version: 6.0
import PackageDescription

// The Stream Deck key that turns red while TwinVault records. Apart from the
// app's package on purpose: no third-party code and no TwinVault code.
let package = Package(
    name: "TwinVaultLight",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "RecordingLight"),
        .executableTarget(name: "TwinVaultLight", dependencies: ["RecordingLight"]),
        .testTarget(name: "RecordingLightTests", dependencies: ["RecordingLight", "TwinVaultLight"])
    ]
)
