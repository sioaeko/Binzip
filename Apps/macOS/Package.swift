// swift-tools-version: 6.0
// Binzip for macOS - native SwiftUI/AppKit front end. Build the .app with scripts/build-mac-app.sh.
import PackageDescription

let package = Package(
    name: "BinzipMac",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "Binzip", path: "../..")],
    targets: [
        .executableTarget(
            name: "Binzip",
            dependencies: [.product(name: "BinzipEngine", package: "Binzip")],
            path: "Sources/Binzip",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "BinzipMacTests",
            dependencies: ["Binzip", .product(name: "BinzipEngine", package: "Binzip")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
