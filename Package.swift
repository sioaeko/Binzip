// swift-tools-version: 6.0
// Binzip - open-source archiver.
import PackageDescription

let package = Package(
    name: "Binzip",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "BinzipEngine", targets: ["BinzipEngine"]),
        .library(name: "BinzipShared", targets: ["BinzipShared"]),
        .executable(name: "binzip", targets: ["binzip"]),
    ],
    targets: [
        // Binzip archive engine: codecs, crypto and container formats in pure Swift.
        .target(
            name: "BinzipEngine",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // UI-independent helpers for the Linux (GTK) front end.
        .target(
            name: "BinzipShared",
            dependencies: ["BinzipEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Command line tool (macOS, Windows, Linux).
        .executableTarget(
            name: "binzip",
            dependencies: ["BinzipEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "BinzipEngineTests",
            dependencies: ["BinzipEngine", "BinzipShared"],
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
