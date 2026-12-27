// SPDX-License-Identifier: MIT
// BinzipEngine - .xz container decoder (stream header, blocks with filter chains, checks,
// index skipping, concatenated streams).

import Foundation

/// Pass-through reader that lets the container read raw bytes after an inner codec finished.
final class PushbackReadStream: ReadStream {
    private let base: ReadStream
    private var pending: [UInt8] = []
    private(set) var consumed: Int64 = 0

    init(_ base: ReadStream) { self.base = base }

    func unread(_ bytes: [UInt8]) {
        pending = bytes + pending
        consumed -= Int64(bytes.count)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if !pending.isEmpty {
            let n = min(buffer.count, pending.count)
            pending.withUnsafeBytes { buffer.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: n) }
            pending.removeFirst(n)
            consumed += Int64(n)
            return n
        }
        let n = try base.read(into: buffer)
        consumed += Int64(n)
        return n
    }
}

/// Reads only as much from the base as requested, one call at a time (no read-ahead).
private final class ExactReadStream: ReadStream {
    let base: PushbackReadStream
    init(_ base: PushbackReadStream) { self.base = base }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int { try base.read(into: buffer) }
}

public final class XZDecodeStream: ReadStream {
    private let input: PushbackReadStream
    private var checkType = 0
    private var block: ReadStream?
    private var lzma2: LZMA2DecodeStream?
    private var blockStart: Int64 = 0
    private var blockUncompressed: Int64 = 0
    private var crc32 = CRC32()
    private var crc64 = CRC64()
    private var sha = SHA256()
    private var finished = false
    private var inStream = false

    public init(_ stream: ReadStream) throws {
        input = PushbackReadStream(stream)
        try readStreamHeader()
    }

    public static func probe(_ head: [UInt8]) -> Bool {
        head.count >= 6 && head[0] == 0xFD && head[1] == 0x37 && head[2] == 0x7A && head[3] == 0x58 && head[4] == 0x5A && head[5] == 0
    }

    private func readStreamHeader() throws {
        let h = try input.readExactly(12)
        guard XZDecodeStream.probe(h) else { throw ArchiveError.corrupt("not an xz stream") }
        guard h[6] == 0, h[7] & 0xF0 == 0 else { throw ArchiveError(.unsupportedFormat, "xz stream flags") }
        if CRC32.checksum(Array(h[6..<8])) != le32(h, 8) { throw ArchiveError(.crcMismatch, "xz stream header") }
        checkType = Int(h[7] & 0x0F)
        inStream = true
    }

    private var checkSize: Int {
        switch checkType {
        case 0: return 0
        case 1: return 4
        case 4: return 8
        case 10: return 32
        default: return [0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64][checkType]
        }
    }

    private static func varint(_ c: inout ByteCursor) throws -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<9 {
            let b = try c.u8()
            v |= UInt64(b & 0x7F) << (7 * UInt64(i))
            if b & 0x80 == 0 { return v }
        }
        throw ArchiveError.corrupt("xz varint")
    }

    /// Starts the next block; returns false when the index (end of stream) is reached.
    private func startBlock() throws -> Bool {
        let first = try input.readExactly(1)[0]
        if first == 0 {
            try skipIndexAndFooter()
            return false
        }
        let headerSize = (Int(first) + 1) * 4
        let rest = try input.readExactly(headerSize - 1)
        let header = [first] + rest
        if CRC32.checksum(Array(header[0..<(headerSize - 4)])) != le32(header, headerSize - 4) {
            throw ArchiveError(.crcMismatch, "xz block header")
        }
        var c = ByteCursor(Array(header[0..<(headerSize - 4)]), pos: 1)
        let flags = try c.u8()
        let filterCount = Int(flags & 3) + 1
        if flags & 0x40 != 0 { _ = try XZDecodeStream.varint(&c) }
        if flags & 0x80 != 0 { _ = try XZDecodeStream.varint(&c) }
        var filters: [(UInt64, [UInt8])] = []
        for _ in 0..<filterCount {
            let id = try XZDecodeStream.varint(&c)
            let size = Int(try XZDecodeStream.varint(&c))
            filters.append((id, try c.take(size)))
        }
        guard let last = filters.last, last.0 == 0x21, last.1.count == 1 else {
            throw ArchiveError(.unsupportedMethod, "xz filter chain must end with LZMA2")
        }
        blockStart = input.consumed
        let l2 = LZMA2DecodeStream(ExactReadStream(input), dictionarySize: try LZMA2DecodeStream.dictionarySize(property: last.1[0]))
        lzma2 = l2
        var s: ReadStream = l2
        for (id, props) in filters.dropLast().reversed() {
            switch id {
            case 0x03:
                guard props.count == 1 else { throw ArchiveError.corrupt("xz delta props") }
                s = DeltaDecodeStream(s, distance: Int(props[0]) + 1)
            case 0x04:
                s = BCJX86DecodeStream(s, startOffset: props.count == 4 ? le32(props, 0) : 0)
            case 0x07:
                s = BCJARMDecodeStream(s)
            case 0x0A:
                s = BCJARM64DecodeStream(s)
            default:
                throw ArchiveError(.unsupportedMethod, String(format: "xz filter 0x%llx", id))
            }
        }
        block = s
        blockUncompressed = 0
        crc32 = CRC32(); crc64 = CRC64(); sha = SHA256()
        return true
    }

    private func finishBlock() throws {
        // give back LZMA2 read-ahead, then skip padding and read the check
        if let l2 = lzma2 { input.unread(l2.remainingBuffered()) }
        let compressed = input.consumed - blockStart
        let pad = Int((4 - compressed % 4) % 4)
        let padding = try input.readExactly(pad)
        if padding.contains(where: { $0 != 0 }) { throw ArchiveError.corrupt("xz block padding") }
        let check = try input.readExactly(checkSize)
        switch checkType {
        case 1: if le32(check, 0) != crc32.value { throw ArchiveError(.crcMismatch, "xz CRC32") }
        case 4: if le64(check, 0) != crc64.value { throw ArchiveError(.crcMismatch, "xz CRC64") }
        case 10: if check != sha.finalize() { throw ArchiveError(.crcMismatch, "xz SHA-256") }
        default: break
        }
        block = nil
        lzma2 = nil
    }

    private func skipIndexAndFooter() throws {
        // Index: count records, then each record (unpadded size, uncompressed size), padding, CRC32.
        var raw: [UInt8] = [0]
        func vli() throws -> UInt64 {
            var v: UInt64 = 0
            for i in 0..<9 {
                let b = try input.readExactly(1)[0]
                raw.append(b)
                v |= UInt64(b & 0x7F) << (7 * UInt64(i))
                if b & 0x80 == 0 { return v }
            }
            throw ArchiveError.corrupt("xz index")
        }
        let records = try vli()
        for _ in 0..<records { _ = try vli(); _ = try vli() }
        let pad = (4 - raw.count % 4) % 4
        raw += try input.readExactly(pad)
        let crc = try input.readExactly(4)
        if CRC32.checksum(raw) != le32(crc, 0) { throw ArchiveError(.crcMismatch, "xz index") }
        let footer = try input.readExactly(12)
        guard footer[10] == 0x59, footer[11] == 0x5A else { throw ArchiveError.corrupt("xz footer") }
        inStream = false
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while !finished {
            if !inStream {
                // stream padding (zeros) or another stream
                var b = [UInt8](repeating: 0, count: 4)
                let n = try b.withUnsafeMutableBytes { try input.read(into: $0) }
                if n == 0 { finished = true; break }
                let more = n < 4 ? try input.readExactly(4 - n) : []
                b = Array(b[0..<n]) + more
                if b == [0, 0, 0, 0] { continue }
                input.unread(b)
                try readStreamHeader()
                continue
            }
            if block == nil {
                if try !startBlock() { continue }
            }
            let n = try block!.read(into: buffer)
            if n > 0 {
                let chunk = UnsafeRawBufferPointer(rebasing: buffer[0..<n])
                switch checkType {
                case 1: crc32.update(chunk)
                case 4: crc64.update(chunk)
                case 10: sha.update(chunk)
                default: break
                }
                blockUncompressed += Int64(n)
                return n
            }
            try finishBlock()
        }
        return 0
    }
}
