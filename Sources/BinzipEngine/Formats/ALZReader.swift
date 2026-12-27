// SPDX-License-Identifier: MIT
// BinzipEngine - ALZ (ALZip) reader. Implemented from the community format description and
// black-box analysis of sample archives: "ALZ\1" archive header, "BLZ\1" file records with
// variable width size fields, "CLZ" end markers, multi-volume (.alz/.a00/.a01...), Store /
// Deflate / ALZ-bzip2, and PKWARE traditional encryption (12 byte header outside the size).

import Foundation

public final class ALZReader: ArchiveFormatReader {
    struct Record {
        var rawName: [UInt8]
        var attributes: UInt8
        var dosTime: UInt32
        var flags: UInt8
        var method: UInt8
        var crc: UInt32
        var compressedSize: Int64
        var size: Int64
        var dataOffset: Int64     // first byte after the name (encryption header included)
    }

    public let formatName = "ALZ"
    public private(set) var entries: [ArchiveEntry] = []
    public private(set) var codePage = 0
    private var records: [Record] = []
    private let source: RandomAccessSource

    public init(source: RandomAccessSource, codePage: Int = 0) throws {
        self.source = source
        try parse()
        try decodeNames(codePage)
    }

    public static func probe(_ head: [UInt8]) -> Bool {
        head.count >= 4 && head[0] == 0x41 && head[1] == 0x4C && head[2] == 0x5A && head[3] == 0x01
    }

    /// Builds a continuous source from .alz + .a00 + .a01 ... volumes.
    public static func volumeSource(for url: URL) throws -> RandomAccessSource {
        let base = url.deletingPathExtension()
        var urls = [url]
        var i = 0
        while true {
            let next = base.appendingPathExtension(String(format: "a%02d", i))
            if !FileManager.default.fileExists(atPath: next.path) { break }
            urls.append(next)
            i += 1
        }
        if urls.count == 1 { return try FileSource(url: url) }
        var parts: [RandomAccessSource] = []
        for (k, u) in urls.enumerated() {
            let f = try FileSource(url: u)
            let isLast = k == urls.count - 1
            let start: Int64 = k == 0 ? 0 : 8
            let end = isLast ? f.size : max(start, f.size - 16)
            parts.append(SubSource(f, start: start, size: end - start))
        }
        return MultiFileSource(parts: parts)
    }

    private func parse() throws {
        let head = try source.bytes(at: 0, count: 8)
        guard ALZReader.probe(head) else { throw ArchiveError(.notArchive) }
        var pos: Int64 = 8
        while pos + 4 <= source.size {
            let sig = try source.bytes(at: pos, count: 4)
            if sig == [0x42, 0x4C, 0x5A, 0x01] {
                let h = try source.bytes(at: pos + 4, count: 9)
                let nameLen = Int(le16(h, 0))
                let attributes = h[2]
                let time = le32(h, 3)
                let flags = h[7]
                var p = pos + 13
                var method: UInt8 = 0, crc: UInt32 = 0, csize: Int64 = 0, usize: Int64 = 0
                let width = Int(flags >> 4)
                if width != 0 {
                    guard [1, 2, 4, 8].contains(width) else { throw ArchiveError.corrupt("ALZ size field width \(width)") }
                    let opt = try source.bytes(at: p, count: 6 + 2 * width)
                    method = opt[0]
                    crc = le32(opt, 2)
                    for k in 0..<width { csize |= Int64(opt[6 + k]) << (8 * Int64(k)) }
                    for k in 0..<width { usize |= Int64(opt[6 + width + k]) << (8 * Int64(k)) }
                    p += Int64(6 + 2 * width)
                }
                let name = try source.bytes(at: p, count: nameLen)
                p += Int64(nameLen)
                records.append(Record(rawName: name, attributes: attributes, dosTime: time, flags: flags, method: method,
                                      crc: crc, compressedSize: csize, size: usize, dataOffset: p))
                pos = p + csize + ((flags & 1) != 0 && width != 0 ? 12 : 0)
            } else if sig == [0x43, 0x4C, 0x5A, 0x01] || sig == [0x43, 0x4C, 0x5A, 0x02] {
                break
            } else {
                if records.isEmpty { throw ArchiveError.corrupt("ALZ record signature") }
                break // trailing data we do not understand (e.g. comments)
            }
        }
    }

    private func decodeNames(_ requested: Int) throws {
        var cp = requested
        if cp == 0 { cp = TextDecoding.detectCodePage(records.map { $0.rawName }, preferredLanguage: "ko") }
        if cp == 0 && records.contains(where: { !TextDecoding.isASCII($0.rawName) }) { cp = 65001 }
        codePage = cp
        entries = records.enumerated().map { i, r in
            let name = TextDecoding.decode(r.rawName, codePage: cp == 0 ? 949 : cp)
            let isDir = (r.attributes & 0x10) != 0 || name.hasSuffix("/") || name.hasSuffix("\\")
            var e = ArchiveEntry(index: i, path: normalizeArchivePath(name), isDirectory: isDir,
                                 size: isDir ? 0 : r.size, compressedSize: r.compressedSize)
            e.rawName = r.rawName
            e.modified = DOSDateTime.date(time: UInt16(r.dosTime & 0xFFFF), date: UInt16(r.dosTime >> 16))
            e.crc32 = (r.flags >> 4) != 0 ? r.crc : nil
            e.isEncrypted = (r.flags & 1) != 0
            e.method = ["Store", "BZip2", "Deflate", "Deflate*"][safe: Int(r.method)] ?? "Method \(r.method)"
            if e.isEncrypted { e.method += " ZipCrypto" }
            return e
        }
    }

    public func setCodePage(_ codePage: Int) throws { try decodeNames(codePage) }

    public func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream {
        let r = records[entry.index]
        if entry.isDirectory || (r.flags >> 4) == 0 { return MemoryReadStream([]) }
        let encrypted = (r.flags & 1) != 0
        var stream: ReadStream = source.stream(from: r.dataOffset, length: r.compressedSize + (encrypted ? 12 : 0))
        if encrypted {
            guard let pw = password else { throw ArchiveError(.passwordRequired) }
            stream = try ZipReader.zipCrypto(stream, password: pw,
                                             check: [UInt8((r.crc >> 16) & 0xFF), UInt8(r.crc >> 24)], codePage: 949)
        }
        let decoded: ReadStream
        switch r.method {
        case 0: decoded = stream
        case 1: decoded = BZip2DecodeStream(stream, variant: .alz)
        case 2: decoded = InflateStream(stream)
        default: throw ArchiveError(.unsupportedMethod, "ALZ method \(r.method)")
        }
        return CRCCheckingStream(LimitedOutputStream(decoded, limit: r.size), expectedCRC: r.crc, expectedSize: r.size)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { i >= 0 && i < count ? self[i] : nil }
}
