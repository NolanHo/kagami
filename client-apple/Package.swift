// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KagamiApple",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "StreamCore", targets: ["StreamCore"]),
        .executable(name: "KagamiMac", targets: ["KagamiMac"])
    ],
    targets: [
        .target(
            name: "StreamCore",
            path: "Sources/StreamCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "KagamiMac",
            dependencies: ["StreamCore"],
            path: "Sources/KagamiMac",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
