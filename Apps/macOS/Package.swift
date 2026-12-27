// swift-tools-version: 6.0
// Binzip for macOS - native SwiftUI/AppKit front end. Build the .app with scripts/build-mac-app.sh.
import PackageDescription

let package = Package(
    name: "BinzipMac",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "Binzip", path: "../..")],
    // Use a distinct target name on case-insensitive volumes shared with the binzip CLI.
    targets: [
        .executableTarget(
            name: "BinzipDesktop",
            dependencies: [.product(name: "BinzipEngine", package: "Binzip")],
            path: "Sources/Binzip",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "BinzipMacTests",
            dependencies: ["BinzipDesktop", .product(name: "BinzipEngine", package: "Binzip")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
