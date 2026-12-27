// SPDX-License-Identifier: MIT
// BinzipEngine - 7z reader written from the published 7z format description: encoded and
// encrypted headers, solid folders, coder graphs (LZMA, LZMA2, Deflate, Deflate64, BZip2,
// Copy, Delta, BCJ x86/ARM/ARM64, BCJ2, AES-256) and per-file CRC verification.

import Foundation

public final class SevenZipReader: ArchiveFormatReader {
    struct Coder {
        var id: [UInt8]
        var numIn: Int
        var numOut: Int
        var props: [UInt8]
    }

    struct Folder {
        var coders: [Coder] = []
        var bindPairs: [(inIndex: Int, outIndex: Int)] = []
        var packedStreams: [Int] = []      // folder in-stream index for each packed stream
        var unpackSizes: [Int64] = []      // per out stream
        var crc: UInt32?
        var firstPackStream = 0
        var numUnpackStreams = 1

        var totalIn: Int { coders.reduce(0) { $0 + $1.numIn } }
        var totalOut: Int { coders.reduce(0) { $0 + $1.numOut } }

        /// The out stream that is not bound to any coder input = folder output.
        var mainOutStream: Int {
            for o in 0..<totalOut where !bindPairs.contains(where: { $0.outIndex == o }) { return o }
            return 0
        }
        var unpackSize: Int64 { unpackSizes.isEmpty ? 0 : unpackSizes[mainOutStream] }
    }

    struct StreamsInfo {
        var packPos: Int64 = 0
        var packSizes: [Int64] = []
        var folders: [Folder] = []
        var subStreamSizes: [Int64] = []
        var subStreamCRCs: [UInt32?] = []
    }

    struct FileRecord {
        var name = ""
        var hasStream = true
        var isDir = false
        var isAnti = false
        var mtime: Date?
        var attributes: UInt32?
        var folder = -1
        var size: Int64 = 0
        var crc: UInt32?
    }

    public let formatName = "7Z"
    public private(set) var entries: [ArchiveEntry] = []
    public private(set) var headerEncrypted = false
    private var files: [FileRecord] = []
    private var streams = StreamsInfo()
    private let source: RandomAccessSource
    private var packStreamOffsets: [Int64] = []
    private var folderFirstFile: [Int] = []
    private var keyCache: [String: [UInt8]] = [:]

    // sequential decoding cache
    private var cachedFolder = -1
    private var cachedStream: ReadStream?
    private var cachedNextFile = 0
    private var cachedPassword: String?

    public init(source: RandomAccessSource, password: String? = nil) throws {
        self.source = source
        try parse(password: password)
    }

    public static func probe(_ head: [UInt8]) -> Bool {
        head.count >= 6 && head[0] == 0x37 && head[1] == 0x7A && head[2] == 0xBC && head[3] == 0xAF && head[4] == 0x27 && head[5] == 0x1C
    }

    public var isSolid: Bool { streams.folders.contains { $0.numUnpackStreams > 1 } }
    public var isEncrypted: Bool {
        headerEncrypted || streams.folders.contains { f in f.coders.contains { $0.id == [0x06, 0xF1, 0x07, 0x01] } }
    }

    // MARK: header parsing

    private func parse(password: String?) throws {
        let sig = try source.bytes(at: 0, count: 32)
        guard SevenZipReader.probe(sig) else { throw ArchiveError(.notArchive) }
        if CRC32.checksum(Array(sig[12..<32])) != le32(sig, 8) { throw ArchiveError(.crcMismatch, "7z start header") }
        let nextOffset = Int64(bitPattern: le64(sig, 12))
        let nextSize = Int64(bitPattern: le64(sig, 20))
        let nextCRC = le32(sig, 28)
        if nextSize == 0 { return } // empty archive
        guard nextOffset >= 0, nextSize > 0, 32 + nextOffset + nextSize <= source.size else {
            throw ArchiveError(.truncated, "7z header is beyond the end of the file (missing volumes?)")
        }
        var header = try source.bytes(at: 32 + nextOffset, count: Int(nextSize))
        if CRC32.checksum(header) != nextCRC { throw ArchiveError(.crcMismatch, "7z header") }

        var c = ByteCursor(header)
        var id = try c.u8()
        while id == 0x17 { // encoded header
            let info = try readStreamsInfo(&c)
            guard let folder = info.folders.first else { throw ArchiveError.corrupt("7z encoded header") }
            if folder.coders.contains(where: { $0.id == [0x06, 0xF1, 0x07, 0x01] }) {
                headerEncrypted = true
                if password == nil { throw ArchiveError(.passwordRequired) }
            }
            var offsets: [Int64] = []
            var pos = 32 + info.packPos
            for s in info.packSizes { offsets.append(pos); pos += s }
            do {
                let stream = try decoderStream(folder: folder, packOffsets: offsets, packSizes: info.packSizes, password: password)
                header = try stream.readExactly(Int(folder.unpackSize))
            } catch let e as ArchiveError where headerEncrypted && e.code != .passwordRequired {
                throw ArchiveError(.wrongPassword)
            }
            if let crc = folder.crc, CRC32.checksum(header) != crc {
                throw headerEncrypted ? ArchiveError(.wrongPassword) : ArchiveError(.crcMismatch, "7z encoded header")
            }
            c = ByteCursor(header)
            id = try c.u8()
        }
        guard id == 0x01 else { throw ArchiveError.corrupt("7z header id \(id)") }
        try readHeader(&c)
        buildEntries()
    }

    private static func number(_ c: inout ByteCursor) throws -> UInt64 {
        let first = try c.u8()
        var mask: UInt8 = 0x80
        var value: UInt64 = 0
        for i in 0..<8 {
            if first & mask == 0 {
                let high = UInt64(first & (mask &- 1))
                value |= high << (8 * UInt64(i))
                return value
            }
            value |= UInt64(try c.u8()) << (8 * UInt64(i))
            mask >>= 1
        }
        return value
    }

    private static func num(_ c: inout ByteCursor) throws -> Int {
        let v = try number(&c)
        guard v < 1 << 40 else { throw ArchiveError.corrupt("7z number too large") }
        return Int(v)
    }

    private static func bitVector(_ c: inout ByteCursor, _ count: Int) throws -> [Bool] {
        var out: [Bool] = []
        var byte: UInt8 = 0
        var mask: UInt8 = 0
        for _ in 0..<count {
            if mask == 0 { byte = try c.u8(); mask = 0x80 }
            out.append(byte & mask != 0)
            mask >>= 1
        }
        return out
    }

    private static func definedVector(_ c: inout ByteCursor, _ count: Int) throws -> [Bool] {
        let all = try c.u8()
        return all != 0 ? [Bool](repeating: true, count: count) : try bitVector(&c, count)
    }

    private static func digests(_ c: inout ByteCursor, _ count: Int) throws -> [UInt32?] {
        let defined = try definedVector(&c, count)
        return try defined.map { $0 ? try c.u32() : nil }
    }

    private func skipUntilEnd(_ c: inout ByteCursor) throws {
        while true {
            let id = try SevenZipReader.number(&c)
            if id == 0 { return }
            let size = try SevenZipReader.num(&c)
            try c.skip(size)
        }
    }

    private func readStreamsInfo(_ c: inout ByteCursor) throws -> StreamsInfo {
        var info = StreamsInfo()
        while true {
            let id = try SevenZipReader.number(&c)
            switch id {
            case 0x00:
                return info
            case 0x06: // pack info
                info.packPos = Int64(try SevenZipReader.number(&c))
                let n = try SevenZipReader.num(&c)
                while true {
                    let pid = try SevenZipReader.number(&c)
                    if pid == 0 { break }
                    if pid == 0x09 {
                        info.packSizes = try (0..<n).map { _ in Int64(try SevenZipReader.number(&c)) }
                    } else if pid == 0x0A {
                        _ = try SevenZipReader.digests(&c, n)
                    } else {
                        try c.skip(try SevenZipReader.num(&c))
                    }
                }
            case 0x07: // unpack info
                guard try SevenZipReader.number(&c) == 0x0B else { throw ArchiveError.corrupt("7z folder id") }
                let n = try SevenZipReader.num(&c)
                guard try c.u8() == 0 else { throw ArchiveError(.unsupportedFormat, "7z external folders") }
                var packIndex = 0
                for _ in 0..<n {
                    var f = try readFolder(&c)
                    f.firstPackStream = packIndex
                    packIndex += f.packedStreams.count
                    info.folders.append(f)
                }
                guard try SevenZipReader.number(&c) == 0x0C else { throw ArchiveError.corrupt("7z unpack sizes") }
                for i in 0..<info.folders.count {
                    info.folders[i].unpackSizes = try (0..<info.folders[i].totalOut).map { _ in Int64(try SevenZipReader.number(&c)) }
                }
                while true {
                    let pid = try SevenZipReader.number(&c)
                    if pid == 0 { break }
                    if pid == 0x0A {
                        let d = try SevenZipReader.digests(&c, info.folders.count)
                        for i in 0..<info.folders.count { info.folders[i].crc = d[i] }
                    } else {
                        try c.skip(try SevenZipReader.num(&c))
                    }
                }
            case 0x08: // substreams info
                var pid = try SevenZipReader.number(&c)
                if pid == 0x0D {
                    for i in 0..<info.folders.count { info.folders[i].numUnpackStreams = try SevenZipReader.num(&c) }
                    pid = try SevenZipReader.number(&c)
                }
                var sizes: [Int64] = []
                for f in info.folders {
                    if f.numUnpackStreams == 0 { continue }
                    var sum: Int64 = 0
                    if pid == 0x09 {
                        for _ in 1..<max(1, f.numUnpackStreams) {
                            let s = Int64(try SevenZipReader.number(&c))
                            sizes.append(s)
                            sum += s
                        }
                    }
                    if pid == 0x09 || f.numUnpackStreams == 1 {
                        sizes.append(f.unpackSize - sum)
                    }
                }
                if pid == 0x09 { pid = try SevenZipReader.number(&c) }
                // CRCs for streams whose CRC is not already known from the folder
                var crcs: [UInt32?] = []
                var unknown = 0
                for f in info.folders where !(f.numUnpackStreams == 1 && f.crc != nil) { unknown += f.numUnpackStreams }
                var digests: [UInt32?] = []
                while pid != 0 {
                    if pid == 0x0A {
                        digests = try SevenZipReader.digests(&c, unknown)
                    } else {
                        try c.skip(try SevenZipReader.num(&c))
                    }
                    pid = try SevenZipReader.number(&c)
                }
                var di = 0
                for f in info.folders {
                    if f.numUnpackStreams == 1 && f.crc != nil {
                        crcs.append(f.crc)
                    } else {
                        for _ in 0..<f.numUnpackStreams {
                            crcs.append(di < digests.count ? digests[di] : nil)
                            di += 1
                        }
                    }
                }
                info.subStreamSizes = sizes
                info.subStreamCRCs = crcs
            default:
                try c.skip(try SevenZipReader.num(&c))
            }
        }
    }

    private func readFolder(_ c: inout ByteCursor) throws -> Folder {
        var f = Folder()
        let numCoders = try SevenZipReader.num(&c)
        guard numCoders > 0 && numCoders <= 64 else { throw ArchiveError.corrupt("7z coder count") }
        for _ in 0..<numCoders {
            let flag = try c.u8()
            let id = try c.take(Int(flag & 0x0F))
            var numIn = 1, numOut = 1
            if flag & 0x10 != 0 {
                numIn = try SevenZipReader.num(&c)
                numOut = try SevenZipReader.num(&c)
            }
            var props: [UInt8] = []
            if flag & 0x20 != 0 { props = try c.take(try SevenZipReader.num(&c)) }
            if flag & 0x80 != 0 { throw ArchiveError(.unsupportedFormat, "7z alternative coder methods") }
            f.coders.append(Coder(id: id, numIn: numIn, numOut: numOut, props: props))
        }
        for _ in 0..<(f.totalOut - 1) {
            f.bindPairs.append((try SevenZipReader.num(&c), try SevenZipReader.num(&c)))
        }
        let numPacked = f.totalIn - f.bindPairs.count
        if numPacked == 1 {
            for i in 0..<f.totalIn where !f.bindPairs.contains(where: { $0.inIndex == i }) {
                f.packedStreams = [i]
                break
            }
        } else {
            f.packedStreams = try (0..<numPacked).map { _ in try SevenZipReader.num(&c) }
        }
        return f
    }

    private func readHeader(_ c: inout ByteCursor) throws {
        var id = try SevenZipReader.number(&c)
        if id == 0x02 { try skipUntilEnd(&c); id = try SevenZipReader.number(&c) }
        if id == 0x03 { _ = try readStreamsInfo(&c); id = try SevenZipReader.number(&c) }
        if id == 0x04 {
            streams = try readStreamsInfo(&c)
            id = try SevenZipReader.number(&c)
        }
        var pos = 32 + streams.packPos
        packStreamOffsets = streams.packSizes.map { s in defer { pos += s }; return pos }

        if id == 0x05 {
            let numFiles = try SevenZipReader.num(&c)
            files = [FileRecord](repeating: FileRecord(), count: numFiles)
            var emptyStream = [Bool](repeating: false, count: numFiles)
            var emptyFile: [Bool] = []
            var anti: [Bool] = []
            while true {
                let pid = try SevenZipReader.number(&c)
                if pid == 0 { break }
                let size = try SevenZipReader.num(&c)
                var p = ByteCursor(try c.take(size))
                switch pid {
                case 0x0E: emptyStream = try SevenZipReader.bitVector(&p, numFiles)
                case 0x0F: emptyFile = try SevenZipReader.bitVector(&p, emptyStream.filter { $0 }.count)
                case 0x10: anti = try SevenZipReader.bitVector(&p, emptyStream.filter { $0 }.count)
                case 0x11:
                    guard try p.u8() == 0 else { throw ArchiveError(.unsupportedFormat, "7z external names") }
                    var i = 0
                    var units: [UInt16] = []
                    while p.remaining >= 2 && i < numFiles {
                        let u = try p.u16()
                        if u == 0 {
                            files[i].name = String(decoding: units, as: UTF16.self)
                            units.removeAll()
                            i += 1
                        } else {
                            units.append(u)
                        }
                    }
                case 0x14:
                    let defined = try SevenZipReader.definedVector(&p, numFiles)
                    guard try p.u8() == 0 else { break }
                    for i in 0..<numFiles where defined[i] { files[i].mtime = DOSDateTime.fromFileTime(try p.u64()) }
                case 0x15:
                    let defined = try SevenZipReader.definedVector(&p, numFiles)
                    guard try p.u8() == 0 else { break }
                    for i in 0..<numFiles where defined[i] { files[i].attributes = try p.u32() }
                default:
                    break
                }
            }
            var emptyIndex = 0
            for i in 0..<numFiles {
                files[i].hasStream = !emptyStream[i]
                if emptyStream[i] {
                    let isEmptyFile = emptyIndex < emptyFile.count ? emptyFile[emptyIndex] : false
                    files[i].isDir = !isEmptyFile
                    files[i].isAnti = emptyIndex < anti.count ? anti[emptyIndex] : false
                    emptyIndex += 1
                }
                if let a = files[i].attributes, a & 0x10 != 0 { files[i].isDir = true }
            }
        }

        // map streams to files
        var folderIndex = 0
        var streamInFolder = 0
        var subIndex = 0
        folderFirstFile = [Int](repeating: -1, count: streams.folders.count)
        for i in 0..<files.count where files[i].hasStream {
            while folderIndex < streams.folders.count && streams.folders[folderIndex].numUnpackStreams == 0 { folderIndex += 1 }
            guard folderIndex < streams.folders.count else { throw ArchiveError.corrupt("7z: more files than streams") }
            if streamInFolder == 0 { folderFirstFile[folderIndex] = i }
            files[i].folder = folderIndex
            files[i].size = subIndex < streams.subStreamSizes.count ? streams.subStreamSizes[subIndex]
                : streams.folders[folderIndex].unpackSize
            files[i].crc = subIndex < streams.subStreamCRCs.count ? streams.subStreamCRCs[subIndex] : streams.folders[folderIndex].crc
            subIndex += 1
            streamInFolder += 1
            if streamInFolder >= streams.folders[folderIndex].numUnpackStreams {
                folderIndex += 1
                streamInFolder = 0
            }
        }
    }

    private func buildEntries() {
        entries = files.enumerated().compactMap { i, f in
            if f.isAnti { return nil }
            var e = ArchiveEntry(index: i, path: normalizeArchivePath(f.name), isDirectory: f.isDir,
                                 size: f.isDir ? 0 : f.size, compressedSize: -1)
            e.modified = f.mtime
            e.crc32 = f.crc
            if f.folder >= 0 {
                let folder = streams.folders[f.folder]
                e.isEncrypted = folder.coders.contains { $0.id == [0x06, 0xF1, 0x07, 0x01] }
                e.method = folder.coders.reversed().map { SevenZipReader.coderName($0.id) }.joined(separator: " + ")
                if folder.numUnpackStreams == 1 {
                    e.compressedSize = folder.packedStreams.indices.reduce(Int64(0)) { acc, k in
                        let idx = folder.firstPackStream + k
                        return acc + (idx < streams.packSizes.count ? streams.packSizes[idx] : 0)
                    }
                }
            }
            if let a = f.attributes, a & 0x8000 != 0 {
                let mode = UInt16(truncatingIfNeeded: a >> 16)
                e.posixPermissions = mode & 0o7777
                if mode & 0xF000 == 0xA000 { e.isSymlink = true }
            }
            return e
        }
    }

    static func coderName(_ id: [UInt8]) -> String {
        switch id {
        case [0x00]: return "Copy"
        case [0x03]: return "Delta"
        case [0x21]: return "LZMA2"
        case [0x03, 0x01, 0x01]: return "LZMA"
        case [0x03, 0x03, 0x01, 0x03]: return "BCJ"
        case [0x03, 0x03, 0x01, 0x1B]: return "BCJ2"
        case [0x03, 0x03, 0x05, 0x01]: return "ARM"
        case [0x0A]: return "ARM64"
        case [0x04, 0x01, 0x08]: return "Deflate"
        case [0x04, 0x01, 0x09]: return "Deflate64"
        case [0x04, 0x02, 0x02]: return "BZip2"
        case [0x03, 0x04, 0x01]: return "PPMd"
        case [0x06, 0xF1, 0x07, 0x01]: return "AES-256"
        default: return id.map { String(format: "%02X", $0) }.joined()
        }
    }

    // MARK: decoding

    private func aesKey(props: [UInt8], password: String) throws -> ([UInt8], [UInt8]) {
        guard !props.isEmpty else { throw ArchiveError.corrupt("7z AES properties") }
        let b0 = props[0]
        let power = Int(b0 & 0x3F)
        var salt: [UInt8] = [], iv: [UInt8] = []
        if b0 & 0xC0 != 0 {
            guard props.count >= 2 else { throw ArchiveError.corrupt("7z AES properties") }
            let b1 = props[1]
            let saltSize = Int((b0 >> 7) & 1) + Int(b1 >> 4)
            let ivSize = Int((b0 >> 6) & 1) + Int(b1 & 0x0F)
            guard props.count >= 2 + saltSize + ivSize else { throw ArchiveError.corrupt("7z AES properties") }
            salt = Array(props[2..<(2 + saltSize)])
            iv = Array(props[(2 + saltSize)..<(2 + saltSize + ivSize)])
        }
        let cacheKey = "\(power):\(salt):\(password)"
        if let k = keyCache[cacheKey] { return (k, iv) }
        let key = SevenZipAES.deriveKey(password: password, salt: salt, power: power)
        keyCache[cacheKey] = key
        return (key, iv)
    }

    /// Builds the decoding stream graph for a folder and returns its main output.
    private func decoderStream(folder: Folder, packOffsets: [Int64], packSizes: [Int64], password: String?) throws -> ReadStream {
        // in-stream index -> first index for each coder
        var inStart: [Int] = [], outStart: [Int] = []
        var ai = 0, ao = 0
        for cd in folder.coders { inStart.append(ai); outStart.append(ao); ai += cd.numIn; ao += cd.numOut }

        func coderForOut(_ o: Int) -> Int {
            var idx = 0
            for (k, s) in outStart.enumerated() where s <= o { idx = k }
            return idx
        }

        func streamForIn(_ inIndex: Int, depth: Int) throws -> ReadStream {
            if let bp = folder.bindPairs.first(where: { $0.inIndex == inIndex }) {
                return try streamForOut(bp.outIndex, depth: depth + 1)
            }
            guard let k = folder.packedStreams.firstIndex(of: inIndex), k < packOffsets.count else {
                throw ArchiveError.corrupt("7z packed stream mapping")
            }
            return source.stream(from: packOffsets[k], length: packSizes[k])
        }

        func streamForOut(_ o: Int, depth: Int) throws -> ReadStream {
            guard depth < 32 else { throw ArchiveError.corrupt("7z coder graph loop") }
            let ci = coderForOut(o)
            let coder = folder.coders[ci]
            let inputs = try (0..<coder.numIn).map { try streamForIn(inStart[ci] + $0, depth: depth) }
            let outSize = o < folder.unpackSizes.count ? folder.unpackSizes[o] : -1
            return try makeCoder(coder, inputs: inputs, outSize: outSize, password: password)
        }

        return try streamForOut(folder.mainOutStream, depth: 0)
    }

    private func makeCoder(_ coder: Coder, inputs: [ReadStream], outSize: Int64, password: String?) throws -> ReadStream {
        let input = inputs[0]
        switch coder.id {
        case [0x00]: return input
        case [0x21]:
            guard let p = coder.props.first else { throw ArchiveError.corrupt("LZMA2 props") }
            return LimitedOutputStream(LZMA2DecodeStream(input, dictionarySize: try LZMA2DecodeStream.dictionarySize(property: p)), limit: outSize)
        case [0x03, 0x01, 0x01]:
            return try LZMADecodeStream(input, properties: coder.props, uncompressedSize: outSize)
        case [0x04, 0x01, 0x08]: return LimitedOutputStream(InflateStream(input), limit: outSize)
        case [0x04, 0x01, 0x09]: return LimitedOutputStream(InflateStream(input, deflate64: true), limit: outSize)
        case [0x04, 0x02, 0x02]: return LimitedOutputStream(BZip2DecodeStream(input), limit: outSize)
        case [0x03, 0x04, 0x01]: return try PPMd7DecodeStream(input, properties: coder.props, outputSize: outSize)
        case [0x03]: return DeltaDecodeStream(input, distance: Int(coder.props.first ?? 0) + 1)
        case [0x03, 0x03, 0x01, 0x03]: return BCJX86DecodeStream(input)
        case [0x03, 0x03, 0x05, 0x01]: return BCJARMDecodeStream(input)
        case [0x0A]: return BCJARM64DecodeStream(input)
        case [0x03, 0x03, 0x01, 0x1B]:
            guard inputs.count == 4 else { throw ArchiveError.corrupt("BCJ2 inputs") }
            return BCJ2DecodeStream(main: inputs[0], call: inputs[1], jump: inputs[2], rangeCoded: inputs[3], outSize: outSize)
        case [0x06, 0xF1, 0x07, 0x01]:
            guard let pw = password else { throw ArchiveError(.passwordRequired) }
            let (key, iv) = try aesKey(props: coder.props, password: pw)
            return AESCBCDecryptStream(input, key: key, iv: iv)
        default:
            throw ArchiveError(.unsupportedMethod, SevenZipReader.coderName(coder.id))
        }
    }

    private func folderStream(_ index: Int, password: String?) throws -> ReadStream {
        let f = streams.folders[index]
        var offsets: [Int64] = [], sizes: [Int64] = []
        for k in 0..<f.packedStreams.count {
            let idx = f.firstPackStream + k
            guard idx < packStreamOffsets.count else { throw ArchiveError.corrupt("7z pack stream index") }
            offsets.append(packStreamOffsets[idx])
            sizes.append(streams.packSizes[idx])
        }
        return try decoderStream(folder: f, packOffsets: offsets, packSizes: sizes, password: password)
    }

    public func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream {
        let f = files[entry.index]
        if !f.hasStream || f.isDir { return MemoryReadStream([]) }
        let encrypted = streams.folders[f.folder].coders.contains { $0.id == [0x06, 0xF1, 0x07, 0x01] }
        if encrypted && password == nil { throw ArchiveError(.passwordRequired) }

        // Reuse the folder decoder if we are moving forward inside the same folder.
        if cachedFolder != f.folder || cachedNextFile > entry.index || cachedPassword != password || cachedStream == nil {
            cachedStream = try folderStream(f.folder, password: password)
            cachedFolder = f.folder
            cachedNextFile = folderFirstFile[f.folder]
            cachedPassword = password
        }
        let s = cachedStream!
        // skip preceding files of this folder
        while cachedNextFile < entry.index {
            let prev = files[cachedNextFile]
            if prev.hasStream && prev.folder == f.folder {
                do {
                    if try s.skip(prev.size) < prev.size { throw ArchiveError(.truncated) }
                } catch {
                    cachedStream = nil
                    throw encrypted ? ArchiveError(.wrongPassword) : error
                }
            }
            cachedNextFile += 1
        }
        cachedNextFile = entry.index + 1
        let limited = LimitedReadStream(s, count: f.size)
        let checked = CRCCheckingStream(limited, expectedCRC: f.crc, expectedSize: f.size)
        return encrypted ? PasswordErrorMapping(checked) { [weak self] in self?.cachedStream = nil } : checked
    }
}

/// Converts decoding failures of encrypted data into `.wrongPassword` (AES-CBC has no verifier).
final class PasswordErrorMapping: ReadStream {
    private let base: ReadStream
    private let onError: () -> Void
    private var produced: Int64 = 0
    init(_ base: ReadStream, onError: @escaping () -> Void) {
        self.base = base
        self.onError = onError
    }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        do {
            let n = try base.read(into: buffer)
            produced += Int64(n)
            return n
        } catch let e as ArchiveError {
            onError()
            if e.code == .corrupted || e.code == .crcMismatch || e.code == .truncated { throw ArchiveError(.wrongPassword) }
            throw e
        }
    }
}
