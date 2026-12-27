// SPDX-License-Identifier: MIT
// Binzip for Linux - the colored two-tone icons shared with the macOS and Windows apps
// (rendered from assets/icons/svg). Installed to <prefix>/share/binzip/icons; a build run
// from the source tree uses assets/icons/png directly.

import CGtk
import Foundation

enum Icons {
    private static let folder: URL? = {
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["BINZIP_ICONS"] { candidates.append(URL(fileURLWithPath: env)) }
        candidates.append(executableURL.deletingLastPathComponent().appendingPathComponent("../share/binzip/icons").standardizedFileURL)
        // Apps/Linux/Sources/BinzipGtk/Icons.swift -> repository root
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardizedFileURL
        candidates.append(root.appendingPathComponent("assets/icons/png"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("open-48.png").path) }
    }()

    /// Whether the dark variants should be used (Binzip's theme setting, or GTK's own preference).
    static var dark = false

    /// An image of the named icon shown at `size` pixels, or the fallback symbolic theme icon.
    static func image(_ name: String, size: Int32, fallback: String) -> Widget {
        // A file at least twice the display size stays sharp on HiDPI screens.
        let file = [24, 48, 96].first { $0 >= Int(size) * 2 } ?? 96
        if let folder {
            let url = folder.appendingPathComponent("\(name)\(dark ? "-dark" : "")-\(file).png")
            if FileManager.default.fileExists(atPath: url.path), let img = gtk_image_new_from_file(url.path) {
                gtk_image_set_pixel_size(cast(img), size)
                return img
            }
        }
        let img = gtk_image_new_from_icon_name(fallback)!
        gtk_image_set_pixel_size(cast(img), size)
        return img
    }
}
