// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TokenglassKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TokenglassKit", targets: ["TokenglassKit"]),
    ],
    targets: [
        .target(name: "TokenglassKit"),
        .executableTarget(name: "tgprobe", dependencies: ["TokenglassKit"]),
        .testTarget(
            name: "TokenglassKitTests",
            dependencies: ["TokenglassKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
