// SPDX-License-Identifier: MIT
// BinzipEngine - ZIP writer: Deflate/Store, ZIP64, UTF-8 names, Unix permissions and
// timestamps, ZipCrypto or WinZip AES-256, and WinZip-style split volumes (.z01 ... .zip).

import Foundation

public struct ZipWriteOptions {
    public enum Encryption { case aes256, aes128, zipCrypto }

    public var level: Int = 6            // 0 = store
    public var password: String?
    public var encryption: Encryption = .aes256
    public var splitSize: Int64 = 0
    public var comment: String?

    public init() {}
}

public final class ZipWriter {
    private struct CDRecord {
        var name: [UInt8]
        var flags: UInt16
        var method: UInt16
        var dosTime: UInt16
        var dosDate: UInt16
        var crc: UInt32
        var compressedSize: Int64
        var size: Int64
        var disk: Int
        var offset: Int64
        var externalAttributes: UInt32
        var mtime: Date
        var aesStrength: Int
        var actualMethod: UInt16
        var comment: [UInt8]
    }

    private let out: VolumeWriter
    private let options: ZipWriteOptions
    private var records: [CDRecord] = []
    private var names = Set<String>()
    var preservedComment: [UInt8]?
    private var previousTimestamp: (value: Date, dos: (time: UInt16, date: UInt16))?

    public init(url: URL, options: ZipWriteOptions = ZipWriteOptions()) throws {
        self.options = options
        out = try VolumeWriter(url: url, splitSize: options.splitSize, naming: .zipSpanned)
        if out.isSplit { try out.write([0x50, 0x4B, 0x07, 0x08]) } // spanning signature
    }

    public func abort() { out.abort() }

    // MARK: adding entries

    public func addDirectory(path: String, modified: Date = Date(), permissions: UInt16 = 0o755) throws {
        var p = normalizeArchivePath(path)
        if p.isEmpty { return }
        p += "/"
        try writeEntry(path: p, size: 0, modified: modified, mode: 0o040000 | UInt32(permissions), isDir: true,
                       content: nil, progress: nil)
    }

    public func addSymlink(path: String, target: String, modified: Date = Date()) throws {
        let data = Array(target.utf8)
        try writeEntry(path: normalizeArchivePath(path), size: Int64(data.count), modified: modified, mode: 0o120777,
                       isDir: false, content: { MemoryReadStream(data) }, progress: nil, forceStore: true)
    }

    /// Adds a file from disk.
    public func addFile(at url: URL, path: String, progress: ((Int) throws -> Void)? = nil) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = attrs[.modificationDate] as? Date ?? Date()
        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
        try writeEntry(path: normalizeArchivePath(path), size: size, modified: mtime, mode: 0o100000 | UInt32(perms),
                       isDir: false, content: { try FileSource(url: url).stream(from: 0) }, progress: progress)
    }

    /// Adds data from a re-openable stream (used when rewriting archives).
    public func addStream(path: String, size: Int64, modified: Date, permissions: UInt16 = 0o644,
                          open: @escaping () throws -> ReadStream, progress: ((Int) throws -> Void)? = nil) throws {
        try writeEntry(path: normalizeArchivePath(path), size: size, modified: modified, mode: 0o100000 | UInt32(permissions),
                       isDir: false, content: open, progress: progress)
    }

    // Only the owner emits entries and invokes callbacks. Bound the amount
    // of file data in flight and drain before each normal streaming entry.
    private struct PreparedFile {
        let source: SourceItem
        let payload: [UInt8]?
        let crc: UInt32
        var rawBlock: [UInt8]? = nil
        var last = true
    }

    private static func prepare(_ item: SourceItem, level: Int) throws -> PreparedFile {
        let source = try FileSource(url: item.url)
        guard source.size == item.size else {
            // Refresh the metadata on the streaming path for changed files.
            return PreparedFile(source: item, payload: nil, crc: 0)
        }
        let raw = try source.bytes(at: 0, count: Int(source.size))
        let crc = CRC32.checksum(raw)
        let packed = level == 0 || raw.count <= 4 ? raw : try Deflate.compress(raw, level: level)
        return PreparedFile(source: item, payload: packed.count < raw.count ? packed : raw, crc: crc)
    }

    func addSources(_ items: [SourceItem], callbacks: JobCallbacks,
                    progress: @escaping (String) -> (Int) throws -> Void) throws {
        let level = min(9, max(0, options.level))
        let batch = items.count > 1 && !out.isSplit && (options.password ?? "").isEmpty
        var parts: [(raw: [UInt8], packed: [UInt8], crc: UInt32)] = []
        func commit(_ file: PreparedFile) throws {
            let item = file.source
            if item.isDirectory {
                try addDirectory(path: item.archivePath, modified: item.modified, permissions: item.permissions)
                return
            }
            guard let bytes = file.payload else {
                let report = progress(item.archivePath)
                try report(0)
                try addFile(at: item.url, path: item.archivePath, progress: report)
                return
            }
            if let raw = file.rawBlock {
                parts.append((raw, bytes, file.crc))
                if !file.last { return }
            }
            let report = progress(item.archivePath)
            try report(0)
            let store = parts.isEmpty ? Int64(bytes.count) == item.size
                : parts.reduce(0) { $0 + $1.packed.count } >= Int(item.size)
            try writeEntry(path: normalizeArchivePath(item.archivePath), size: item.size, modified: item.modified,
                           mode: 0o100000 | UInt32(item.permissions), isDir: false, content: nil, progress: nil,
                           forceStore: store, copy: { sink in
                               if parts.isEmpty {
                                   try sink.write(bytes)
                                   try report(Int(item.size))
                                   return file.crc
                               }
                               var crc: UInt32 = 0
                               for part in parts {
                                   try sink.write(store ? part.raw : part.packed)
                                   crc = CRC32.combine(crc, part.crc, lengthB: Int64(part.raw.count))
                                   try report(part.raw.count)
                               }
                               return crc
                           })
            parts.removeAll(keepingCapacity: true)
        }
        let jobs = OrderedPipeline<PreparedFile>(maxPending: min(16, EngineThreads.count * 2), consume: commit)
        defer { jobs.close() }
        for item in items {
            if callbacks.isCancelled() { throw CancelledError() }
            if batch && item.isDirectory {
                try jobs.submit { PreparedFile(source: item, payload: nil, crc: 0) }
                continue
            }
            if batch && !item.isDirectory && !item.isSymlink && item.size >= 0 && item.size <= Int64(DeflateEncoder.unit) {
                try jobs.submit { try ZipWriter.prepare(item, level: level) }
                continue
            }
            // Keep 512 KiB blocks from adjacent files in the same queue. Bound
            // the completed parts retained for a possible Store fallback.
            if batch && !jobs.isInline && !item.isSymlink && level > 0
                && item.size > Int64(DeflateEncoder.unit) && item.size <= (8 << 20) {
                let source = try FileSource(url: item.url)
                if source.size == item.size {
                    var history = [[UInt8]]()
                    for offset in stride(from: 0, to: Int(item.size), by: DeflateEncoder.unit) {
                        if callbacks.isCancelled() { throw CancelledError() }
                        let count = min(DeflateEncoder.unit, Int(item.size) - offset)
                        let raw = try source.bytes(at: Int64(offset), count: count)
                        let last = offset + count == Int(item.size)
                        let block = BlockEncoder.Block(bytes: raw, history: history, last: last)
                        if !last { history = [Array(raw.suffix(32768))] }
                        try jobs.submit {
                            PreparedFile(source: item, payload: DeflateEncoder.encode(block, level: level),
                                         crc: CRC32.checksum(raw), rawBlock: raw, last: last)
                        }
                    }
                    continue
                }
            }
            try jobs.drain()
            if item.isDirectory {
                try addDirectory(path: item.archivePath, modified: item.modified, permissions: item.permissions)
            } else if item.isSymlink {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: item.url.path)
                try addSymlink(path: item.archivePath, target: target, modified: item.modified)
            } else {
                try commit(PreparedFile(source: item, payload: nil, crc: 0))
            }
        }
        try jobs.drain()
    }

    /// Keep Unix modes and comments when rewriting a Mac ZIP, even on Windows.
    func addExisting(_ entry: ArchiveEntry, from archive: Archive, progress: @escaping (Int) throws -> Void) throws {
        let dir = entry.isDirectory
        let type: UInt32 = dir ? 0o040000 : entry.isSymlink ? 0o120000 : 0o100000
        let perms = entry.posixPermissions ?? (dir ? 0o755 : entry.isSymlink ? 0o777 : 0o644)
        var copy: ((WriteStream) throws -> UInt32)?
        if options.level == 6, (options.password ?? "").isEmpty,
           let zip = archive.reader as? ZipReader, zip.canCopyDeflate(entry) {
            copy = { try zip.copyDeflate(entry, to: $0, progress: progress) }
        }
        let name = normalizeArchivePath(entry.path)
        guard !name.isEmpty else { return }
        let open: () throws -> ReadStream = { try archive.reader.openEntry(entry, password: archive.password) }
        try writeEntry(path: dir ? name + "/" : name, size: dir ? 0 : entry.size,
                       modified: entry.modified ?? Date(), mode: type | UInt32(perms & 0o7777), isDir: dir,
                       content: dir || copy != nil ? nil : open,
                       progress: progress, forceStore: entry.isSymlink, copy: copy,
                       comment: entry.comment, preserveMode: entry.posixPermissions != nil)
    }

    private func writeEntry(path: String, size: Int64, modified: Date, mode: UInt32, isDir: Bool,
                            content: (() throws -> ReadStream)?, progress: ((Int) throws -> Void)?,
                            forceStore: Bool = false, copy: ((WriteStream) throws -> UInt32)? = nil,
                            comment: String? = nil, preserveMode: Bool = false) throws {
        guard !path.isEmpty, !names.contains(path) else { return }
        names.insert(path)

        let name = Array(path.utf8)
        let entryComment = Array((comment ?? "").utf8)
        guard name.count <= 0xFFFF, entryComment.count <= 0xFFFF else {
            throw ArchiveError(.invalidArgument, "ZIP name or entry comment exceeds 65535 bytes")
        }
        let ascii = name.allSatisfy { $0 < 0x80 } && entryComment.allSatisfy { $0 < 0x80 }
        let utf8Flag: UInt16 = ascii ? 0 : 0x0800
        let encrypted = !isDir && options.password != nil && !(options.password ?? "").isEmpty
        let useAES = encrypted && options.encryption != .zipCrypto
        let aesStrength = useAES ? (options.encryption == .aes128 ? 1 : 3) : 0
        var method: UInt16 = (isDir || options.level == 0 || forceStore || size == 0) ? 0 : 8
        let zip64 = size >= 0xFFFF_0000 || out.totalWritten >= 0xFFFF_0000
        let dosTime: UInt16, dosDate: UInt16
        if let last = previousTimestamp, last.value == modified {
            (dosTime, dosDate) = last.dos
        } else {
            let stamp = DOSDateTime.encode(modified)
            (dosTime, dosDate) = stamp
            previousTimestamp = (modified, stamp)
        }

        var flags = utf8Flag
        if encrypted { flags |= 1 }
        if encrypted && !useAES { flags |= 0x08 } // ZipCrypto: check byte from DOS time, sizes in descriptor

        func localExtra() -> [UInt8] {
            var e: [UInt8] = []
            if zip64 {
                e.appendLE16(0x0001); e.appendLE16(16); e.appendLE64(0); e.appendLE64(0)
            }
            if useAES {
                e.appendLE16(0x9901); e.appendLE16(7); e.appendLE16(1); e += [0x41, 0x45]; e.append(UInt8(aesStrength)); e.appendLE16(method)
            }
            e.appendLE16(0x5455); e.appendLE16(5); e.append(1); e.appendLE32(UInt32(truncatingIfNeeded: Int64(modified.timeIntervalSince1970)))
            return e
        }

        // Decide the method for a small entry before writing its header. Reading
        // through EOF preserves CRC verification when the input is another archive.
        var prepared: (data: [UInt8], size: Int64, crc: UInt32)?
        if method == 8, !encrypted, !out.isSplit, let open = content,
           size > 0, size <= Int64(DeflateEncoder.unit) {
            let input = try open()
            let raw = try input.readUpTo(Int(size))
            // A file that grew must be reopened on the normal streaming path.
            if try input.readUpTo(1).isEmpty {
                try progress?(raw.count)
                let packed = raw.count <= 4 ? raw : try Deflate.compress(raw, level: options.level)
                if packed.count >= raw.count { method = 0 }
                prepared = (method == 0 ? raw : packed, Int64(raw.count), CRC32.checksum(raw))
            }
        }

        var attempt = 0
        while true {
            let extra = localExtra()
            try out.ensureContiguous(30 + name.count + extra.count)
            let headerDisk = out.disk
            let headerOffset = out.position
            var header: [UInt8] = []
            header.appendLE32(0x0403_4B50)
            header.appendLE16(useAES ? 51 : (zip64 ? 45 : 20))
            header.appendLE16(flags)
            header.appendLE16(useAES ? 99 : method)
            header.appendLE16(dosTime)
            header.appendLE16(dosDate)
            header.appendLE32(0)
            header.appendLE32(zip64 ? 0xFFFF_FFFF : 0)
            header.appendLE32(zip64 ? 0xFFFF_FFFF : 0)
            header.appendLE16(UInt16(name.count))
            header.appendLE16(UInt16(extra.count))
            header += name
            header += extra
            try out.write(header)

            // pipeline: source -> CRC -> compressor -> encryptor -> counter -> output
            let counter = CountingWriteStream(out)
            var aesEnc: WinZipAESEncryptStream?
            var sink: WriteStream = counter
            if encrypted {
                if useAES {
                    aesEnc = try WinZipAESEncryptStream(counter, password: Array(options.password!.utf8), strength: aesStrength)
                    sink = aesEnc!
                } else {
                    sink = try ZipCryptoEncryptStream(counter, password: Array(options.password!.utf8), checkByte: UInt8(dosTime >> 8))
                }
            }
            var deflater: DeflateWriteStream?
            if method == 8 && prepared == nil && copy == nil {
                deflater = DeflateWriteStream(level: options.level, output: sink)
                sink = deflater!
            }
            var crc = CRC32()
            var total: Int64 = 0
            var copiedCRC: UInt32?
            if let copy {
                copiedCRC = try copy(sink)
                total = size
            } else if let prepared {
                try sink.write(prepared.data)
                total = prepared.size
            } else if let open = content {
                let input = try open()
                try input.copy(to: ClosureWriteStream { buf in
                    crc.update(buf)
                    total += Int64(buf.count)
                    try sink.write(buf)
                }, progress: attempt == 0 ? progress : nil)
            }
            try deflater?.finish()
            try aesEnc?.finish()
            let compressed = counter.count

            // Incompressible data: rewrite stored (only possible when nothing spilled into another volume).
            if copy == nil && method == 8 && compressed >= total && attempt == 0 && out.disk == headerDisk && !out.isSplit {
                try out.truncate(toOffset: headerOffset)
                method = 0
                attempt = 1
                continue
            }

            let crcValue = copiedCRC ?? prepared?.crc ?? crc.value
            if (flags & 0x08) != 0 {
                var dd: [UInt8] = []
                dd.appendLE32(0x0807_4B50)
                dd.appendLE32(crcValue)
                if zip64 { dd.appendLE64(UInt64(compressed)); dd.appendLE64(UInt64(total)) }
                else { dd.appendLE32(UInt32(compressed)); dd.appendLE32(UInt32(total)) }
                try out.write(dd)
            } else {
                // patch CRC and sizes in the local header
                var p: [UInt8] = []
                p.appendLE32(crcValue)
                p.appendLE32(zip64 ? 0xFFFF_FFFF : UInt32(compressed))
                p.appendLE32(zip64 ? 0xFFFF_FFFF : UInt32(total))
                try out.patch(disk: headerDisk, offset: headerOffset + 14, bytes: p)
                if zip64 {
                    var z: [UInt8] = []
                    z.appendLE64(UInt64(total)); z.appendLE64(UInt64(compressed))
                    try out.patch(disk: headerDisk, offset: headerOffset + 30 + Int64(name.count) + 4, bytes: z)
                }
            }

            #if os(Windows)
            let ext: UInt32 = preserveMode ? (mode << 16) | (isDir ? 0x10 : 0) : (isDir ? 0x10 : 0x20)
            #else
            let ext: UInt32 = (mode << 16) | (isDir ? 0x10 : 0)
            #endif
            records.append(CDRecord(name: name, flags: flags, method: useAES ? 99 : method, dosTime: dosTime, dosDate: dosDate,
                                    crc: crcValue, compressedSize: compressed, size: total, disk: headerDisk,
                                    offset: headerOffset, externalAttributes: ext, mtime: modified,
                                    aesStrength: aesStrength, actualMethod: method, comment: entryComment))
            return
        }
    }

    // MARK: central directory

    public func finish() throws {
        let cdDisk = out.disk
        let cdOffset = out.position
        let cdStartTotal = out.totalWritten
        var needZip64 = records.count >= 0xFFFF
        for r in records {
            var extra: [UInt8] = []
            var z64: [UInt8] = []
            if r.size >= 0xFFFF_FFFF { z64.appendLE64(UInt64(r.size)) }
            if r.compressedSize >= 0xFFFF_FFFF { z64.appendLE64(UInt64(r.compressedSize)) }
            if r.offset >= 0xFFFF_FFFF { z64.appendLE64(UInt64(r.offset)) }
            if !z64.isEmpty {
                needZip64 = true
                extra.appendLE16(0x0001); extra.appendLE16(UInt16(z64.count)); extra += z64
            }
            if r.aesStrength > 0 {
                extra.appendLE16(0x9901); extra.appendLE16(7); extra.appendLE16(1); extra += [0x41, 0x45]
                extra.append(UInt8(r.aesStrength)); extra.appendLE16(r.actualMethod)
            }
            extra.appendLE16(0x5455); extra.appendLE16(5); extra.append(1)
            extra.appendLE32(UInt32(truncatingIfNeeded: Int64(r.mtime.timeIntervalSince1970)))

            var h: [UInt8] = []
            h.appendLE32(0x0201_4B50)
            // macOS UnZip 6 recodes FAT names as OEM even with bit 11 set.
            // Keep Unix modes and tag UTF-8 Windows entries as Windows NTFS.
            let windowsVersion: UInt16 = r.flags & 0x0800 != 0 ? 0x0A3F : 0x003F
            h.appendLE16(r.externalAttributes >> 16 != 0 ? 0x033F : windowsVersion)
            h.appendLE16(r.aesStrength > 0 ? 51 : (z64.isEmpty ? 20 : 45))
            h.appendLE16(r.flags)
            h.appendLE16(r.method)
            h.appendLE16(r.dosTime)
            h.appendLE16(r.dosDate)
            h.appendLE32(r.crc)
            h.appendLE32(r.compressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(r.compressedSize))
            h.appendLE32(r.size >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(r.size))
            h.appendLE16(UInt16(r.name.count))
            h.appendLE16(UInt16(extra.count))
            h.appendLE16(UInt16(r.comment.count))
            h.appendLE16(UInt16(min(r.disk, 0xFFFF)))
            h.appendLE16(0)
            h.appendLE32(r.externalAttributes)
            h.appendLE32(r.offset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(r.offset))
            h += r.name
            h += extra
            h += r.comment
            try out.write(h)
        }
        let cdSize = out.totalWritten - cdStartTotal
        var comment = options.comment.map { Array($0.utf8) } ?? preservedComment ?? []
        if comment.count > 0xFFFF {
            var end = 0xFFFF
            while comment[end] & 0xC0 == 0x80 { end -= 1 }
            comment.removeSubrange(end...)
        }
        if cdOffset >= 0xFFFF_FFFF || cdSize >= 0xFFFF_FFFF { needZip64 = true }

        if needZip64 {
            try out.ensureContiguous(56 + 20 + 22 + comment.count)
            let z64Disk = out.disk
            let z64Offset = out.position
            var z: [UInt8] = []
            z.appendLE32(0x0606_4B50)
            z.appendLE64(44)
            z.appendLE16(45); z.appendLE16(45)
            z.appendLE32(UInt32(out.disk)); z.appendLE32(UInt32(cdDisk))
            z.appendLE64(UInt64(records.filter { $0.disk == out.disk }.count))
            z.appendLE64(UInt64(records.count))
            z.appendLE64(UInt64(cdSize))
            z.appendLE64(UInt64(cdOffset))
            z.appendLE32(0x0706_4B50)
            z.appendLE32(UInt32(z64Disk))
            z.appendLE64(UInt64(z64Offset))
            z.appendLE32(UInt32(out.disk + 1))
            try out.write(z)
        } else {
            try out.ensureContiguous(22 + comment.count)
        }
        var e: [UInt8] = []
        e.appendLE32(0x0605_4B50)
        e.appendLE16(UInt16(min(out.disk, 0xFFFF)))
        e.appendLE16(UInt16(min(cdDisk, 0xFFFF)))
        let onDisk = records.filter { $0.disk == cdDisk }.count
        e.appendLE16(UInt16(min(out.isSplit ? onDisk : records.count, 0xFFFF)))
        e.appendLE16(UInt16(min(records.count, 0xFFFF)))
        e.appendLE32(cdSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdSize))
        e.appendLE32(cdOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdOffset))
        e.appendLE16(UInt16(comment.count))
        e += comment
        try out.write(e)
        try out.finish()
    }

    public var volumeURLs: [URL] { out.volumeURLs }
}
