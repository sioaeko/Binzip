// SPDX-License-Identifier: MIT
// BinzipEngine - extraction path safety (zip-slip protection) and naming helpers.

import Foundation

/// Files that operating systems leave behind (Finder and Explorer metadata, AppleDouble "._"
/// companions, the __MACOSX folder of Finder-made ZIPs). Binzip can leave them out.
public enum SystemFiles {
    private static let names: Set<String> = [
        ".ds_store", "__macosx", "thumbs.db", "ehthumbs.db", "desktop.ini", ".spotlight-v100",
        ".trashes", ".fseventsd", ".temporaryitems", ".documentrevisions-v100", ".apdisk",
    ]

    /// Whether one file or folder name is system metadata.
    public static func isSystemName(_ name: String) -> Bool {
        name.hasPrefix("._") || names.contains(name.lowercased())
    }

    /// Whether any component of an archive path ("a/__MACOSX/b") is system metadata.
    public static func isSystemPath(_ path: String) -> Bool {
        path.split(separator: "/").contains { isSystemName(String($0)) }
    }
}

public enum PathSafety {
    private static let windowsReserved: Set<String> = [
        "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    ]

    static func sanitize(segment: String) -> String {
        var s = String(segment.unicodeScalars.map { $0.value < 0x20 ? "_" : Character($0) })
        #if os(Windows)
        s = String(s.map { "<>:\"|?*".contains($0) ? "_" : $0 })
        while s.hasSuffix(" ") || s.hasSuffix(".") { s.removeLast() }
        if s.isEmpty { s = "_" }
        let stem = s.split(separator: ".", maxSplits: 1).first.map(String.init)?.uppercased() ?? ""
        if windowsReserved.contains(stem) { s = "_" + s }
        #endif
        if s == "." || s == ".." { s = "_" }
        return s
    }

    /// Relative path that is safe below a destination folder, or nil if it would escape.
    public static func safeRelativePath(_ path: String) -> String? {
        let parts = normalizeArchivePath(path).split(separator: "/").map(String.init)
        if parts.isEmpty { return nil }
        if parts.contains("..") { return nil }
        return parts.map(sanitize(segment:)).joined(separator: "/")
    }

    /// destination + relative, guaranteed to stay inside destination.
    public static func join(_ destination: URL, _ relative: String) -> URL? {
        guard let safe = safeRelativePath(relative) else { return nil }
        let base = destination.standardizedFileURL
        let url = base.appendingPathComponent(safe).standardizedFileURL
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        #if os(Windows)
        guard url.path.lowercased().hasPrefix(basePath.lowercased()) else { return nil }
        #else
        guard url.path.hasPrefix(basePath) else { return nil }
        #endif
        return url
    }

    /// "dir/name.txt" -> "dir/name (2).txt" (first free name).
    public static func uniqueURL(_ url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = ext.isEmpty ? url.lastPathComponent : String(url.lastPathComponent.dropLast(ext.count + 1))
        for i in 2..<100_000 {
            let name = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }

    /// "photos.tar.gz" -> "photos", "a.part1.rar" -> "a", "x.7z.001" -> "x", "y.vol1.egg" -> "y".
    public static func archiveBaseName(_ url: URL) -> String {
        var name = url.lastPathComponent
        let patterns = [#"\.part\d+\.rar$"#, #"\.vol\d+\.egg$"#, #"\.(zip|7z|rar|tar|alz|egg)\.\d{3,}$"#, #"\.\d{3,}$"#,
                        #"\.tar\.(gz|bz2|xz|zst|lz4|lzma|z)$"#]
        for p in patterns {
            if let r = name.range(of: p, options: [.regularExpression, .caseInsensitive]), r.lowerBound > name.startIndex {
                return String(name[..<r.lowerBound])
            }
        }
        if let dot = name.lastIndex(of: "."), dot > name.startIndex { name = String(name[..<dot]) }
        return name
    }

    /// Bandizip-style smart destination: extract into `base` when the archive has a single
    /// top-level item, otherwise into a new folder named after the archive.
    public static func smartDestination(archive: URL, entries: [ArchiveEntry], base: URL) -> URL {
        var tops = Set<String>()
        for e in entries {
            // Finder leftovers (__MACOSX, "._a.txt") next to the real item do not need a folder.
            guard let top = e.path.split(separator: "/").first.map(String.init), !SystemFiles.isSystemName(top) else { continue }
            tops.insert(top)
            if tops.count > 1 { break }
        }
        if tops.count == 1 { return base }
        return folderNamedAfter(archive: archive, base: base)
    }

    public static func folderNamedAfter(archive: URL, base: URL) -> URL {
        let name = sanitize(segment: archiveBaseName(archive))
        return base.appendingPathComponent(name.isEmpty ? "extracted" : name)
    }
}
