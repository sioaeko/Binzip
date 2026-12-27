// SPDX-License-Identifier: MIT
// BinzipEngine - RAR reader. The RAR 5.0 container follows RARLAB's published "RAR 5.0 archive
// format" technote (vint fields, typed headers with extra areas, file encryption and hash
// records, archive encryption header, volumes). The RAR 4.x container (fixed little endian
// headers with 16 bit CRCs, Unicode name encoding, salts, old and new volume naming) and the
// RAR 3.x key derivation were written from public descriptions and black-box analysis of
// archives produced by RAR itself. No unrar code was used. Extraction only: RAR's license does
// not allow writing a RAR compressor, and Binzip does not contain one.
//
// Supported: store, RAR 5.0 LZ (+ delta / E8 / E8E9 / ARM filters), RAR 2.9/3.x LZ (+ the
// standard E8 / E8E9 / delta filter programs), solid archives, multi-volume sets
// (.part1.rar..., .rar/.r00...), AES-256 (RAR5, with header encryption and password check
// value), AES-128 (RAR 3.x/4.x, with header encryption), CRC-32 and BLAKE2sp checksums.
// Not supported: RAR 3.x PPMd blocks and custom RarVM programs, RAR 1.5/2.0 compression.

import Foundation

public final class RARReader: ArchiveFormatReader {
    static let signature4: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
    static let signature5: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]

    public static func probe(_ head: [UInt8]) -> Bool {
        head.starts(with: signature4) || head.starts(with: signature5)
    }

    struct Segment {
        var volume: Int
        var offset: Int64
        var size: Int64
    }

    /// RAR 5.0 file encryption record.
    struct Encryption5 {
        var kdfLog: Int
        var salt: [UInt8]
        var iv: [UInt8]
        var check: [UInt8]?    // 8 byte password check value
        var tweakedChecksums: Bool
    }

    final class Item {
        var isRAR5 = true
        var rawName: [UInt8] = []
        var unicodeName: String?   // RAR5 names and RAR4 names stored as Unicode
        var isDirectory = false
        var size: Int64 = 0
        var attributes: UInt64 = 0
        var hostOS = 0
        var modified: Date?
        var crc: UInt32?
        var blake2: [UInt8]?
        var segments: [Segment] = []
        var method = 0              // 0 store ... 5 best
        var version = 0             // RAR5 algorithm version, or RAR4 UNP_VER
        var dictionarySize: Int64 = 0
        var solid = false
        var encryption5: Encryption5?
        var salt4: [UInt8]?
        var encrypted4 = false
        var redirectType = 0
        var redirectTarget: String?
        var continues = false       // data continues in a volume that is missing
        var packedSize: Int64 { segments.reduce(0) { $0 + $1.size } }
        var isEncrypted: Bool { encryption5 != nil || encrypted4 }
        /// Takes part in LZ decoding (directories, stored files and links do not).
        var isLZ: Bool { !isDirectory && method != 0 && redirectType == 0 }
    }

    public private(set) var formatName = "RAR"
    public private(set) var entries: [ArchiveEntry] = []
    public private(set) var isSolid = false
    public private(set) var comment: String?
    public private(set) var codePage = 0
    private var items: [Item] = []
    private let sources: [RandomAccessSource]
    /// Derived keys by password, salt and KDF parameters, shared by all readers: RAR 3.x keys
    /// cost 2^18 SHA-1 rounds and every entry of an archive normally uses the same salt.
    private static var keyCache: [String: [[UInt8]]] = [:]
    private static let keyLock = NSLock()

    private static func cachedKey(_ k: String) -> [[UInt8]]? {
        keyLock.lock(); defer { keyLock.unlock() }
        return keyCache[k]
    }

    private static func storeKey(_ k: String, _ v: [[UInt8]]) {
        keyLock.lock(); defer { keyLock.unlock() }
        if keyCache.count > 64 { keyCache.removeAll() }
        keyCache[k] = v
    }
    private var commentItem: Item?

    // Sequential decoding cache for solid archives.
    private var cachedUnpacker: RARUnpacker?
    private var cachedChain = -1
    private var cachedNext = -1
    private var cachedPassword: String?

    /// `sources` are the volumes in order. `password` is needed when headers are encrypted.
    public init(sources: [RandomAccessSource], password: String? = nil, codePage: Int = 0) throws {
        guard !sources.isEmpty else { throw ArchiveError(.notArchive) }
        self.sources = sources
        // Entries whose data continues past the last available volume keep `continues` and
        // report `.missingVolume` when opened.
        for (i, src) in sources.enumerated() {
            let more: Bool
            let head = try src.bytesUpTo(at: 0, count: 8)
            if head.starts(with: RARReader.signature5) {
                formatName = "RAR5"
                more = try parseRAR5(volume: i, src, password: password)
            } else if head.starts(with: RARReader.signature4) {
                formatName = "RAR"
                more = try parseRAR4(volume: i, src, password: password)
            } else {
                if i == 0 { throw ArchiveError(.notArchive) }
                throw ArchiveError(.missingVolume, "volume \(i + 1) is not a RAR volume")
            }
            if !more { break }
        }
        try buildEntries(codePage)
        if let c = commentItem { comment = try? readComment(c) }
    }

    // MARK: - RAR 5.0 headers

    private static func vint(_ c: inout ByteCursor) throws -> UInt64 {
        var v: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let b = try c.u8()
            if shift < 64 { v |= UInt64(b & 0x7F) << shift }
            if b < 0x80 { return v }
            shift += 7
            if shift > 63 { throw ArchiveError.corrupt("RAR5 vint") }
        }
    }

    /// Parses one RAR5 volume. Returns true when the archive continues in the next volume.
    private func parseRAR5(volume: Int, _ src: RandomAccessSource, password: String?) throws -> Bool {
        var pos: Int64 = 8
        var headerKey: [UInt8]?
        while pos < src.size {
            var header: [UInt8]
            var dataStart: Int64
            if let key = headerKey {
                guard pos + 32 <= src.size else { break }
                let iv = try src.bytes(at: pos, count: 16)
                let first = try RARReader.decryptCBC(try src.bytes(at: pos + 16, count: 16), key: key, iv: iv)
                var c = ByteCursor(first, pos: 4)
                let size = try RARReader.vint(&c)
                guard size > 0, size < 0x20_0000 else { throw ArchiveError(.wrongPassword) }
                let total = c.pos + Int(size)
                let padded = (total + 15) & ~15
                header = Array(try RARReader.decryptCBC(try src.bytes(at: pos + 16, count: padded), key: key, iv: iv)[0..<total])
                dataStart = pos + 16 + Int64(padded)
            } else {
                let start = try src.bytesUpTo(at: pos, count: 7)
                guard start.count >= 5 else { break }
                var c = ByteCursor(start, pos: 4)
                let size = try RARReader.vint(&c)
                guard size > 0, size < 0x20_0000 else { throw ArchiveError.corrupt("RAR5 header size") }
                let total = c.pos + Int(size)
                header = try src.bytes(at: pos, count: total)
                dataStart = pos + Int64(total)
            }
            guard CRC32.checksum(Array(header[4...])) == le32(header, 0) else {
                if headerKey != nil { throw ArchiveError(.wrongPassword) }
                throw ArchiveError.corrupt("RAR5 header CRC")
            }
            var c = ByteCursor(header, pos: 4)
            _ = try RARReader.vint(&c)
            let type = try RARReader.vint(&c)
            let flags = try RARReader.vint(&c)
            let extraSize = (flags & 1) != 0 ? Int(try RARReader.vint(&c)) : 0
            let dataSize = (flags & 2) != 0 ? Int64(try RARReader.vint(&c)) : 0
            guard extraSize <= header.count - c.pos else { throw ArchiveError.corrupt("RAR5 extra area") }
            let extraStart = header.count - extraSize
            pos = dataStart + dataSize

            switch type {
            case 1: // main archive header
                let archiveFlags = try RARReader.vint(&c)
                if (archiveFlags & 4) != 0 { isSolid = true }
            case 2, 3: // file / service header
                let item = try parseRAR5File(&c, extraStart: extraStart, header: header)
                let seg = Segment(volume: volume, offset: dataStart, size: dataSize)
                if type == 3 {
                    if String(decoding: item.rawName, as: UTF8.self) == "CMT" {
                        item.segments = [seg]
                        commentItem = item
                    }
                    continue
                }
                if (flags & 0x08) != 0, let prev = items.last, prev.rawName == item.rawName {
                    // continuation of a file split across volumes: the last part has the real checksum
                    prev.segments.append(seg)
                    prev.crc = item.crc
                    prev.blake2 = item.blake2
                    prev.continues = (flags & 0x10) != 0
                    // One CBC stream across parts (first IV), but only the last part's
                    // record says whether its checksums are tweaked.
                    if let e = item.encryption5 { prev.encryption5?.tweakedChecksums = e.tweakedChecksums }
                    continue
                }
                item.segments = [seg]
                item.continues = (flags & 0x10) != 0
                items.append(item)
            case 4: // archive encryption header
                let version = try RARReader.vint(&c)
                guard version == 0 else { throw ArchiveError(.unsupportedEncryption, "RAR5 encryption version \(version)") }
                let encFlags = try RARReader.vint(&c)
                let kdf = Int(try c.u8())
                let salt = try c.take(16)
                let check = (encFlags & 1) != 0 ? try c.take(12) : nil
                guard let pw = password else { throw ArchiveError(.passwordRequired) }
                let keys = try rar5Keys(password: pw, salt: salt, kdfLog: kdf)
                if let check, !RARReader.checkMatches(check, keys[2]) { throw ArchiveError(.wrongPassword) }
                headerKey = keys[0]
            case 5: // end of archive
                let endFlags = try RARReader.vint(&c)
                return (endFlags & 1) != 0
            default:
                break
            }
        }
        return false
    }

    private func parseRAR5File(_ c: inout ByteCursor, extraStart: Int, header: [UInt8]) throws -> Item {
        let it = Item()
        it.isRAR5 = true
        let fileFlags = try RARReader.vint(&c)
        let unpSize = try RARReader.vint(&c)
        it.attributes = try RARReader.vint(&c)
        if (fileFlags & 2) != 0 { it.modified = Date(timeIntervalSince1970: TimeInterval(try c.u32())) }
        if (fileFlags & 4) != 0 { it.crc = try c.u32() }
        let compInfo = try RARReader.vint(&c)
        it.hostOS = Int(try RARReader.vint(&c))
        let nameLen = Int(try RARReader.vint(&c))
        it.rawName = try c.take(nameLen)
        it.unicodeName = String(decoding: it.rawName, as: UTF8.self)
        it.isDirectory = (fileFlags & 1) != 0
        it.size = (fileFlags & 8) != 0 ? -1 : Int64(clamping: unpSize)
        it.version = Int(compInfo & 0x3F)
        it.solid = (compInfo & 0x40) != 0
        it.method = Int((compInfo >> 7) & 7)
        var dict = Int64(0x20000) << Int64((compInfo >> 10) & 0x1F)
        if it.version > 0 { dict += dict / 32 * Int64((compInfo >> 15) & 0x1F) }
        it.dictionarySize = dict

        var x = ByteCursor(header, pos: extraStart)
        while x.remaining > 0 {
            let size = Int(try RARReader.vint(&x))
            let recordStart = x.pos
            guard size > 0, size <= x.remaining else { throw ArchiveError.corrupt("RAR5 extra record") }
            var r = ByteCursor(Array(header[recordStart..<(recordStart + size)]))
            let type = try RARReader.vint(&r)
            switch type {
            case 1: // encryption
                let version = try RARReader.vint(&r)
                guard version == 0 else { throw ArchiveError(.unsupportedEncryption, "RAR5 encryption version \(version)") }
                let flags = try RARReader.vint(&r)
                let kdf = Int(try r.u8())
                let salt = try r.take(16)
                let iv = try r.take(16)
                var check: [UInt8]?
                if (flags & 1) != 0 {
                    let v = try r.take(12)
                    // The last 4 bytes protect the check value itself (SHA-256 of the first 8).
                    if Array(SHA256.hash(Array(v[0..<8])).prefix(4)) == Array(v[8..<12]) { check = Array(v[0..<8]) }
                }
                it.encryption5 = Encryption5(kdfLog: kdf, salt: salt, iv: iv, check: check, tweakedChecksums: (flags & 2) != 0)
            case 2: // hash
                if try RARReader.vint(&r) == 0 { it.blake2 = try r.take(32) }
            case 3: // high precision times
                let flags = try RARReader.vint(&r)
                if (flags & 2) != 0 {
                    if (flags & 1) != 0 {
                        var t = TimeInterval(try r.u32())
                        // nanoseconds follow all the stored times
                        if (flags & 0x10) != 0 {
                            let count = [2, 4, 8].filter { (flags & UInt64($0)) != 0 }.count
                            var n = ByteCursor(r.bytes, pos: r.pos + (count - 1) * 4)
                            if let ns = try? n.u32() { t += TimeInterval(ns) / 1e9 }
                        }
                        it.modified = Date(timeIntervalSince1970: t)
                    } else {
                        it.modified = DOSDateTime.fromFileTime(try r.u64())
                    }
                }
            case 5: // redirection (links)
                it.redirectType = Int(try RARReader.vint(&r))
                _ = try RARReader.vint(&r)
                let len = Int(try RARReader.vint(&r))
                it.redirectTarget = String(decoding: try r.take(len), as: UTF8.self)
            default:
                break
            }
            x.pos = recordStart + size
        }
        return it
    }

    // MARK: - RAR 4.x headers

    /// Parses one RAR 1.5-4.x volume. Returns true when the archive continues in the next volume.
    private func parseRAR4(volume: Int, _ src: RandomAccessSource, password: String?) throws -> Bool {
        var pos: Int64 = 7
        var encryptedHeaders = false
        var nextVolume = false
        var volumeFlag = false
        while pos + 7 <= src.size {
            var header: [UInt8]
            var headerEnd: Int64
            if encryptedHeaders {
                guard let pw = password else { throw ArchiveError(.passwordRequired) }
                guard pos + 24 <= src.size else { break }
                let salt = try src.bytes(at: pos, count: 8)
                let keys = rar3Key(password: pw, salt: salt)
                let first = try RARReader.decryptCBC(try src.bytes(at: pos + 8, count: 16), key: keys[0], iv: keys[1])
                let size = Int(le16(first, 5))
                guard size >= 7 else { throw ArchiveError(.wrongPassword) }
                let padded = (size + 15) & ~15
                guard pos + 8 + Int64(padded) <= src.size else { throw ArchiveError(.wrongPassword) }
                header = Array(try RARReader.decryptCBC(try src.bytes(at: pos + 8, count: padded), key: keys[0], iv: keys[1])[0..<size])
                headerEnd = pos + 8 + Int64(padded)
            } else {
                let base = try src.bytes(at: pos, count: 7)
                let size = Int(le16(base, 5))
                guard size >= 7 else { throw ArchiveError.corrupt("RAR header size") }
                header = try src.bytes(at: pos, count: size)
                headerEnd = pos + Int64(size)
            }
            let type = header[2]
            let flags = le16(header, 3)
            let crcOK = UInt16(CRC32.checksum(Array(header[2...])) & 0xFFFF) == le16(header, 0)
            if !crcOK {
                if encryptedHeaders { throw ArchiveError(.wrongPassword) }
                if type == 0x74 || type == 0x73 { throw ArchiveError.corrupt("RAR header CRC") }
            }
            var addSize: Int64 = 0
            switch type {
            case 0x73: // archive header
                volumeFlag = (flags & 0x0001) != 0
                if (flags & 0x0008) != 0 { isSolid = true }
                if (flags & 0x0080) != 0 {
                    guard password != nil else { throw ArchiveError(.passwordRequired) }
                    encryptedHeaders = true
                }
            case 0x74, 0x7A: // file header, service header
                guard header.count >= 32 else { throw ArchiveError.corrupt("RAR file header") }
                var c = ByteCursor(header, pos: 7)
                var packSize = Int64(try c.u32())
                var unpSize = Int64(try c.u32())
                let it = Item()
                it.isRAR5 = false
                it.hostOS = Int(try c.u8())
                it.crc = try c.u32()
                let dosTime = try c.u32()
                it.version = Int(try c.u8())
                it.method = Int(try c.u8()) - 0x30
                let nameSize = Int(try c.u16())
                it.attributes = UInt64(try c.u32())
                if (flags & 0x0100) != 0 {
                    packSize |= Int64(try c.u32()) << 32
                    unpSize |= Int64(try c.u32()) << 32
                }
                let name = try c.take(nameSize)
                if (flags & 0x0400) != 0 { it.salt4 = try c.take(8) }
                it.modified = DOSDateTime.date(time: UInt16(dosTime & 0xFFFF), date: UInt16(dosTime >> 16))
                if (flags & 0x1000) != 0, let precise = RARReader.extendedMTime(&c, dosTime: dosTime) { it.modified = precise }
                if (flags & 0x0200) != 0, let z = name.firstIndex(of: 0) {
                    it.rawName = Array(name[..<z])
                    it.unicodeName = RARReader.decodeUnicodeName(Array(name[..<z]), Array(name[(z + 1)...]))
                } else {
                    it.rawName = name
                    if (flags & 0x0200) != 0 { it.unicodeName = String(decoding: name, as: UTF8.self) }
                }
                it.isDirectory = (flags & 0x00E0) == 0x00E0
                it.dictionarySize = Int64(0x10000) << Int64((flags >> 5) & 7)
                it.solid = (flags & 0x0010) != 0
                it.encrypted4 = (flags & 0x0004) != 0
                it.size = unpSize
                addSize = packSize
                let seg = Segment(volume: volume, offset: headerEnd, size: packSize)
                if type == 0x7A {
                    if it.rawName == Array("CMT".utf8) {
                        it.segments = [seg]
                        commentItem = it
                    }
                    break
                }
                if (flags & 0x0001) != 0, let prev = items.last, prev.rawName == it.rawName {
                    prev.segments.append(seg)
                    prev.crc = it.crc
                    prev.continues = (flags & 0x0002) != 0
                    break
                }
                it.segments = [seg]
                it.continues = (flags & 0x0002) != 0
                // Unix symlinks keep their target as file data.
                items.append(it)
            case 0x7B: // end of archive
                nextVolume = (flags & 0x0001) != 0
                return nextVolume
            default:
                if (flags & 0x8000) != 0, header.count >= 11 { addSize = Int64(le32(header, 7)) }
            }
            pos = headerEnd + addSize
        }
        // Old volumes without an end header: trust the archive header's volume flag.
        return volumeFlag && items.last?.continues == true
    }

    /// Extended time field of RAR 2.9+: refines the modification time to 100 ns.
    private static func extendedMTime(_ c: inout ByteCursor, dosTime: UInt32) -> Date? {
        guard let flags = try? c.u16() else { return nil }
        let mode = Int(flags >> 12)
        guard (mode & 8) != 0, var date = DOSDateTime.date(time: UInt16(dosTime & 0xFFFF), date: UInt16(dosTime >> 16)) else { return nil }
        if (mode & 4) != 0 { date += 1 }
        let count = mode & 3
        var rem = 0
        for k in 0..<count {
            guard let b = try? c.u8() else { return nil }
            rem |= Int(b) << ((k + 3 - count) * 8)
        }
        return date + TimeInterval(rem) / 1e7
    }

    /// RAR 2.x-4.x Unicode names: a compact encoding against the ASCII name stored before it.
    static func decodeUnicodeName(_ std: [UInt8], _ enc: [UInt8]) -> String? {
        guard !enc.isEmpty else { return nil }
        var out: [UInt16] = []
        var p = 0
        let high = UInt16(enc[p]); p += 1
        var flags = 0
        var flagBits = 0
        func byte() -> UInt16? {
            guard p < enc.count else { return nil }
            defer { p += 1 }
            return UInt16(enc[p])
        }
        while p < enc.count {
            if flagBits == 0 {
                flags = Int(enc[p]); p += 1
                flagBits = 8
            }
            switch flags >> 6 {
            case 0:
                guard let b = byte() else { break }
                out.append(b)
            case 1:
                guard let b = byte() else { break }
                out.append(b | high << 8)
            case 2:
                guard let lo = byte(), let hi = byte() else { break }
                out.append(lo | hi << 8)
            default:
                guard let len = byte() else { break }
                if (len & 0x80) != 0 {
                    guard let corr = byte() else { break }
                    for _ in 0..<(Int(len & 0x7F) + 2) where out.count < std.count {
                        out.append((UInt16(std[out.count]) &+ corr) & 0xFF | high << 8)
                    }
                } else {
                    for _ in 0..<(Int(len) + 2) where out.count < std.count {
                        out.append(UInt16(std[out.count]))
                    }
                }
            }
            flags = (flags << 2) & 0xFF
            flagBits -= 2
        }
        return String(decoding: out, as: UTF16.self)
    }

    // MARK: - Entries

    private func buildEntries(_ requested: Int) throws {
        let legacy = items.filter { $0.unicodeName == nil && !TextDecoding.isASCII($0.rawName) }.map(\.rawName)
        var cp = requested
        if cp == 0 && !legacy.isEmpty {
            cp = TextDecoding.detectCodePage(legacy)
            if cp == 0 && legacy.allSatisfy(TextDecoding.isValidUTF8) { cp = 65001 }
        }
        codePage = legacy.isEmpty ? 0 : cp
        entries = items.enumerated().map { i, it in
            let name = it.unicodeName ?? TextDecoding.decode(it.rawName, codePage: cp == 0 ? 437 : cp)
            var e = ArchiveEntry(index: i, path: normalizeArchivePath(name), isDirectory: it.isDirectory,
                                 size: it.isDirectory ? 0 : it.size, compressedSize: it.packedSize)
            if it.unicodeName == nil { e.rawName = it.rawName }
            e.modified = it.modified
            e.isEncrypted = it.isEncrypted
            if !(it.encryption5?.tweakedChecksums ?? false) { e.crc32 = it.isDirectory ? nil : it.crc }
            let unix = it.isRAR5 ? it.hostOS == 1 : it.hostOS == 3
            if unix {
                e.posixPermissions = UInt16(it.attributes & 0o7777)
                if !it.isDirectory && (it.attributes & 0xF000) == 0xA000 { e.isSymlink = true }
            }
            switch it.redirectType {
            case 1, 2, 3:
                e.isSymlink = true
                e.linkTarget = it.redirectTarget
            case 4, 5:
                e.method = "hardlink"
                e.linkTarget = it.redirectTarget
            default:
                break
            }
            if e.method.isEmpty {
                let level = ["Store", "Fastest", "Fast", "Normal", "Good", "Best"][safe: it.method] ?? "Method \(it.method)"
                e.method = it.method == 0 ? level : (it.isRAR5 ? "RAR5 \(level)" : "RAR\(it.version / 10).\(it.version % 10) \(level)")
                if it.encryption5 != nil { e.method += " AES-256" } else if it.encrypted4 { e.method += " AES-128" }
            }
            return e
        }
    }

    public func setCodePage(_ codePage: Int) throws { try buildEntries(codePage) }

    // MARK: - Crypto

    static func decryptCBC(_ data: [UInt8], key: [UInt8], iv: [UInt8]) throws -> [UInt8] {
        try AESCBCDecryptStream(MemoryReadStream(data), key: key, iv: iv).readAll()
    }

    /// The first 8 bytes of a stored check value against the derived 32 byte value.
    static func checkMatches(_ stored: [UInt8], _ derived: [UInt8]) -> Bool {
        var folded = [UInt8](repeating: 0, count: 8)
        for (i, b) in derived.enumerated() { folded[i % 8] ^= b }
        return Array(stored.prefix(8)) == folded
    }

    /// RAR5 key derivation: one PBKDF2-HMAC-SHA256 chain read at three points. The value after
    /// 2^kdfLog iterations is the AES-256 key, 16 iterations later the checksum key, and 16
    /// more the password check value. Returns [key, hashKey, check].
    func rar5Keys(password: String, salt: [UInt8], kdfLog: Int) throws -> [[UInt8]] {
        guard kdfLog <= 24 else { throw ArchiveError(.unsupportedEncryption, "RAR5 KDF count 2^\(kdfLog)") }
        let cacheKey = "5\u{0}\(password)\u{0}\(salt)\u{0}\(kdfLog)"
        if let k = RARReader.cachedKey(cacheKey) { return k }
        let mac = HMAC<SHA256>(key: Array(password.utf8))
        var m = mac
        m.update(salt + [0, 0, 0, 1])
        var u = m.finalize()
        var t = u
        var out: [[UInt8]] = []
        for rounds in [(1 << kdfLog) - 1, 16, 16] {
            for _ in 0..<rounds {
                var mm = mac
                mm.update(u)
                u = mm.finalize()
                for i in 0..<32 { t[i] ^= u[i] }
            }
            out.append(t)
        }
        RARReader.storeKey(cacheKey, out)
        return out
    }

    /// RAR 3.x/4.x key derivation: 2^18 SHA-1 rounds over UTF-16LE password + salt + counter.
    /// Intermediate digests give the IV; the final digest (as little endian words) the AES-128 key.
    func rar3Key(password: String, salt: [UInt8]) -> [[UInt8]] {
        let cacheKey = "3\u{0}\(password)\u{0}\(salt)"
        if let k = RARReader.cachedKey(cacheKey) { return k }
        var seed: [UInt8] = []
        for u in password.utf16.prefix(127) { seed.append(UInt8(u & 0xFF)); seed.append(UInt8(u >> 8)) }
        seed += salt
        let rounds = 0x40000
        let step = rounds / 16
        var sha = SHA1()
        var iv = [UInt8](repeating: 0, count: 16)
        var chunk: [UInt8] = []
        chunk.reserveCapacity((seed.count + 3) * step)
        for i in 0..<rounds {
            let counter = [UInt8(i & 0xFF), UInt8((i >> 8) & 0xFF), UInt8((i >> 16) & 0xFF)]
            if i % step == 0 {
                sha.update(chunk)
                chunk.removeAll(keepingCapacity: true)
                sha.update(seed + counter)
                var snapshot = sha
                iv[i / step] = snapshot.finalize()[19]
            } else {
                chunk += seed
                chunk += counter
            }
        }
        sha.update(chunk)
        let d = sha.finalize()
        let key: [UInt8] = (0..<16).map { (i: Int) -> UInt8 in d[(i / 4) * 4 + 3 - i % 4] }
        RARReader.storeKey(cacheKey, [key, iv])
        return [key, iv]
    }

    // MARK: - Streams

    private func packedStream(_ it: Item) -> ReadStream {
        let parts: [ReadStream] = it.segments.map { sources[$0.volume].stream(from: $0.offset, length: $0.size) }
        return parts.count == 1 ? parts[0] : ConcatReadStream(parts)
    }

    /// Packed data, decrypted when needed. Also returns the RAR5 checksum key.
    private func dataStream(_ it: Item, password: String?) throws -> (ReadStream, [UInt8]?) {
        let raw = packedStream(it)
        if let enc = it.encryption5 {
            guard let pw = password else { throw ArchiveError(.passwordRequired) }
            let keys = try rar5Keys(password: pw, salt: enc.salt, kdfLog: enc.kdfLog)
            if let check = enc.check, !RARReader.checkMatches(check, keys[2]) { throw ArchiveError(.wrongPassword) }
            return (AESCBCDecryptStream(raw, key: keys[0], iv: enc.iv), enc.tweakedChecksums ? keys[1] : nil)
        }
        if it.encrypted4 {
            guard let pw = password else { throw ArchiveError(.passwordRequired) }
            guard let salt = it.salt4 else { throw ArchiveError(.unsupportedEncryption, "RAR 2.x encryption") }
            let keys = rar3Key(password: pw, salt: salt)
            return (AESCBCDecryptStream(raw, key: keys[0], iv: keys[1]), nil)
        }
        return (raw, nil)
    }

    private func checkSupported(_ it: Item) throws {
        if it.method < 0 || it.method > 5 { throw ArchiveError(.unsupportedMethod, "RAR method \(it.method)") }
        if it.method == 0 { return }
        if it.isRAR5 {
            if it.version > 1 { throw ArchiveError(.unsupportedMethod, "RAR5 algorithm version \(it.version)") }
        } else if it.version < 29 || it.version > 36 {
            throw ArchiveError(.unsupportedMethod, "RAR \(it.version / 10).\(it.version % 10) compression (only RAR 2.9 and later is supported)")
        }
    }

    /// First item of the solid run that `index` belongs to.
    private func chainStart(_ index: Int) -> Int {
        var j = index
        while items[j].solid {
            guard let prev = (0..<j).last(where: { items[$0].isLZ }) else { break }
            j = prev
        }
        return j
    }

    private func makeUnpacker(_ chain: Int) -> RARUnpacker {
        let first = items[chain]
        var total: Int64 = 0
        var dict = first.dictionarySize
        var k = chain
        while k < items.count {
            let it = items[k]
            if it.isLZ {
                if k != chain && !it.solid { break }
                if it.size < 0 { total = -1 } else if total >= 0 { total += it.size }
                dict = max(dict, it.dictionarySize)
            }
            k += 1
        }
        if first.isRAR5 { return RAR5Unpacker(dictionarySize: dict, totalHint: total, version: first.version) }
        return RAR3Unpacker(dictionarySize: dict, totalHint: total)
    }

    private func drain(_ u: RARUnpacker) throws {
        var scratch = [UInt8](repeating: 0, count: 64 * 1024)
        while try scratch.withUnsafeMutableBytes({ try u.read(into: $0) }) > 0 {}
    }

    /// Decoder positioned at the start of item `index`, reusing the solid cache when possible.
    private func lzStream(_ index: Int, password: String?) throws -> ReadStream {
        let chain = chainStart(index)
        var u: RARUnpacker
        var from: Int
        if let c = cachedUnpacker, cachedChain == chain, cachedNext <= index, cachedNext > chain, cachedPassword == password {
            u = c
            from = cachedNext
            try drain(u)
        } else {
            u = makeUnpacker(chain)
            from = chain
        }
        cachedUnpacker = nil
        for k in from...index where items[k].isLZ {
            let it = items[k]
            if k != index && it.continues { throw ArchiveError(.missingVolume) }
            let (packed, _) = try dataStream(it, password: password)
            try u.startFile(packed, size: it.size, solid: k != chain)
            if k != index { try drain(u) }
        }
        cachedUnpacker = u
        cachedChain = chain
        cachedNext = index + 1
        cachedPassword = password
        return RARUnpackerStream(u) { [weak self] in self?.cachedUnpacker = nil }
    }

    public func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream {
        let it = items[entry.index]
        if it.isDirectory || it.redirectType != 0 { return MemoryReadStream([]) }
        if it.continues { throw ArchiveError(.missingVolume, entry.path) }
        try checkSupported(it)
        let (data, hashKey) = try dataStream(it, password: password)
        let decoded: ReadStream
        if it.method == 0 {
            decoded = LimitedOutputStream(data, limit: it.size)
        } else {
            do {
                decoded = try lzStream(entry.index, password: password)
            } catch let e as ArchiveError where it.isEncrypted && [.corrupted, .truncated, .crcMismatch].contains(e.code) {
                // RAR 4.x has no password verifier: garbage from a wrong key fails to decode.
                cachedUnpacker = nil
                throw ArchiveError(.wrongPassword)
            }
        }
        let checked = RARChecksumStream(decoded, size: it.size, crc: it.crc, blake2: it.blake2, hashKey: hashKey)
        return it.isEncrypted ? PasswordErrorMapping(checked) { [weak self] in self?.cachedUnpacker = nil } : checked
    }

    private func readComment(_ it: Item) throws -> String? {
        guard !it.isEncrypted, it.size >= 0, it.size < 1 << 20 else { return nil }
        let bytes: [UInt8]
        if it.method == 0 {
            bytes = try LimitedOutputStream(packedStream(it), limit: it.size).readAll()
        } else {
            try checkSupported(it)
            let u: RARUnpacker = it.isRAR5 ? RAR5Unpacker(dictionarySize: it.dictionarySize, totalHint: it.size, version: it.version)
                : RAR3Unpacker(dictionarySize: it.dictionarySize, totalHint: it.size)
            try u.startFile(packedStream(it), size: it.size, solid: false)
            bytes = try RARUnpackerStream(u) {}.readAll()
        }
        var text = bytes
        while text.last == 0 { text.removeLast() }
        if text.isEmpty { return nil }
        return TextDecoding.isValidUTF8(text) ? String(decoding: text, as: UTF8.self) : TextDecoding.decode(text, codePage: codePage == 0 ? 437 : codePage)
    }
}

/// Output of one file from a (possibly shared) RAR decoder.
final class RARUnpackerStream: ReadStream {
    private let unpacker: RARUnpacker
    private let onError: () -> Void

    init(_ unpacker: RARUnpacker, onError: @escaping () -> Void) {
        self.unpacker = unpacker
        self.onError = onError
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        do {
            return try unpacker.read(into: buffer)
        } catch {
            onError()
            throw error
        }
    }
}

/// Verifies size, CRC-32 and/or BLAKE2sp of an entry. With a checksum key (RAR5 encrypted
/// archives) the stored values are HMAC-SHA256 "tweaked" versions of the real ones.
final class RARChecksumStream: ReadStream {
    private let base: ReadStream
    private let size: Int64
    private let expectedCRC: UInt32?
    private let expectedBLAKE2: [UInt8]?
    private let hashKey: [UInt8]?
    private var crc = CRC32()
    private var blake: BLAKE2sp?
    private var count: Int64 = 0
    private var verified = false

    init(_ base: ReadStream, size: Int64, crc: UInt32?, blake2: [UInt8]?, hashKey: [UInt8]?) {
        self.base = base
        self.size = size
        self.expectedCRC = crc
        self.expectedBLAKE2 = blake2
        self.hashKey = hashKey
        if blake2 != nil { blake = BLAKE2sp() }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = try base.read(into: buffer)
        if n > 0 {
            let chunk = UnsafeRawBufferPointer(rebasing: buffer[0..<n])
            if expectedCRC != nil { crc.update(chunk) }
            blake?.update(chunk)
            count += Int64(n)
            return n
        }
        if verified { return 0 }
        verified = true
        if size >= 0 && count != size { throw ArchiveError(.corrupted, "size mismatch (expected \(size), got \(count))") }
        if let e = expectedCRC {
            var v = crc.value
            if let key = hashKey {
                let d = HMAC<SHA256>.mac(key: key, data: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)])
                v = 0
                for (i, b) in d.enumerated() { v ^= UInt32(b) << UInt32((i & 3) * 8) }
            }
            if v != e { throw ArchiveError(.crcMismatch) }
        }
        if let e = expectedBLAKE2, var b = blake {
            var digest = b.finalize()
            if let key = hashKey { digest = HMAC<SHA256>.mac(key: key, data: digest) }
            if digest != e { throw ArchiveError(.crcMismatch, "BLAKE2sp") }
        }
        return 0
    }
}
