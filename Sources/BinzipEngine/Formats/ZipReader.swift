// SPDX-License-Identifier: MIT
// BinzipEngine - ZIP reader (PKWARE APPNOTE): ZIP64, split/spanned archives, UTF-8 and legacy
// code page names, Info-ZIP Unicode path, NTFS / Unix timestamps, ZipCrypto and WinZip AES.

import Foundation

public final class ZipReader: ArchiveFormatReader {
    struct Record {
        var versionMadeBy: UInt16
        var flags: UInt16
        var method: UInt16
        var dosTime: UInt16
        var dosDate: UInt16
        var crc: UInt32
        var compressedSize: Int64
        var size: Int64
        var diskStart: Int
        var externalAttributes: UInt32
        var localHeaderOffset: Int64
        var rawName: [UInt8]
        var unicodeName: String?
        var comment: [UInt8]
        var mtime: Date?
        var aesStrength: Int = 0
        var aesVersion: Int = 0
        var aesMethod: UInt16 = 0
    }

    public let formatName = "ZIP"
    public private(set) var entries: [ArchiveEntry] = []
    public private(set) var comment: String?
    public private(set) var codePage: Int = 0

    private let source: RandomAccessSource
    private let diskStarts: [Int64]   // absolute offset of each disk in `source`
    private var records: [Record] = []
    private(set) var rawComment: [UInt8] = []
    private let requestedCodePage: Int

    /// `volumeSizes` lists the size of each disk when the archive is split (.z01, .z02, ..., .zip).
    public init(source: RandomAccessSource, volumeSizes: [Int64]? = nil, codePage: Int = 0) throws {
        self.source = source
        self.requestedCodePage = codePage
        if let sizes = volumeSizes, sizes.count > 1 {
            var starts: [Int64] = []
            var acc: Int64 = 0
            for s in sizes { starts.append(acc); acc += s }
            diskStarts = starts
        } else {
            diskStarts = [0]
        }
        try parseCentralDirectory()
        try buildEntries(codePage: codePage)
    }

    public static func probe(_ head: [UInt8]) -> Bool {
        head.count >= 4 && head[0] == 0x50 && head[1] == 0x4B
            && ((head[2] == 3 && head[3] == 4) || (head[2] == 5 && head[3] == 6) || (head[2] == 7 && head[3] == 8))
    }

    private func absolute(disk: Int, offset: Int64) -> Int64 {
        if diskStarts.count <= 1 { return offset }
        return (disk < diskStarts.count ? diskStarts[disk] : diskStarts.last!) + offset
    }

    // MARK: parsing

    private func parseCentralDirectory() throws {
        let size = source.size
        let tailLen = Int(min(size, 65_557))
        let tail = try source.bytes(at: size - Int64(tailLen), count: tailLen)
        var eocd = -1
        var i = tail.count - 22
        while i >= 0 {
            if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 5 && tail[i + 3] == 6 {
                let commentLen = Int(le16(tail, i + 20))
                if i + 22 + commentLen <= tail.count { eocd = i; break }
            }
            i -= 1
        }
        guard eocd >= 0 else { throw ArchiveError(.notArchive, "ZIP end of central directory not found") }
        let eocdAbs = size - Int64(tailLen) + Int64(eocd)

        var cdDisk = Int(le16(tail, eocd + 6))
        var count = Int64(le16(tail, eocd + 10))
        var cdSize = Int64(le32(tail, eocd + 12))
        var cdOffset = Int64(le32(tail, eocd + 16))
        let commentLen = Int(le16(tail, eocd + 20))
        rawComment = Array(tail[(eocd + 22)..<min(tail.count, eocd + 22 + commentLen)])

        // ZIP64 locator right before the EOCD
        if eocdAbs >= 20 {
            let loc = try source.bytes(at: eocdAbs - 20, count: 20)
            if le32(loc, 0) == 0x0706_4B50 {
                let z64Disk = Int(le32(loc, 4))
                let z64Off = absolute(disk: z64Disk, offset: Int64(le64(loc, 8)))
                let rec = try source.bytesUpTo(at: z64Off, count: 56)
                if rec.count >= 56 && le32(rec, 0) == 0x0606_4B50 {
                    cdDisk = Int(le32(rec, 20))
                    count = Int64(le64(rec, 32))
                    cdSize = Int64(le64(rec, 40))
                    cdOffset = Int64(le64(rec, 48))
                }
            }
        }

        var cdStart = absolute(disk: cdDisk, offset: cdOffset)
        // Archives with junk prepended (self-extractors) have shifted offsets.
        var shift: Int64 = 0
        if diskStarts.count <= 1 {
            let expectedEnd = cdStart + cdSize
            let actualEnd = eocdAbs - (eocdAbs >= 20 && (try? source.bytes(at: eocdAbs - 20, count: 4)) == [0x50, 0x4B, 6, 7] ? 76 : 0)
            if expectedEnd < actualEnd && cdSize > 0 {
                shift = actualEnd - expectedEnd
                cdStart += shift
            }
        }

        guard cdSize >= 0, cdSize <= source.size else { throw ArchiveError.corrupt("central directory size") }
        let cd = try source.bytes(at: cdStart, count: Int(cdSize))
        var c = ByteCursor(cd)
        records.reserveCapacity(Int(min(count, 1_000_000)))
        while c.remaining >= 46 {
            let sig = try c.u32()
            guard sig == 0x0201_4B50 else { break }
            let madeBy = try c.u16()
            _ = try c.u16() // version needed
            let flags = try c.u16()
            let method = try c.u16()
            let time = try c.u16()
            let date = try c.u16()
            let crc = try c.u32()
            var csize = Int64(try c.u32())
            var usize = Int64(try c.u32())
            let nameLen = Int(try c.u16())
            let extraLen = Int(try c.u16())
            let commentLen = Int(try c.u16())
            var disk = Int(try c.u16())
            _ = try c.u16() // internal attributes
            let ext = try c.u32()
            var offset = Int64(try c.u32())
            let name = try c.take(nameLen)
            let extra = try c.take(extraLen)
            let comment = try c.take(commentLen)

            var rec = Record(versionMadeBy: madeBy, flags: flags, method: method, dosTime: time, dosDate: date, crc: crc,
                             compressedSize: csize, size: usize, diskStart: disk, externalAttributes: ext,
                             localHeaderOffset: offset, rawName: name, unicodeName: nil, comment: comment, mtime: nil)
            // extra fields
            var e = ByteCursor(extra)
            while e.remaining >= 4 {
                let id = try e.u16()
                let len = Int(try e.u16())
                guard e.remaining >= len else { break }
                let body = try e.take(len)
                var b = ByteCursor(body)
                switch id {
                case 0x0001: // ZIP64
                    if usize == 0xFFFF_FFFF, b.remaining >= 8 { usize = Int64(try b.u64()) }
                    if csize == 0xFFFF_FFFF, b.remaining >= 8 { csize = Int64(try b.u64()) }
                    if offset == 0xFFFF_FFFF, b.remaining >= 8 { offset = Int64(try b.u64()) }
                    if disk == 0xFFFF, b.remaining >= 4 { disk = Int(try b.u32()) }
                    rec.size = usize; rec.compressedSize = csize; rec.localHeaderOffset = offset; rec.diskStart = disk
                case 0x000A: // NTFS
                    try b.skip(4)
                    while b.remaining >= 4 {
                        let tag = try b.u16()
                        let sz = Int(try b.u16())
                        if tag == 1 && sz >= 24 && b.remaining >= 24 {
                            rec.mtime = DOSDateTime.fromFileTime(try b.u64())
                            try b.skip(sz - 8)
                        } else {
                            try b.skip(min(sz, b.remaining))
                        }
                    }
                case 0x5455: // extended timestamp
                    if b.remaining >= 5 {
                        let fl = try b.u8()
                        if (fl & 1) != 0 { rec.mtime = Date(timeIntervalSince1970: TimeInterval(Int32(bitPattern: try b.u32()))) }
                    }
                case 0x7075: // Info-ZIP Unicode path
                    if b.remaining >= 5 {
                        _ = try b.u8()
                        let nameCRC = try b.u32()
                        let utf8 = try b.take(b.remaining)
                        if nameCRC == CRC32.checksum(name) { rec.unicodeName = String(decoding: utf8, as: UTF8.self) }
                    }
                case 0x9901: // WinZip AES
                    if b.remaining >= 7 {
                        rec.aesVersion = Int(try b.u16())
                        _ = try b.u16() // vendor "AE"
                        rec.aesStrength = Int(try b.u8())
                        rec.aesMethod = try b.u16()
                    }
                default:
                    break
                }
            }
            if shift != 0 { rec.localHeaderOffset += shift }
            records.append(rec)
        }
        if records.isEmpty && count > 0 { throw ArchiveError.corrupt("central directory is empty") }
    }

    private func buildEntries(codePage requested: Int) throws {
        var cp = requested
        if cp == 0 {
            let legacy = records.filter { ($0.flags & 0x0800) == 0 && $0.unicodeName == nil }.map { $0.rawName }
            cp = TextDecoding.detectCodePage(legacy)
        }
        codePage = cp
        // Tools often assign one timestamp to thousands of members.
        var previousTimestamp: (time: UInt16, date: UInt16, value: Date?)?
        entries = records.enumerated().map { idx, r in
            let name: String
            if (r.flags & 0x0800) != 0 {
                name = String(decoding: r.rawName, as: UTF8.self)
            } else if let u = r.unicodeName {
                name = u
            } else {
                // ditto writes UTF-8 without bit 11. Auto detection returns zero
                // when all unflagged names are ASCII or valid UTF-8.
                name = TextDecoding.decode(r.rawName, codePage: cp)
            }
            let host = r.versionMadeBy >> 8
            let unixMode = UInt16(truncatingIfNeeded: r.externalAttributes >> 16)
            let isUnix = host == 3 || host == 19
            var isDir = name.hasSuffix("/") || name.hasSuffix("\\") || (r.externalAttributes & 0x10) != 0
            if isUnix && (unixMode & 0xF000) == 0x4000 { isDir = true }
            var e = ArchiveEntry(index: idx, path: normalizeArchivePath(name), isDirectory: isDir,
                                 size: isDir ? 0 : r.size, compressedSize: r.compressedSize)
            e.rawName = r.rawName
            if let utc = r.mtime {
                e.modified = utc
            } else if let last = previousTimestamp, last.time == r.dosTime, last.date == r.dosDate {
                e.modified = last.value
            } else {
                e.modified = DOSDateTime.date(time: r.dosTime, date: r.dosDate)
                previousTimestamp = (r.dosTime, r.dosDate, e.modified)
            }
            e.crc32 = (r.aesVersion == 2) ? nil : r.crc
            e.isEncrypted = (r.flags & 1) != 0
            e.method = ZipReader.methodName(r.method == 99 ? r.aesMethod : r.method)
                + (r.aesStrength > 0 ? " AES-\(WinZipAES.keyLength(strength: r.aesStrength) * 8)" : (e.isEncrypted ? " ZipCrypto" : ""))
            if isUnix {
                e.posixPermissions = unixMode & 0o7777
                if (unixMode & 0xF000) == 0xA000 { e.isSymlink = true }
            }
            if !r.comment.isEmpty { e.comment = TextDecoding.decode(r.comment, codePage: (r.flags & 0x0800) != 0 ? 65001 : cp) }
            return e
        }
        comment = rawComment.isEmpty ? nil : TextDecoding.decode(rawComment, codePage: cp)
    }

    public func setCodePage(_ codePage: Int) throws {
        try buildEntries(codePage: codePage)
    }

    static func methodName(_ m: UInt16) -> String {
        switch m {
        case 0: return "Store"
        case 1: return "Shrink"
        case 6: return "Implode"
        case 8: return "Deflate"
        case 9: return "Deflate64"
        case 12: return "BZip2"
        case 14: return "LZMA"
        case 93: return "Zstandard"
        case 95: return "XZ"
        case 96: return "JPEG"
        case 97: return "WavPack"
        case 98: return "PPMd"
        default: return "Method \(m)"
        }
    }

    // MARK: content

    private func packedStream(_ r: Record, path: String) throws -> SourceStream {
        let headerPos = absolute(disk: r.diskStart, offset: r.localHeaderOffset)
        let lh = try source.bytes(at: headerPos, count: 30)
        guard le32(lh, 0) == 0x0403_4B50 else { throw ArchiveError.corrupt("bad local header for \(path)") }
        let dataPos = headerPos + 30 + Int64(le16(lh, 26)) + Int64(le16(lh, 28))
        guard dataPos >= 0, dataPos <= source.size, r.compressedSize >= 0,
              r.compressedSize <= source.size - dataPos else { throw ArchiveError(.truncated, path) }
        // Inflate already reads 64 KiB at a time into its own input buffer.
        if (r.flags & 1) == 0 && (r.method == 8 || r.method == 9) {
            return SourceStream(source, offset: dataPos, length: r.compressedSize, bufferSize: 1)
        }
        return source.stream(from: dataPos, length: r.compressedSize)
    }

    // Retain an ordinary Deflate payload during edits. Decode as it is copied to
    // verify the compressed stream, original size and CRC before replacing the ZIP.
    func canCopyDeflate(_ entry: ArchiveEntry) -> Bool {
        let r = records[entry.index]
        return r.method == 8 && (r.flags & ~0x080E) == 0 && r.size == entry.size && r.size > 0
            && r.compressedSize > 0 && r.compressedSize < r.size && !entry.isDirectory && !entry.isSymlink
    }

    // Only the file source guarantees offset-based reads across workers.
    // Public callers may supply a source with a shared seek pointer.
    func canReadAhead(_ entry: ArchiveEntry) -> Bool {
        source is FileSource && entry.size >= 4096 && entry.size <= (32 << 20)
            && records.indices.contains(entry.index) && canCopyDeflate(entry)
    }

    private final class Forward: ReadStream {
        let packed: SourceStream
        let destination: WriteStream
        init(_ packed: SourceStream, _ destination: WriteStream) {
            self.packed = packed
            self.destination = destination
        }
        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            let n = try packed.read(into: buffer)
            if n > 0 { try destination.write(UnsafeRawBufferPointer(rebasing: buffer[..<n])) }
            return n
        }
    }

    func copyDeflate(_ entry: ArchiveEntry, to destination: WriteStream, progress: @escaping (Int) throws -> Void) throws -> UInt32 {
        let r = records[entry.index]
        let packed = try packedStream(r, path: entry.path)
        let decoder = InflateStream(Forward(packed, destination))
        let checked = CRCCheckingStream(decoder, expectedCRC: r.crc, expectedSize: r.size)
        try checked.copy(to: NullWriteStream()) { n in
            if checked.count > r.size { throw ArchiveError.corrupt("ZIP entry exceeds declared size") }
            try progress(n)
        }
        guard decoder.isFinished, packed.remaining == 0, decoder.takeUnusedInput().isEmpty else {
            throw ArchiveError.corrupt("ZIP compressed size mismatch")
        }
        return checked.value
    }

    public func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream {
        let r = records[entry.index]
        if entry.isDirectory { return MemoryReadStream([]) }
        var stream: ReadStream = try packedStream(r, path: entry.path)

        var method = r.method
        var verifyCRC = true
        if (r.flags & 1) != 0 {
            guard let pw = password else { throw ArchiveError(.passwordRequired) }
            if (r.flags & 0x40) != 0 { throw ArchiveError(.unsupportedEncryption, "PKWARE strong encryption") }
            if r.method == 99 {
                stream = try WinZipAESDecryptStream(stream, password: Array(pw.utf8), strength: r.aesStrength,
                                                    totalSize: r.compressedSize)
                method = r.aesMethod
                verifyCRC = r.aesVersion != 2
            } else {
                let check: [UInt8] = (r.flags & 0x08) != 0
                    ? [UInt8(r.dosTime >> 8)]
                    : [UInt8((r.crc >> 16) & 0xFF), UInt8(r.crc >> 24)]
                stream = try ZipReader.zipCrypto(stream, password: pw, check: check, codePage: codePage)
            }
        }

        let decoded: ReadStream
        switch method {
        case 0: decoded = stream
        case 8: decoded = InflateStream(stream)
        case 9: decoded = InflateStream(stream, deflate64: true)
        case 12: decoded = BZip2DecodeStream(stream)
        case 14:
            // 2 byte version, 2 byte properties size, properties, raw LZMA (maybe with EOS marker)
            let hdr = try stream.readExactly(4)
            let propLen = Int(le16(hdr, 2))
            let props = try stream.readExactly(propLen)
            decoded = try LZMADecodeStream(stream, properties: props, uncompressedSize: (r.flags & 2) != 0 ? nil : r.size)
        case 95: decoded = try XZDecodeStream(stream)
        default:
            throw ArchiveError(.unsupportedMethod, ZipReader.methodName(method))
        }
        let content = LimitedOutputStream(decoded, limit: r.size, requireEnd: method == 8 && r.flags & 1 == 0)
        return CRCCheckingStream(content, expectedCRC: verifyCRC ? r.crc : nil,
                                 expectedSize: r.size)
    }

    /// ZipCrypto with the UTF-8 password first and the legacy code page as fallback.
    static func zipCrypto(_ base: ReadStream, password: String, check: [UInt8], codePage: Int) throws -> ReadStream {
        // We need to retry with another encoding without consuming the stream: buffer the header.
        let header = try base.readExactly(12)
        var candidates: [[UInt8]] = [Array(password.utf8)]
        for cp in [codePage, 949, 932, 936] where cp != 0 && cp != 65001 {
            if let b = TextDecoding.encode(password, codePage: cp), !candidates.contains(b) { candidates.append(b) }
        }
        for pw in candidates {
            if let s = try? ZipCryptoDecryptStream(ConcatReadStream([MemoryReadStream(header), base]), password: pw, check: check) {
                return s
            }
        }
        throw ArchiveError(.wrongPassword)
    }
}

/// Stops after `limit` bytes of output (some encoders pad their streams).
final class LimitedOutputStream: ReadStream {
    private let base: ReadStream
    private var left: Int64
    private let enforce: Bool
    private let requireEnd: Bool

    init(_ base: ReadStream, limit: Int64, requireEnd: Bool = false) {
        self.base = base
        self.left = limit
        self.enforce = limit >= 0
        self.requireEnd = requireEnd
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if !enforce { return try base.read(into: buffer) }
        if left <= 0 {
            // The declared output count can be reached before the last
            // Deflate end code. Check that code even when the CRC matches.
            if requireEnd && !buffer.isEmpty {
                let n = try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<1]))
                if n != 0 { throw ArchiveError.corrupt("ZIP entry exceeds declared size") }
            }
            return 0
        }
        let want = Int(min(Int64(buffer.count), left))
        let n = try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<want]))
        left -= Int64(n)
        return n
    }
}
