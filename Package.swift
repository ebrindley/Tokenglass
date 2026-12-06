// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TokenglassKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TokenglassKit", targets: ["TokenglassKit"]),
        .library(name: "TokenglassUpdater", targets: ["TokenglassUpdater"]),
    ],
    targets: [
        .target(name: "TokenglassKit"),
        // Self-update from GitHub Releases; no dependency on the rest of the app.
        .target(name: "TokenglassUpdater"),
        .executableTarget(name: "tgprobe", dependencies: ["TokenglassKit"]),
        .testTarget(
            name: "TokenglassKitTests",
            dependencies: ["TokenglassKit"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "TokenglassUpdaterTests", dependencies: ["TokenglassUpdater"]),
    ]
)
