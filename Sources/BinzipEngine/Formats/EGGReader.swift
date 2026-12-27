// SPDX-License-Identifier: MIT
// BinzipEngine - EGG reader, implemented from ESTsoft's published "EGG Format Specification 1.0"
// and verified with independent sample archives. Read-only by design: the specification's
// license does not allow using it to build an EGG compressor.
//
// Supported: split volumes (.vol1.egg, .vol2.egg ...), solid archives, Store / Deflate /
// BZip2 / LZMA blocks, multi-block files, UTF-8 and locale (CP949/CP932) names, Windows and
// POSIX attributes, ZipCrypto and AES-128/256 encryption, file and archive comments.
// LEA-128/256 encryption is supported. Not supported: AZO compression (undocumented).

import Foundation

public final class EGGReader: ArchiveFormatReader {
    enum Sig {
        static let egg: UInt32 = 0x4147_4745
        static let file: UInt32 = 0x0A85_90E3
        static let block: UInt32 = 0x02B5_0C13
        static let encrypt: UInt32 = 0x08D1_470F
        static let filename: UInt32 = 0x0A85_91AC
        static let windows: UInt32 = 0x2C86_950B
        static let posix: UInt32 = 0x1EE9_22E5
        static let comment: UInt32 = 0x04C6_3672
        static let split: UInt32 = 0x24F5_A262
        static let solid: UInt32 = 0x24E5_A060
        static let dummy: UInt32 = 0x0746_3307
        static let skip: UInt32 = 0xFFFF_0000
        static let globalEncrypt: UInt32 = 0x08D1_44A8
        static let end: UInt32 = 0x08E2_8222
    }

    struct Block {
        var method: UInt8
        var size: Int64
        var compressedSize: Int64
        var crc: UInt32
        var dataOffset: Int64
    }

    struct Encryption {
        var method: UInt8       // 0 ZipCrypto, 1 AES128, 2 AES256, 5 LEA128, 6 LEA256
        var data: [UInt8]       // header payload after the method byte
    }

    struct FileRecord {
        var id: UInt32 = 0
        var length: Int64 = 0
        var rawName: [UInt8] = []
        var nameIsUTF8 = true
        var locale = 0
        var parentID: UInt32?
        var windowsAttributes: UInt8?
        var mtime: Date?
        var posixMode: UInt32?
        var comment: String?
        var encryption: Encryption?
        var blocks: [Block] = []
    }

    public let formatName = "EGG"
    public private(set) var entries: [ArchiveEntry] = []
    public private(set) var comment: String?
    public private(set) var codePage = 0
    public private(set) var isSolid = false
    private var files: [FileRecord] = []
    private var solidBlocks: [Block] = []
    private let source: RandomAccessSource

    // solid decoding cache
    private var solidStream: ReadStream?
    private var solidPos: Int64 = 0

    public init(source: RandomAccessSource, codePage: Int = 0) throws {
        self.source = source
        try parse()
        try decodeNames(codePage)
    }

    public static func probe(_ head: [UInt8]) -> Bool {
        head.count >= 4 && le32(head, 0) == Sig.egg
    }

    // MARK: volumes

    /// name.vol1.egg -> continuous source over vol1, vol2, ... (later volume headers removed).
    public static func volumeSource(for url: URL) throws -> RandomAccessSource {
        let name = url.lastPathComponent
        guard let range = name.range(of: #"\.vol(\d+)\.egg$"#, options: [.regularExpression, .caseInsensitive]) else {
            return try FileSource(url: url)
        }
        let base = String(name[..<range.lowerBound])
        let dir = url.deletingLastPathComponent()
        var parts: [RandomAccessSource] = []
        var n = 1
        while true {
            let u = dir.appendingPathComponent("\(base).vol\(n).egg")
            if !FileManager.default.fileExists(atPath: u.path) { break }
            let f = try FileSource(url: u)
            if n == 1 {
                parts.append(f)
            } else {
                let start = try headerEnd(of: f)
                parts.append(SubSource(f, start: start))
            }
            n += 1
        }
        if parts.isEmpty { return try FileSource(url: url) }
        if parts.count == 1 { return parts[0] }
        return MultiFileSource(parts: parts)
    }

    /// Offset just after a volume's EGG header and its extra fields.
    private static func headerEnd(of src: RandomAccessSource) throws -> Int64 {
        let h = try src.bytes(at: 0, count: 14)
        guard le32(h, 0) == Sig.egg else { throw ArchiveError.corrupt("EGG volume header") }
        var pos: Int64 = 14
        while true {
            let sig = le32(try src.bytes(at: pos, count: 4), 0)
            if sig == Sig.end { return pos + 4 }
            pos = try skipExtra(src, at: pos).next
        }
    }

    /// Reads an extra field at `pos`; returns (signature, flags, body, next offset).
    private static func skipExtra(_ src: RandomAccessSource, at pos: Int64) throws -> (sig: UInt32, flags: UInt8, body: [UInt8], next: Int64) {
        let h = try src.bytes(at: pos, count: 7)
        let sig = le32(h, 0)
        let flags = h[4]
        var size: Int64
        var headerSize: Int64
        if flags & 1 != 0 {
            size = Int64(le32(try src.bytes(at: pos + 5, count: 4), 0))
            headerSize = 9
        } else {
            size = Int64(le16(h, 5))
            headerSize = 7
        }
        // filename headers carry optional locale / parent id outside of "size"
        var extraPrefix: Int64 = 0
        if sig == Sig.filename {
            if flags & 0x08 != 0 { extraPrefix += 2 }
            if flags & 0x10 != 0 { extraPrefix += 4 }
        }
        let bodyLen = size + extraPrefix
        guard bodyLen >= 0, bodyLen < 1 << 26 else { throw ArchiveError.corrupt("EGG extra field size") }
        let body = try src.bytes(at: pos + headerSize, count: Int(bodyLen))
        return (sig, flags, body, pos + headerSize + bodyLen)
    }

    // MARK: parsing

    private func parse() throws {
        let h = try source.bytes(at: 0, count: 14)
        guard le32(h, 0) == Sig.egg else { throw ArchiveError(.notArchive) }
        var pos: Int64 = 14
        // archive extra fields
        while true {
            let sig = le32(try source.bytes(at: pos, count: 4), 0)
            if sig == Sig.end { pos += 4; break }
            let f = try EGGReader.skipExtra(source, at: pos)
            if f.sig == Sig.solid { isSolid = true }
            pos = f.next
        }

        var current: FileRecord?
        func finishFile() {
            if let c = current { files.append(c) }
            current = nil
        }

        while pos + 4 <= source.size {
            let sig = le32(try source.bytes(at: pos, count: 4), 0)
            switch sig {
            case Sig.file:
                finishFile()
                let fh = try source.bytes(at: pos, count: 16)
                var rec = FileRecord()
                rec.id = le32(fh, 4)
                rec.length = Int64(bitPattern: le64(fh, 8))
                pos += 16
                while true {
                    let s = le32(try source.bytes(at: pos, count: 4), 0)
                    if s == Sig.end { pos += 4; break }
                    let f = try EGGReader.skipExtra(source, at: pos)
                    try apply(field: f, to: &rec)
                    pos = f.next
                }
                current = rec
            case Sig.block:
                let b = try source.bytes(at: pos, count: 18)
                var blk = Block(method: b[4], size: Int64(le32(b, 6)), compressedSize: Int64(le32(b, 10)),
                                crc: le32(b, 14), dataOffset: 0)
                pos += 18
                while true {
                    let s = le32(try source.bytes(at: pos, count: 4), 0)
                    if s == Sig.end { pos += 4; break }
                    pos = try EGGReader.skipExtra(source, at: pos).next
                }
                blk.dataOffset = pos
                pos += blk.compressedSize
                if isSolid {
                    solidBlocks.append(blk)
                } else if current != nil {
                    current!.blocks.append(blk)
                } else if let last = files.indices.last {
                    files[last].blocks.append(blk)
                }
            case Sig.end:
                pos += 4
                // end of archive: optional trailing global comment, then another EOFARC
            case Sig.comment:
                let f = try EGGReader.skipExtra(source, at: pos)
                comment = TextDecoding.decode(f.body, codePage: f.flags & 0x08 != 0 ? 949 : 65001)
                pos = f.next
            case Sig.dummy, Sig.skip, Sig.split, Sig.globalEncrypt:
                pos = try EGGReader.skipExtra(source, at: pos).next
            default:
                if files.isEmpty && current == nil { throw ArchiveError.corrupt(String(format: "EGG signature 0x%08X", sig)) }
                pos = source.size // stop at unknown trailing data
            }
        }
        finishFile()
    }

    private func apply(field f: (sig: UInt32, flags: UInt8, body: [UInt8], next: Int64), to rec: inout FileRecord) throws {
        var c = ByteCursor(f.body)
        switch f.sig {
        case Sig.filename:
            if f.flags & 0x04 != 0 { throw ArchiveError(.unsupportedEncryption, "encrypted EGG file names") }
            if f.flags & 0x08 != 0 {
                rec.nameIsUTF8 = false
                rec.locale = Int(try c.u16())
            }
            if f.flags & 0x10 != 0 { rec.parentID = try c.u32() }
            rec.rawName = try c.take(c.remaining)
        case Sig.windows:
            rec.mtime = DOSDateTime.fromFileTime(try c.u64())
            rec.windowsAttributes = try c.u8()
        case Sig.posix:
            rec.posixMode = try c.u32()
            try c.skip(8)
            let t = try c.u64()
            if rec.mtime == nil { rec.mtime = Date(timeIntervalSince1970: TimeInterval(t)) }
        case Sig.comment:
            rec.comment = TextDecoding.decode(f.body, codePage: f.flags & 0x08 != 0 ? 949 : 65001)
        case Sig.encrypt:
            let method = try c.u8()
            rec.encryption = Encryption(method: method, data: try c.take(c.remaining))
        default:
            break
        }
    }

    private func decodeNames(_ requested: Int) throws {
        var cp = requested
        if cp == 0 {
            let legacy = files.filter { !$0.nameIsUTF8 && $0.locale == 0 }.map { $0.rawName }
            cp = TextDecoding.detectCodePage(legacy, preferredLanguage: "ko")
        }
        codePage = cp
        // Relative paths may reference a parent directory record by id.
        var nameByID: [UInt32: String] = [:]
        func decoded(_ f: FileRecord) -> String {
            if f.nameIsUTF8 { return String(decoding: f.rawName, as: UTF8.self) }
            let page = requested != 0 ? requested : (f.locale != 0 ? f.locale : (cp == 0 ? 949 : cp))
            return TextDecoding.decode(f.rawName, codePage: page)
        }
        for f in files { nameByID[f.id] = decoded(f) }
        entries = files.enumerated().map { i, f in
            var name = decoded(f)
            var parent = f.parentID
            var guardCount = 0
            while let p = parent, let pn = nameByID[p], guardCount < 64 {
                name = pn + "/" + name
                parent = files.first { $0.id == p }?.parentID
                guardCount += 1
            }
            let attr = f.windowsAttributes ?? 0
            var isDir = (attr & 0x80) != 0 || name.hasSuffix("/") || name.hasSuffix("\\")
            if let m = f.posixMode, m & 0o170000 == 0o040000 { isDir = true }
            var e = ArchiveEntry(index: i, path: normalizeArchivePath(name), isDirectory: isDir,
                                 size: isDir ? 0 : f.length,
                                 compressedSize: isSolid ? -1 : f.blocks.reduce(0) { $0 + $1.compressedSize })
            e.rawName = f.rawName
            e.modified = f.mtime
            e.isEncrypted = f.encryption != nil
            e.crc32 = f.blocks.count == 1 ? f.blocks[0].crc : nil
            e.comment = f.comment
            let method = (isSolid ? solidBlocks.first : f.blocks.first)?.method
            e.method = method.map { EGGReader.methodName($0) } ?? (isDir ? "" : "Store")
            if let enc = f.encryption { e.method += " " + EGGReader.encryptionName(enc.method) }
            if let m = f.posixMode {
                e.posixPermissions = UInt16(truncatingIfNeeded: m & 0o7777)
                if m & 0o170000 == 0o120000 { e.isSymlink = true }
            }
            return e
        }
    }

    public func setCodePage(_ codePage: Int) throws { try decodeNames(codePage) }

    static func methodName(_ m: UInt8) -> String {
        ["Store", "Deflate", "BZip2", "AZO", "LZMA"][safe: Int(m)] ?? "Method \(m)"
    }

    static func encryptionName(_ m: UInt8) -> String {
        switch m {
        case 0: return "ZipCrypto"
        case 1: return "AES-128"
        case 2: return "AES-256"
        case 5: return "LEA-128"
        case 6: return "LEA-256"
        default: return "Encryption \(m)"
        }
    }

    // MARK: content

    private func decoder(for block: Block, input: ReadStream) throws -> ReadStream {
        switch block.method {
        case 0: return input
        case 1: return LimitedOutputStream(InflateStream(input), limit: block.size)
        case 2: return LimitedOutputStream(BZip2DecodeStream(input), limit: block.size)
        case 4:
            let hdr = try input.readExactly(4)
            let props = try input.readExactly(Int(le16(hdr, 2)))
            return try LZMADecodeStream(input, properties: props, uncompressedSize: block.size)
        case 3: throw ArchiveError(.unsupportedMethod, "AZO (proprietary EGG compression)")
        default: throw ArchiveError(.unsupportedMethod, "EGG method \(block.method)")
        }
    }

    /// Stream of decrypted compressed bytes for a block.
    private func blockInput(_ block: Block, cipher: CipherBox?) -> ReadStream {
        let raw = source.stream(from: block.dataOffset, length: block.compressedSize)
        guard let c = cipher else { return raw }
        return CipherReadStream(raw, cipher: c)
    }

    private func cipherState(for rec: FileRecord, password: String?) throws -> CipherBox? {
        guard let enc = rec.encryption else { return nil }
        guard let pw = password else { throw ArchiveError(.passwordRequired) }
        switch enc.method {
        case 0:
            guard enc.data.count >= 16 else { throw ArchiveError.corrupt("EGG ZipCrypto header") }
            let verify = Array(enc.data[0..<12])
            let crc = le32(enc.data, 12)
            var candidates: [[UInt8]] = [Array(pw.utf8)]
            if let k = TextDecoding.encode(pw, codePage: 949), k != candidates[0] { candidates.append(k) }
            for bytes in candidates {
                var keys = ZipCryptoKeys(password: bytes)
                var last: UInt8 = 0
                for b in verify { last = keys.decrypt(b) }
                if last == UInt8(crc >> 24) { return CipherBox(.zipCrypto(keys)) }
            }
            throw ArchiveError(.wrongPassword)
        case 1, 2:
            let strength = enc.method == 1 ? 1 : 3
            let saltLen = WinZipAES.saltLength(strength: strength)
            guard enc.data.count >= saltLen + 2 else { throw ArchiveError.corrupt("EGG AES header") }
            let salt = Array(enc.data[0..<saltLen])
            let verifier = Array(enc.data[saltLen..<saltLen + 2])
            let (key, _, check) = WinZipAES.deriveKeys(password: Array(pw.utf8), salt: salt,
                                                       keyLength: WinZipAES.keyLength(strength: strength))
            if check != verifier { throw ArchiveError(.wrongPassword) }
            return CipherBox(.aes(AESCTRLittleEndian(key: key)))
        case 5, 6:
            // LEA uses the same framing as AES: salt, 2-byte verifier, CTR keystream, 10-byte tag.
            let strength = enc.method == 5 ? 1 : 3
            let saltLen = WinZipAES.saltLength(strength: strength)
            guard enc.data.count >= saltLen + 2 else { throw ArchiveError.corrupt("EGG LEA header") }
            let salt = Array(enc.data[0..<saltLen])
            let verifier = Array(enc.data[saltLen..<saltLen + 2])
            let (key, _, check) = WinZipAES.deriveKeys(password: Array(pw.utf8), salt: salt,
                                                       keyLength: WinZipAES.keyLength(strength: strength))
            if check != verifier { throw ArchiveError(.wrongPassword) }
            let lea = LEA(key: key)
            return CipherBox(.block(BlockCTRLittleEndian { lea.encryptBlock($0, $1) }))
        default:
            throw ArchiveError(.unsupportedEncryption, EGGReader.encryptionName(enc.method))
        }
    }

    public func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream {
        let rec = files[entry.index]
        if entry.isDirectory || rec.length == 0 { return MemoryReadStream([]) }

        if isSolid {
            // Solid archives: one continuous stream; encryption (if any) uses the first file's header.
            let offset = files[0..<entry.index].reduce(Int64(0)) { $0 + ($1.length > 0 ? $1.length : 0) }
            if solidStream == nil || solidPos > offset {
                let cipher = try cipherState(for: files.first { $0.encryption != nil } ?? rec, password: password)
                var parts: [ReadStream] = []
                for b in solidBlocks {
                    let input = blockInput(b, cipher: cipher)
                    parts.append(CRCCheckingStream(try decoder(for: b, input: input), expectedCRC: b.crc, expectedSize: b.size))
                }
                solidStream = ConcatReadStream(parts)
                solidPos = 0
            }
            let s = solidStream!
            solidPos += try s.skip(offset - solidPos)
            if solidPos < offset { throw ArchiveError(.truncated) }
            solidPos += rec.length
            return LimitedReadStream(s, count: rec.length)
        }

        let cipher = try cipherState(for: rec, password: password)
        var parts: [ReadStream] = []
        for b in rec.blocks {
            let input = blockInput(b, cipher: cipher)
            parts.append(CRCCheckingStream(try decoder(for: b, input: input), expectedCRC: b.crc, expectedSize: b.size))
        }
        let stream = LimitedOutputStream(ConcatReadStream(parts), limit: rec.length)
        return rec.encryption != nil ? PasswordErrorMapping(stream) {} : stream
    }
}

enum CipherState {
    case zipCrypto(ZipCryptoKeys)
    case aes(AESCTRLittleEndian)
    case block(BlockCTRLittleEndian)
}

/// Cipher state shared by consecutive blocks of one entry.
final class CipherBox {
    var state: CipherState
    init(_ state: CipherState) { self.state = state }
}

/// Decrypts a stream with a running cipher state.
final class CipherReadStream: ReadStream {
    private let base: ReadStream
    private let box: CipherBox

    init(_ base: ReadStream, cipher: CipherBox) {
        self.base = base
        self.box = cipher
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = try base.read(into: buffer)
        guard n > 0 else { return 0 }
        let p = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        switch box.state {
        case .zipCrypto(var keys):
            for i in 0..<n { p[i] = keys.decrypt(p[i]) }
            box.state = .zipCrypto(keys)
        case .aes(var ctr):
            ctr.apply(p, n)
            box.state = .aes(ctr)
        case .block(var ctr):
            ctr.apply(p, n)
            box.state = .block(ctr)
        }
        return n
    }
}
