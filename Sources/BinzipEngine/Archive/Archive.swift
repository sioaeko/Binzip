// SPDX-License-Identifier: MIT
// BinzipEngine - format detection, volume discovery and the opened-archive facade.

import Foundation

/// Single compressed stream (.gz / .bz2 / .xz / .lzma) exposed as an archive with one entry.
final class SingleStreamReader: ArchiveFormatReader {
    let formatName: String
    private(set) var entries: [ArchiveEntry]
    private let opener: () throws -> ReadStream

    init(formatName: String, name: String, modified: Date?, size: Int64, opener: @escaping () throws -> ReadStream) {
        self.formatName = formatName
        self.opener = opener
        var e = ArchiveEntry(index: 0, path: normalizeArchivePath(name), isDirectory: false, size: size, compressedSize: -1)
        e.modified = modified
        e.method = formatName
        entries = [e]
    }

    func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream { try opener() }
    var isSolid: Bool { true }
}

public final class Archive {
    public let url: URL
    public let reader: ArchiveFormatReader
    public let volumes: [URL]
    /// Last password that worked (reused for further entries and operations).
    public var password: String?

    public var entries: [ArchiveEntry] { reader.entries }
    public var formatName: String { reader.formatName }
    public var isEncrypted: Bool { reader.isEncrypted }
    public var isSolid: Bool { reader.isSolid }
    public var comment: String? { reader.comment }
    public var codePage: Int { reader.codePage }

    /// Formats Binzip can rewrite (add / delete / rename).
    public var canModify: Bool {
        guard volumes.count == 1 else { return false }
        let f = reader.formatName
        return f == "ZIP" || f == "TAR" || f == "TAR.gz"
    }

    public var totalSize: Int64 { entries.reduce(0) { $0 + max(0, $1.size) } }
    public var archiveFileSize: Int64 {
        volumes.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? NSNumber)?.int64Value ?? 0) }
    }

    init(url: URL, reader: ArchiveFormatReader, volumes: [URL], password: String?) {
        self.url = url
        self.reader = reader
        self.volumes = volumes
        self.password = password
    }

    public func setCodePage(_ cp: Int) throws { try reader.setCodePage(cp) }

    // MARK: opening

    /// Opens an archive. When headers are encrypted (7z, RAR) the `savedPasswords` are tried
    /// first, then `passwordProvider` is consulted.
    public static func open(_ url: URL, codePage: Int = 0, password: String? = nil, savedPasswords: [String] = [],
                            passwordProvider: PasswordProvider? = nil) throws -> Archive {
        var pw = password
        var attempt = 0
        var saved = savedPasswords.makeIterator()
        while true {
            do {
                return try openOnce(url, codePage: codePage, password: pw)
            } catch let e as ArchiveError where e.code == .passwordRequired || e.code == .wrongPassword {
                if let s = saved.next() { pw = s; continue }
                guard let provider = passwordProvider, let next = provider(nil, attempt) else { throw e }
                pw = next
                attempt += 1
            }
        }
    }

    private static func openOnce(_ inputURL: URL, codePage: Int, password: String?) throws -> Archive {
        let url = Volumes.primaryVolume(for: inputURL)
        let name = url.lastPathComponent.lowercased()
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { throw ArchiveError(.io, "file not found: \(url.path)") }

        // ALZ / EGG volumes have their own layout.
        if name.hasSuffix(".alz") || (try? FileSource(url: url).bytes(at: 0, count: 4)).map(ALZReader.probe) == true {
            let src = try ALZReader.volumeSource(for: url)
            return Archive(url: url, reader: try ALZReader(source: src, codePage: codePage), volumes: Volumes.alz(url), password: password)
        }
        if name.hasSuffix(".egg") {
            let src = try EGGReader.volumeSource(for: url)
            return Archive(url: url, reader: try EGGReader(source: src, codePage: codePage), volumes: Volumes.egg(url), password: password)
        }

        // RAR volumes (.part1.rar ... / .rar .r00 ...) are separate archives, not a byte split.
        if let head = try? FileSource(url: url).bytesUpTo(at: 0, count: 8), RARReader.probe(head) {
            let parts = Volumes.rar(url)
            let reader = try RARReader(sources: parts.map { try FileSource(url: $0) }, password: password, codePage: codePage)
            return Archive(url: url, reader: reader, volumes: parts, password: password)
        }

        // Split zip (.z01 ... .zip)
        let zipParts = Volumes.zipSpanned(url)
        if zipParts.count > 1 {
            let files = try zipParts.map { try FileSource(url: $0) }
            let src = MultiFileSource(parts: files)
            let reader = try ZipReader(source: src, volumeSizes: files.map { $0.size }, codePage: codePage)
            return Archive(url: url, reader: reader, volumes: zipParts, password: password)
        }

        // Numbered split (.001 ...) -> one continuous source
        let numbered = Volumes.numbered(url)
        let source: RandomAccessSource
        if numbered.count > 1 {
            source = MultiFileSource(parts: try numbered.map { try FileSource(url: $0) })
        } else {
            source = try FileSource(url: url)
        }
        let volumes = numbered.count > 1 ? numbered : [url]
        let head = try source.bytesUpTo(at: 0, count: 1024)

        if SevenZipReader.probe(head) {
            return Archive(url: url, reader: try SevenZipReader(source: source, password: password), volumes: volumes, password: password)
        }
        if ZipReader.probe(head) {
            return Archive(url: url, reader: try ZipReader(source: source, codePage: codePage), volumes: volumes, password: password)
        }
        if ALZReader.probe(head) {
            return Archive(url: url, reader: try ALZReader(source: source, codePage: codePage), volumes: volumes, password: password)
        }
        if EGGReader.probe(head) {
            return Archive(url: url, reader: try EGGReader(source: source, codePage: codePage), volumes: volumes, password: password)
        }
        if let reader = try compressedStream(head: head, source: source, url: url, codePage: codePage) {
            return Archive(url: url, reader: reader, volumes: volumes, password: password)
        }
        if TarReader.probe(Array(head.prefix(512))) {
            let reader = try TarReader(source: source, compression: nil, opener: { source.stream(from: 0) }, codePage: codePage)
            return Archive(url: url, reader: reader, volumes: volumes, password: password)
        }
        // Self-extracting executables: look for an embedded ZIP or 7z.
        if head.count >= 2 && head[0] == 0x4D && head[1] == 0x5A {
            if let r = try? ZipReader(source: source, codePage: codePage) {
                return Archive(url: url, reader: r, volumes: volumes, password: password)
            }
            if let off = try findSignature(in: source, signature: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) {
                let r = try SevenZipReader(source: SubSource(source, start: off), password: password)
                return Archive(url: url, reader: r, volumes: volumes, password: password)
            }
            if let off = try findSignature(in: source, signature: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) {
                let r = try RARReader(sources: [SubSource(source, start: off)], password: password, codePage: codePage)
                return Archive(url: url, reader: r, volumes: volumes, password: password)
            }
        }
        throw ArchiveError(.notArchive)
    }

    private static func findSignature(in src: RandomAccessSource, signature: [UInt8]) throws -> Int64? {
        let limit = min(src.size, 8 << 20)
        let data = try src.bytes(at: 0, count: Int(limit))
        guard data.count >= signature.count else { return nil }
        var i = 0
        while i <= data.count - signature.count {
            if data[i] == signature[0] && Array(data[i..<i + signature.count]) == signature { return Int64(i) }
            i += 1
        }
        return nil
    }

    private static func compressedStream(head: [UInt8], source: RandomAccessSource, url: URL, codePage: Int) throws -> ArchiveFormatReader? {
        let make: ((ReadStream) throws -> ReadStream)?
        let kind: String
        if GzipDecodeStream.probe(head) {
            make = { try GzipDecodeStream($0) }; kind = "gz"
        } else if head.count >= 4 && head[0] == 0x42 && head[1] == 0x5A && head[2] == 0x68 && (0x31...0x39).contains(head[3]) {
            make = { BZip2DecodeStream($0) }; kind = "bz2"
        } else if XZDecodeStream.probe(head) {
            make = { try XZDecodeStream($0) }; kind = "xz"
        } else if url.pathExtension.lowercased() == "lzma" && head.count >= 13 && head[0] < 225 {
            make = { try LZMAAlone.open($0) }; kind = "lzma"
        } else {
            make = nil; kind = ""
        }
        guard let make else { return nil }
        let opener: () throws -> ReadStream = { try make(source.stream(from: 0)) }
        // tar inside?
        let first = try opener().readUpTo(512)
        if TarReader.probe(first) {
            return try TarReader(source: source, compression: kind, opener: opener, codePage: codePage)
        }
        var name = PathSafety.archiveBaseName(url)
        var modified: Date?
        if kind == "gz", let g = try? GzipDecodeStream(source.stream(from: 0)) {
            if let n = g.originalName, !n.isEmpty { name = n }
            modified = g.modified
        }
        let ext = url.pathExtension.lowercased()
        if ["tgz", "tbz", "tbz2", "txz"].contains(ext) { name += ".tar" }
        var size: Int64 = -1
        if kind == "gz", source.size >= 18 {
            // ISIZE (mod 2^32) is a good hint for single member files below 4 GB
            let t = try source.bytes(at: source.size - 4, count: 4)
            size = Int64(le32(t, 0))
        }
        return SingleStreamReader(formatName: kind.uppercased(), name: name, modified: modified ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil, size: size, opener: opener)
    }
}

/// Multi-volume naming conventions.
public enum Volumes {
    static func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

    /// For a later volume (.002, .z01, .part2.rar, .vol2.egg, .a00) returns the volume to open.
    public static func primaryVolume(for url: URL) -> URL {
        let name = url.lastPathComponent
        let dir = url.deletingLastPathComponent()
        if let r = name.range(of: #"\.(\d{3,})$"#, options: .regularExpression), name[r].dropFirst() != "001" {
            let digits = name[r].dropFirst().count
            let first = dir.appendingPathComponent(String(name[..<r.lowerBound]) + "." + String(repeating: "0", count: digits - 1) + "1")
            if exists(first) { return first }
        }
        if let r = name.range(of: #"\.z\d\d$"#, options: [.regularExpression, .caseInsensitive]) {
            let zip = dir.appendingPathComponent(String(name[..<r.lowerBound]) + ".zip")
            if exists(zip) { return zip }
        }
        if let r = name.range(of: #"\.a\d\d$"#, options: [.regularExpression, .caseInsensitive]) {
            let alz = dir.appendingPathComponent(String(name[..<r.lowerBound]) + ".alz")
            if exists(alz) { return alz }
        }
        if let r = name.range(of: #"\.vol\d+\.egg$"#, options: [.regularExpression, .caseInsensitive]) {
            let first = dir.appendingPathComponent(String(name[..<r.lowerBound]) + ".vol1.egg")
            if exists(first) { return first }
        }
        if let r = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) {
            let digits = name[r].filter(\.isNumber).count
            let ext = String(name[r].suffix(4))
            let first = dir.appendingPathComponent(String(name[..<r.lowerBound]) + ".part" + String(repeating: "0", count: digits - 1) + "1" + ext)
            if exists(first) { return first }
        }
        if let r = name.range(of: #"\.[r-z]\d\d$"#, options: [.regularExpression, .caseInsensitive]) {
            let upper = name[r].dropFirst().first?.isUppercase == true
            let first = dir.appendingPathComponent(String(name[..<r.lowerBound]) + (upper ? ".RAR" : ".rar"))
            if exists(first) { return first }
        }
        return url
    }

    /// RAR volumes: name.part1.rar, name.part2.rar, ... or name.rar, name.r00, ..., name.r99, name.s00, ...
    public static func rar(_ url: URL) -> [URL] {
        let name = url.lastPathComponent
        let dir = url.deletingLastPathComponent()
        if let r = name.range(of: #"\.part(\d+)\.rar$"#, options: [.regularExpression, .caseInsensitive]) {
            let digits = name[r].filter(\.isNumber).count
            let base = String(name[..<r.lowerBound])
            let ext = String(name[r].suffix(4))
            var out: [URL] = []
            var n = Int(name[r].filter(\.isNumber)) ?? 1
            while true {
                let u = dir.appendingPathComponent(base + ".part" + String(format: "%0\(digits)d", n) + ext)
                if !exists(u) { break }
                out.append(u)
                n += 1
            }
            return out.isEmpty ? [url] : out
        }
        guard url.pathExtension.lowercased() == "rar" else { return [url] }
        let upper = url.pathExtension == "RAR"
        let base = url.deletingPathExtension()
        var out = [url]
        for i in 0..<900 {
            let letter = Character(UnicodeScalar(UInt8(ascii: upper ? "R" : "r") + UInt8(i / 100)))
            let u = base.appendingPathExtension(String(letter) + String(format: "%02d", i % 100))
            if !exists(u) { break }
            out.append(u)
        }
        return out
    }

    /// name.001, name.002, ...
    public static func numbered(_ url: URL) -> [URL] {
        let name = url.lastPathComponent
        guard let r = name.range(of: #"\.(\d{3,})$"#, options: .regularExpression) else { return [url] }
        let base = String(name[..<r.lowerBound])
        let width = name[r].count - 1
        let dir = url.deletingLastPathComponent()
        var out: [URL] = []
        var i = 1
        while true {
            let u = dir.appendingPathComponent(base + "." + String(format: "%0\(width)d", i))
            if !exists(u) { break }
            out.append(u)
            i += 1
        }
        return out.isEmpty ? [url] : out
    }

    /// name.z01, name.z02, ..., name.zip
    public static func zipSpanned(_ url: URL) -> [URL] {
        guard url.pathExtension.lowercased() == "zip" else { return [url] }
        let base = url.deletingPathExtension()
        var parts: [URL] = []
        var i = 1
        while true {
            let u = base.appendingPathExtension(String(format: "z%02d", i))
            if !exists(u) { break }
            parts.append(u)
            i += 1
        }
        return parts.isEmpty ? [url] : parts + [url]
    }

    static func alz(_ url: URL) -> [URL] {
        let base = url.deletingPathExtension()
        var out = [url]
        var i = 0
        while exists(base.appendingPathExtension(String(format: "a%02d", i))) {
            out.append(base.appendingPathExtension(String(format: "a%02d", i)))
            i += 1
        }
        return out
    }

    static func egg(_ url: URL) -> [URL] {
        let name = url.lastPathComponent
        guard let r = name.range(of: #"\.vol\d+\.egg$"#, options: [.regularExpression, .caseInsensitive]) else { return [url] }
        let base = String(name[..<r.lowerBound])
        let dir = url.deletingLastPathComponent()
        var out: [URL] = []
        var n = 1
        while exists(dir.appendingPathComponent("\(base).vol\(n).egg")) {
            out.append(dir.appendingPathComponent("\(base).vol\(n).egg"))
            n += 1
        }
        return out.isEmpty ? [url] : out
    }

    /// True for volumes that should not be shown/opened on their own.
    public static func isSecondaryVolume(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        if let r = n.range(of: #"\.(\d{3,})$"#, options: .regularExpression) { return Int(n[r].dropFirst()) ?? 1 > 1 }
        if n.range(of: #"\.(z\d\d|a\d\d|r\d\d)$"#, options: .regularExpression) != nil { return true }
        if let r = n.range(of: #"\.vol(\d+)\.egg$"#, options: .regularExpression) {
            return !n[r].hasPrefix(".vol1.")
        }
        if let r = n.range(of: #"\.part(\d+)\.rar$"#, options: .regularExpression) {
            let digits = n[r].filter(\.isNumber)
            return (Int(digits) ?? 1) > 1
        }
        return false
    }
}

/// File extensions Binzip opens (for file associations and open panels).
public enum SupportedFormats {
    public static let readable = ["zip", "zipx", "jar", "apk", "ipa", "epub", "7z", "alz", "egg", "tar", "tgz", "tbz", "tbz2",
                                  "txz", "gz", "bz2", "xz", "lzma", "rar", "001"]
    public static let writable = ["zip", "tar", "tgz", "gz"]
}
