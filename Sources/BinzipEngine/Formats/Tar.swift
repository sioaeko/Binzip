// SPDX-License-Identifier: MIT
// BinzipEngine - tar reader (v7, ustar, GNU long names, pax extended headers) and a pax writer.
// Compressed tars (.tar.gz/.bz2/.xz) are read through the corresponding decoder stream.

import Foundation

public final class TarReader: ArchiveFormatReader {
    public let formatName: String
    public private(set) var entries: [ArchiveEntry] = []
    public private(set) var codePage: Int = 0

    /// Re-opens the (possibly compressed) tar from the start.
    private let openStream: () throws -> ReadStream
    private let seekable: RandomAccessSource?
    private var dataOffsets: [Int64] = []
    private var rawNames: [[UInt8]] = []
    private var hasUTF8: [Bool] = []
    private let compressed: Bool

    // sequential cache for compressed tars
    private var seqStream: ReadStream?
    private var seqPos: Int64 = 0

    public init(source: RandomAccessSource, compression: String?, opener: @escaping () throws -> ReadStream, codePage: Int = 0) throws {
        compressed = compression != nil
        formatName = compression.map { "TAR.\($0)" } ?? "TAR"
        openStream = opener
        seekable = compression == nil ? source : nil
        try scan(codePage: codePage)
    }

    public var isSolid: Bool { compressed }

    public static func probe(_ head: [UInt8]) -> Bool {
        guard head.count >= 512 else { return false }
        if head[257..<262].elementsEqual(Array("ustar".utf8)) { return true }
        return checksumOK(head)
    }

    static func checksumOK(_ h: [UInt8]) -> Bool {
        guard h.count >= 512, let stored = octal(Array(h[148..<156])) else { return false }
        var sum = 0
        for i in 0..<512 { sum += (i >= 148 && i < 156) ? 32 : Int(h[i]) }
        return Int64(sum) == stored && h[0] != 0
    }

    static func octal(_ field: [UInt8]) -> Int64? {
        // base-256 (GNU) for big values
        if let f = field.first, f & 0x80 != 0 {
            var v: Int64 = Int64(f & 0x7F)
            for b in field.dropFirst() { v = (v << 8) | Int64(b) }
            return v
        }
        var v: Int64 = 0
        var seen = false
        for b in field {
            if b == 0 || b == 32 { if seen { break } else { continue } }
            guard b >= 0x30 && b <= 0x37 else { return nil }
            v = v * 8 + Int64(b - 0x30)
            seen = true
        }
        return v
    }

    private static func cString(_ b: ArraySlice<UInt8>) -> [UInt8] {
        Array(b.prefix { $0 != 0 })
    }

    private func scan(codePage requested: Int) throws {
        // Uncompressed TAR needs only headers to build its index. Keep read-ahead
        // small and seek over payloads instead of reading every archived byte.
        let indexedStream = seekable.map { SourceStream($0, offset: 0, length: $0.size, bufferSize: 4096) }
        let s: ReadStream = try indexedStream ?? openStream()
        var pos: Int64 = 0
        func skipBody(_ count: Int64) throws -> Int64 {
            if let indexedStream {
                let skipped = min(count, max(0, indexedStream.remaining))
                indexedStream.seek(to: indexedStream.position + skipped)
                return skipped
            }
            return try s.skip(count)
        }
        func paddedSize(_ size: Int64) throws -> Int64 {
            guard size >= 0, size <= Int64.max - 511 else { throw ArchiveError.corrupt("invalid tar size") }
            return (size + 511) / 512 * 512
        }
        var longName: [UInt8]?
        var longLink: [UInt8]?
        var pax: [String: String] = [:]
        var globalPax: [String: String] = [:]
        var entries: [ArchiveEntry] = []
        var offsets: [Int64] = []
        var names: [[UInt8]] = []
        var utf8: [Bool] = []
        var zeroBlocks = 0

        while true {
            let header = try s.readUpTo(512)
            if header.count < 512 { break }
            pos += 512
            if header.allSatisfy({ $0 == 0 }) {
                zeroBlocks += 1
                if zeroBlocks >= 2 { break }
                continue
            }
            zeroBlocks = 0
            guard TarReader.checksumOK(header) else {
                if entries.isEmpty { throw ArchiveError(.notArchive, "bad tar header") }
                throw ArchiveError.corrupt("bad tar header checksum at \(pos - 512)")
            }
            let type = header[156]
            let size = TarReader.octal(Array(header[124..<136])) ?? 0
            let padded = try paddedSize(size)

            func readBody() throws -> [UInt8] {
                guard size < 64 << 20 else { throw ArchiveError.corrupt("tar metadata too large") }
                let body = try s.readExactly(Int(padded))
                pos += padded
                return Array(body[0..<Int(size)])
            }

            switch type {
            case UInt8(ascii: "L"): longName = TarReader.cString(try readBody()[...]); continue
            case UInt8(ascii: "K"): longLink = TarReader.cString(try readBody()[...]); continue
            case UInt8(ascii: "x"): pax.merge(TarReader.parsePax(try readBody())) { $1 }; continue
            case UInt8(ascii: "g"): globalPax.merge(TarReader.parsePax(try readBody())) { $1 }; continue
            default: break
            }

            var nameBytes = TarReader.cString(header[0..<100])
            let isUstar = header[257..<262].elementsEqual(Array("ustar".utf8))
            if isUstar {
                let prefix = TarReader.cString(header[345..<500])
                if !prefix.isEmpty { nameBytes = prefix + [0x2F] + nameBytes }
            }
            if let ln = longName { nameBytes = ln }
            var nameIsUTF8 = false
            if let p = pax["path"] ?? globalPax["path"] { nameBytes = Array(p.utf8); nameIsUTF8 = true }

            var linkBytes = TarReader.cString(header[157..<257])
            if let ll = longLink { linkBytes = ll }
            if let p = pax["linkpath"] { linkBytes = Array(p.utf8) }

            var realSize = size
            if let ps = pax["size"], let v = Int64(ps) { realSize = v }
            let dataPadded = try paddedSize(realSize)

            var e = ArchiveEntry(index: entries.count, path: "", isDirectory: type == UInt8(ascii: "5") || nameBytes.last == 0x2F,
                                 size: realSize, compressedSize: realSize)
            e.rawName = nameBytes
            if let m = pax["mtime"], let t = Double(m) { e.modified = Date(timeIntervalSince1970: t) }
            else if let t = TarReader.octal(Array(header[136..<148])) { e.modified = Date(timeIntervalSince1970: TimeInterval(t)) }
            if let mode = TarReader.octal(Array(header[100..<108])) { e.posixPermissions = UInt16(truncatingIfNeeded: mode & 0o7777) }
            e.method = isUstar ? "ustar" : "tar"
            if type == UInt8(ascii: "2") {
                e.isSymlink = true
                e.linkTarget = String(decoding: linkBytes, as: UTF8.self)
                e.size = 0
            } else if type == UInt8(ascii: "1") {
                // hard link: expose as a link to the target (extractor copies it)
                e.linkTarget = String(decoding: linkBytes, as: UTF8.self)
                e.method = "hardlink"
                e.size = 0
            } else if type != 0 && type != UInt8(ascii: "0") && type != UInt8(ascii: "7") && !e.isDirectory {
                // devices, fifos and unknown types are skipped
                if dataPadded > 0 {
                    let skipped = try skipBody(dataPadded)
                    pos += skipped
                    if skipped < dataPadded { break }
                }
                longName = nil; longLink = nil; pax = [:]
                continue
            }
            if e.isDirectory { e.size = 0 }

            offsets.append(pos)
            names.append(nameBytes)
            utf8.append(nameIsUTF8)
            entries.append(e)
            if dataPadded > 0 {
                let skipped = try skipBody(dataPadded)
                pos += skipped
                if skipped < dataPadded { break } // truncated tar: keep what we have
            }
            longName = nil; longLink = nil; pax = [:]
        }
        self.entries = entries
        self.dataOffsets = offsets
        self.rawNames = names
        self.hasUTF8 = utf8
        try decodeNames(codePage: requested)
    }

    static func parsePax(_ body: [UInt8]) -> [String: String] {
        var out: [String: String] = [:]
        var i = 0
        while i < body.count {
            guard let sp = body[i...].firstIndex(of: 0x20) else { break }
            guard let len = Int(String(decoding: body[i..<sp], as: UTF8.self)), len > 0, i + len <= body.count else { break }
            let rec = body[(sp + 1)..<(i + len - 1)]
            if let eq = rec.firstIndex(of: 0x3D) {
                out[String(decoding: rec[rec.startIndex..<eq], as: UTF8.self)] = String(decoding: rec[(eq + 1)...], as: UTF8.self)
            }
            i += len
        }
        return out
    }

    private func decodeNames(codePage requested: Int) throws {
        var cp = requested
        if cp == 0 {
            cp = TextDecoding.detectCodePage(zip(rawNames, hasUTF8).filter { !$0.1 }.map { $0.0 })
        }
        codePage = cp
        for i in 0..<entries.count {
            let name = hasUTF8[i] ? String(decoding: rawNames[i], as: UTF8.self) : TextDecoding.decode(rawNames[i], codePage: cp)
            entries[i].path = normalizeArchivePath(name)
        }
    }

    public func setCodePage(_ codePage: Int) throws { try decodeNames(codePage: codePage) }

    public func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream {
        if entry.isDirectory || entry.isSymlink || entry.size == 0 { return MemoryReadStream([]) }
        let offset = dataOffsets[entry.index]
        if let src = seekable {
            return src.stream(from: offset, length: entry.size)
        }
        // compressed: reuse the sequential stream when moving forward
        if seqStream == nil || seqPos > offset {
            seqStream = try openStream()
            seqPos = 0
        }
        let s = seqStream!
        let skipped = try s.skip(offset - seqPos)
        seqPos += skipped
        if seqPos < offset { throw ArchiveError(.truncated) }
        let padded = (entry.size + 511) / 512 * 512
        let limited = LimitedReadStream(s, count: entry.size)
        return TrailingSkipStream(limited, after: { [weak self] in
            guard let self else { return }
            _ = try s.skip(padded - entry.size)
            self.seqPos = offset + padded
        }, onPartial: { [weak self] consumed in self?.seqPos = offset + consumed })
    }
}

/// Runs `after` once the wrapped stream is exhausted.
final class TrailingSkipStream: ReadStream {
    private let base: LimitedReadStream
    private var after: (() throws -> Void)?
    private let onPartial: (Int64) -> Void
    private var consumed: Int64 = 0

    init(_ base: LimitedReadStream, after: @escaping () throws -> Void, onPartial: @escaping (Int64) -> Void) {
        self.base = base
        self.after = after
        self.onPartial = onPartial
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = try base.read(into: buffer)
        consumed += Int64(n)
        onPartial(consumed)
        if n == 0, let a = after {
            after = nil
            try a()
        }
        return n
    }
}

/// Writes pax-restricted ustar archives (long and Unicode names via pax headers).
public final class TarWriter {
    private let output: WriteStream
    private var written: Int64 = 0

    public init(output: WriteStream) { self.output = output }

    private func octal(_ v: Int64, _ width: Int) -> [UInt8] {
        var s = String(v, radix: 8)
        if s.count > width - 1 { s = String(repeating: "7", count: width - 1) }
        let padded = String(repeating: "0", count: width - 1 - s.count) + s
        return Array(padded.utf8) + [0]
    }

    private func header(name: [UInt8], prefix: [UInt8] = [], size: Int64, mode: UInt16, mtime: Date, type: UInt8, link: [UInt8] = []) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 512)
        func put(_ bytes: [UInt8], _ at: Int, _ max: Int) { for (i, b) in bytes.prefix(max).enumerated() { h[at + i] = b } }
        put(name, 0, 100)
        put(octal(Int64(mode), 8), 100, 8)
        put(octal(0, 8), 108, 8)
        put(octal(0, 8), 116, 8)
        put(octal(size, 12), 124, 12)
        put(octal(max(0, Int64(mtime.timeIntervalSince1970)), 12), 136, 12)
        put([UInt8](repeating: 32, count: 8), 148, 8)
        h[156] = type
        put(link, 157, 100)
        put(Array("ustar".utf8) + [0], 257, 6)
        put([0x30, 0x30], 263, 2)
        put(prefix, 345, 155)
        let sum = h.reduce(0) { $0 + Int($1) }
        put(Array(String(format: "%06o", sum).utf8) + [0, 32], 148, 8)
        return h
    }

    private func writePadded(_ bytes: [UInt8]) throws {
        try output.write(bytes)
        written += Int64(bytes.count)
        let pad = (512 - bytes.count % 512) % 512
        if pad > 0 { try output.write([UInt8](repeating: 0, count: pad)); written += Int64(pad) }
    }

    private func paxRecord(_ key: String, _ value: String) -> [UInt8] {
        let body = " \(key)=\(value)\n"
        var len = body.utf8.count + 1
        while String(len).utf8.count + body.utf8.count != len { len = String(len).utf8.count + body.utf8.count }
        return Array("\(len)\(body)".utf8)
    }

    public func add(path: String, size: Int64, mode: UInt16, mtime: Date, isDirectory: Bool = false,
                    symlinkTarget: String? = nil, content: ReadStream? = nil, progress: ((Int) throws -> Void)? = nil) throws {
        var name = Array(path.utf8)
        if isDirectory && name.last != 0x2F { name.append(0x2F) }
        let link = Array((symlinkTarget ?? "").utf8)
        let needsPax = name.count > 100 || link.count > 100 || !name.allSatisfy { $0 < 0x80 } || size >= 0o77777777777
        if needsPax {
            var pax: [UInt8] = []
            pax += paxRecord("path", String(decoding: name, as: UTF8.self))
            if !link.isEmpty { pax += paxRecord("linkpath", symlinkTarget!) }
            if size >= 0o77777777777 { pax += paxRecord("size", String(size)) }
            pax += paxRecord("mtime", String(Int64(mtime.timeIntervalSince1970)))
            let paxName = Array("PaxHeaders/\(String(decoding: name.suffix(80), as: UTF8.self))".utf8.prefix(99))
            try output.write(header(name: paxName, size: Int64(pax.count), mode: 0o644, mtime: mtime, type: UInt8(ascii: "x")))
            written += 512
            try writePadded(pax)
        }
        let shortName = Array(name.suffix(min(name.count, 99)))
        let type: UInt8 = isDirectory ? UInt8(ascii: "5") : (symlinkTarget != nil ? UInt8(ascii: "2") : UInt8(ascii: "0"))
        let dataSize = (isDirectory || symlinkTarget != nil) ? 0 : size
        try output.write(header(name: shortName, size: dataSize, mode: mode, mtime: mtime, type: type, link: Array(link.prefix(100))))
        written += 512
        if dataSize > 0, let c = content {
            var copied: Int64 = 0
            try c.copy(to: ClosureWriteStream { buf in
                let n = min(Int64(buf.count), dataSize - copied)
                if n > 0 { try self.output.write(UnsafeRawBufferPointer(rebasing: buf[0..<Int(n)])) }
                copied += Int64(buf.count)
            }, progress: progress)
            if copied < dataSize { // file shrank while reading: pad with zeros to keep the archive valid
                try output.write([UInt8](repeating: 0, count: Int(dataSize - copied)))
            }
            let pad = (512 - dataSize % 512) % 512
            if pad > 0 { try output.write([UInt8](repeating: 0, count: Int(pad))) }
            written += dataSize + pad
        }
    }

    public func finish() throws {
        try output.write([UInt8](repeating: 0, count: 1024))
        written += 1024
    }
}
