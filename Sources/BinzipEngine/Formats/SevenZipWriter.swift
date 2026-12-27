// SPDX-License-Identifier: MIT
// BinzipEngine - 7z writer written from the published 7z format description: LZMA2 (or Copy)
// folders, solid or one folder per file, per-file CRCs, mtimes, Windows attributes with the
// Unix mode extension, empty files and folders, AES-256 encryption and encrypted headers.

import Foundation

public struct SevenZipWriteOptions {
    public var level = 6                 // 0 = store (Copy coder)
    public var solid = true
    public var password: String?
    /// Also encrypts the file list (names, sizes, times). Needs a password.
    public var encryptHeaders = false
    public var splitSize: Int64 = 0
    /// Total input size, when known: small inputs then get a smaller dictionary.
    public var expectedSize: Int64 = -1
    public init() {}
}

/// 7z AES-256 key derivation: SHA-256 over 2^power rounds of salt + UTF-16LE password + round counter.
enum SevenZipAES {
    static let methodID: [UInt8] = [0x06, 0xF1, 0x07, 0x01]
    static let cyclesPower = 19

    static func deriveKey(password: String, salt: [UInt8], power: Int) -> [UInt8] {
        var pw: [UInt8] = []
        for u in password.utf16 { pw.append(UInt8(u & 0xFF)); pw.append(UInt8(u >> 8)) }
        if power == 0x3F {
            var key = Array((salt + pw).prefix(32))
            key += [UInt8](repeating: 0, count: 32 - key.count)
            return key
        }
        // Hash the rounds in large batches.
        var sha = SHA256()
        let unit = salt + pw + [UInt8](repeating: 0, count: 8)
        let rounds = UInt64(1) << UInt64(power)
        let batch = Int(min(rounds, 4096))
        var buffer = [UInt8](repeating: 0, count: unit.count * batch)
        for r in 0..<batch { for k in 0..<unit.count { buffer[r * unit.count + k] = unit[k] } }
        let counterAt = salt.count + pw.count
        var i: UInt64 = 0
        buffer.withUnsafeMutableBytes { buf in
            while i < rounds {
                let n = Int(min(UInt64(batch), rounds - i))
                for r in 0..<n {
                    var v = i + UInt64(r)
                    let base = r * unit.count + counterAt
                    for k in 0..<8 { buf[base + k] = UInt8(truncatingIfNeeded: v); v >>= 8 }
                }
                sha.update(UnsafeRawBufferPointer(rebasing: buf[0..<(n * unit.count)]))
                i += UInt64(n)
            }
        }
        return sha.finalize()
    }

    /// Coder properties: cycles power, then a 16 byte IV (no salt).
    static func properties(iv: [UInt8]) -> [UInt8] {
        [UInt8(0x40 | cyclesPower), UInt8(iv.count - 1)] + iv
    }
}

/// AES-256-CBC with zero padding of the last block, as 7z's AES coder expects.
final class AESCBCEncryptStream: WriteStream {
    private let base: WriteStream
    private let aes: AES
    private var iv: [UInt8]
    private var pending: [UInt8] = []

    init(_ base: WriteStream, key: [UInt8], iv: [UInt8]) {
        self.base = base
        aes = AES(key: key)
        self.iv = iv
    }

    private func encrypt(_ data: [UInt8]) throws {
        var out = [UInt8](repeating: 0, count: data.count)
        var block = [UInt8](repeating: 0, count: 16)
        for off in stride(from: 0, to: data.count, by: 16) {
            for k in 0..<16 { block[k] = data[off + k] ^ iv[k] }
            out.withUnsafeMutableBufferPointer { o in
                block.withUnsafeBufferPointer { aes.encryptBlock($0.baseAddress!, o.baseAddress! + off) }
            }
            for k in 0..<16 { iv[k] = out[off + k] }
        }
        try base.write(out)
    }

    func write(_ buffer: UnsafeRawBufferPointer) throws {
        pending.append(contentsOf: buffer)
        let full = pending.count - pending.count % 16
        guard full >= 4096 else { return }
        try encrypt(Array(pending[0..<full]))
        pending.removeFirst(full)
    }

    func finish() throws {
        while pending.count % 16 != 0 { pending.append(0) }
        if !pending.isEmpty { try encrypt(pending) }
        pending = []
    }
}

public final class SevenZipWriter {
    private struct FileRecord {
        var name: String
        var hasStream: Bool
        var isDir: Bool
        var mtime: Date
        var attributes: UInt32
    }

    private struct FolderRecord {
        var packSize: Int64 = 0
        var unpackSize: Int64 = 0
        var coderSize: Int64 = 0         // LZMA2 output = AES input, when encrypted
        var lzma2Property: UInt8?        // nil = Copy
        var aesProperties: [UInt8]?
        var sizes: [Int64] = []
        var crcs: [UInt32] = []
    }

    /// An open folder: data -> [LZMA2] -> [AES] -> archive.
    private final class OpenFolder {
        let packCounter: CountingWriteStream
        let coderCounter: CountingWriteStream
        let aes: AESCBCEncryptStream?
        let lzma: LZMA2EncodeStream?
        let input: WriteStream
        var record = FolderRecord()

        init(output: WriteStream, level: Int, expectedSize: Int64, key: [UInt8]?) {
            packCounter = CountingWriteStream(output)
            var encrypted: WriteStream = packCounter
            if let k = key {
                let iv = (0..<16).map { _ in UInt8.random(in: 0...255) }
                let a = AESCBCEncryptStream(packCounter, key: k, iv: iv)
                aes = a
                encrypted = a
                record.aesProperties = SevenZipAES.properties(iv: iv)
            } else {
                aes = nil
            }
            coderCounter = CountingWriteStream(encrypted)
            if level > 0 {
                var o = LZMAEncoderOptions(level: level)
                o.fit(inputSize: expectedSize)
                let l = LZMA2EncodeStream(coderCounter, options: o)
                lzma = l
                input = l
                record.lzma2Property = l.dictionaryProperty
            } else {
                lzma = nil
                input = coderCounter
            }
        }

        func close() throws -> FolderRecord {
            try lzma?.finish()
            try aes?.finish()
            record.packSize = packCounter.count
            record.coderSize = coderCounter.count
            return record
        }
    }

    private let options: SevenZipWriteOptions
    private let out: VolumeWriter
    private let key: [UInt8]?
    private var files: [FileRecord] = []
    private var names = Set<String>()
    private var folders: [FolderRecord] = []
    private var current: OpenFolder?
    private var finished = false

    public init(url: URL, options: SevenZipWriteOptions = SevenZipWriteOptions()) throws {
        self.options = options
        if let pw = options.password, !pw.isEmpty {
            key = SevenZipAES.deriveKey(password: pw, salt: [], power: SevenZipAES.cyclesPower)
        } else {
            key = nil
        }
        out = try VolumeWriter(url: url, splitSize: options.splitSize, naming: .numbered)
        try out.write([UInt8](repeating: 0, count: 32)) // signature header, patched in finish()
    }

    public var volumeURLs: [URL] { out.volumeURLs }

    public func abort() { out.abort() }

    // MARK: adding entries

    public func addDirectory(path: String, modified: Date = Date(), permissions: UInt16 = 0o755) throws {
        let p = normalizeArchivePath(path)
        guard !p.isEmpty, names.insert(p).inserted else { return }
        files.append(FileRecord(name: p, hasStream: false, isDir: true, mtime: modified,
                                attributes: SevenZipWriter.attributes(mode: 0o040000 | UInt32(permissions), isDir: true)))
    }

    public func addSymlink(path: String, target: String, modified: Date = Date()) throws {
        let data = Array(target.utf8)
        try add(path: path, size: Int64(data.count), modified: modified, mode: 0o120777,
                open: { MemoryReadStream(data) }, progress: nil)
    }

    /// Adds a file from disk.
    public func addFile(at url: URL, path: String, progress: ((Int) throws -> Void)? = nil) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = attrs[.modificationDate] as? Date ?? Date()
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
        try add(path: path, size: size, modified: mtime, mode: 0o100000 | UInt32(perms),
                open: { try FileSource(url: url).stream(from: 0) }, progress: progress)
    }

    /// Adds data from a re-openable stream (used when rewriting archives).
    public func addStream(path: String, size: Int64, modified: Date, permissions: UInt16 = 0o644,
                          open: @escaping () throws -> ReadStream, progress: ((Int) throws -> Void)? = nil) throws {
        try add(path: path, size: size, modified: modified, mode: 0o100000 | UInt32(permissions), open: open, progress: progress)
    }

    static func attributes(mode: UInt32, isDir: Bool) -> UInt32 {
        var a: UInt32 = isDir ? 0x10 : 0x20               // DIRECTORY / ARCHIVE
        if mode & 0o222 == 0 { a |= 0x01 }                 // READONLY
        return a | 0x8000 | (mode & 0xFFFF) << 16          // Unix extension: st_mode in the high half
    }

    private func add(path: String, size: Int64, modified: Date, mode: UInt32,
                     open: () throws -> ReadStream, progress: ((Int) throws -> Void)?) throws {
        let p = normalizeArchivePath(path)
        guard !p.isEmpty, names.insert(p).inserted else { return }
        var rec = FileRecord(name: p, hasStream: size != 0, isDir: false, mtime: modified,
                             attributes: SevenZipWriter.attributes(mode: mode, isDir: false))
        if size == 0 {
            files.append(rec)
            return
        }
        let folder: OpenFolder
        if let c = current {
            folder = c
        } else {
            let expected = options.solid && options.expectedSize >= 0 ? max(options.expectedSize, size) : size
            folder = OpenFolder(output: out, level: options.level, expectedSize: expected, key: key)
            current = folder
        }
        var crc = CRC32()
        var count: Int64 = 0
        let stream = try open()
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 16)
        defer { chunk.deallocate() }
        while true {
            let n = try stream.read(into: chunk)
            if n == 0 { break }
            let piece = UnsafeRawBufferPointer(rebasing: chunk[0..<n])
            crc.update(piece)
            try folder.input.write(piece)
            count += Int64(n)
            try progress?(n)
        }
        if count == 0 {
            // The file shrank to nothing while we read it.
            rec.hasStream = false
        } else {
            folder.record.sizes.append(count)
            folder.record.crcs.append(crc.value)
            folder.record.unpackSize += count
        }
        files.append(rec)
        if !options.solid { try closeFolder() }
    }

    private func closeFolder() throws {
        guard let c = current else { return }
        current = nil
        // Kept even without streams (a file shrank to nothing): its packed bytes are already written.
        folders.append(try c.close())
    }

    // MARK: header

    private static func number(_ v: UInt64, into h: inout [UInt8]) {
        var n = 0
        while n < 8 && v >= UInt64(1) << UInt64(7 * (n + 1)) { n += 1 }
        if n == 8 {
            h.append(0xFF)
        } else {
            h.append(UInt8(truncatingIfNeeded: 0xFF00 >> n) | UInt8(truncatingIfNeeded: v >> UInt64(8 * n)))
        }
        for i in 0..<n { h.append(UInt8(truncatingIfNeeded: v >> UInt64(8 * i))) }
    }

    private static func number(_ v: Int64, into h: inout [UInt8]) { number(UInt64(v), into: &h) }
    private static func number(_ v: Int, into h: inout [UInt8]) { number(UInt64(v), into: &h) }

    private static func bitVector(_ bits: [Bool]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
        for (i, b) in bits.enumerated() where b { out[i / 8] |= 0x80 >> UInt8(i % 8) }
        return out
    }

    private static func folderBytes(_ f: FolderRecord, into h: inout [UInt8]) {
        var coders: [[UInt8]] = []
        if let p = f.lzma2Property {
            coders.append([0x21, 0x21, 0x01, p])           // LZMA2, 1 property byte
        } else {
            coders.append([0x01, 0x00])                     // Copy
        }
        if let a = f.aesProperties {
            var c: [UInt8] = [0x24] + SevenZipAES.methodID
            number(a.count, into: &c)
            coders.append(c + a)
        }
        number(coders.count, into: &h)
        for c in coders { h += c }
        if coders.count == 2 {
            // coder 0 (decompressor) reads what coder 1 (decryptor) produces
            number(0, into: &h)
            number(1, into: &h)
        }
    }

    /// PackInfo + UnpackInfo (+ SubStreamsInfo for file data).
    private static func streamsInfo(_ folders: [FolderRecord], packPos: Int64, subStreams: Bool, folderCRC: UInt32? = nil) -> [UInt8] {
        var h: [UInt8] = [0x06]
        number(packPos, into: &h)
        number(folders.count, into: &h)
        h.append(0x09)
        for f in folders { number(f.packSize, into: &h) }
        h.append(0x00)

        h += [0x07, 0x0B]
        number(folders.count, into: &h)
        h.append(0x00)
        for f in folders { folderBytes(f, into: &h) }
        h.append(0x0C)
        for f in folders {
            number(f.unpackSize, into: &h)
            if f.aesProperties != nil { number(f.coderSize, into: &h) }
        }
        if let crc = folderCRC {
            h += [0x0A, 0x01]
            h.appendLE32(crc)
        }
        h.append(0x00)

        if subStreams {
            h.append(0x08)
            if folders.contains(where: { $0.sizes.count != 1 }) {
                h.append(0x0D)
                for f in folders { number(f.sizes.count, into: &h) }
                h.append(0x09)
                for f in folders { for s in f.sizes.dropLast() { number(s, into: &h) } }
            }
            h += [0x0A, 0x01]
            for f in folders { for c in f.crcs { h.appendLE32(c) } }
            h.append(0x00)
        }
        h.append(0x00)
        return h
    }

    private func filesInfo() -> [UInt8] {
        var h: [UInt8] = [0x05]
        SevenZipWriter.number(files.count, into: &h)
        func property(_ id: UInt8, _ body: [UInt8]) {
            h.append(id)
            SevenZipWriter.number(body.count, into: &h)
            h += body
        }
        let empty = files.map { !$0.hasStream }
        if empty.contains(true) {
            property(0x0E, SevenZipWriter.bitVector(empty))
            let emptyFiles = files.filter { !$0.hasStream }.map { !$0.isDir }
            if emptyFiles.contains(true) { property(0x0F, SevenZipWriter.bitVector(emptyFiles)) }
        }
        var names: [UInt8] = [0x00]
        for f in files {
            for u in f.name.precomposedStringWithCanonicalMapping.utf16 { names.appendLE16(u) }
            names.appendLE16(0)
        }
        property(0x11, names)
        var times: [UInt8] = [0x01, 0x00]
        for f in files { times.appendLE64(DOSDateTime.toFileTime(f.mtime)) }
        property(0x14, times)
        var attrs: [UInt8] = [0x01, 0x00]
        for f in files { attrs.appendLE32(f.attributes) }
        property(0x15, attrs)
        h.append(0x00)
        return h
    }

    /// Writes the header and the signature header and closes the output.
    @discardableResult
    public func finish() throws -> [URL] {
        guard !finished else { return out.volumeURLs }
        try closeFolder()
        let dataSize = folders.reduce(Int64(0)) { $0 + $1.packSize }

        var header: [UInt8] = [0x01]
        if !folders.isEmpty {
            header.append(0x04)
            header += SevenZipWriter.streamsInfo(folders, packPos: 0, subStreams: true)
        }
        if !files.isEmpty { header += filesInfo() }
        header.append(0x00)

        if options.encryptHeaders, key != nil {
            // Compress and encrypt the header like file data; the stored header only says where it is.
            let f = OpenFolder(output: out, level: max(1, options.level), expectedSize: Int64(header.count), key: key)
            try f.input.write(header)
            var rec = try f.close()
            rec.unpackSize = Int64(header.count)
            let crc = CRC32.checksum(header)
            header = [0x17] + SevenZipWriter.streamsInfo([rec], packPos: dataSize, subStreams: false, folderCRC: crc)
        }

        let nextOffset = out.totalWritten - 32
        try out.write(header)
        var start: [UInt8] = []
        start.appendLE64(UInt64(nextOffset))
        start.appendLE64(UInt64(header.count))
        start.appendLE32(CRC32.checksum(header))
        var sig: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04]
        sig.appendLE32(CRC32.checksum(start))
        try out.patch(disk: 0, offset: 0, bytes: sig + start)
        finished = true
        return try out.finish()
    }
}
