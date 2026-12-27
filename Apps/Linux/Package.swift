// swift-tools-version: 6.0
// Binzip for Linux - native GTK 4 front end (also builds on macOS with Homebrew's gtk4 for testing).
import PackageDescription

let package = Package(
    name: "BinzipLinux",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "Binzip", path: "../..")],
    targets: [
        .systemLibrary(
            name: "CGtk",
            path: "Sources/CGtk",
            pkgConfig: "gtk4",
            providers: [.apt(["libgtk-4-dev"]), .brew(["gtk4"])]
        ),
        .executableTarget(
            name: "binzip-gtk",
            dependencies: [
                "CGtk",
                .product(name: "BinzipEngine", package: "Binzip"),
                .product(name: "BinzipShared", package: "Binzip"),
            ],
            path: "Sources/BinzipGtk",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
