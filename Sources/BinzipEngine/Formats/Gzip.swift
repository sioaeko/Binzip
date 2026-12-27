// SPDX-License-Identifier: MIT
// BinzipEngine - gzip (RFC 1952) reader and writer, including multi-member files.

import Foundation

public final class GzipDecodeStream: ReadStream {
    private let input: PushbackReadStream
    private var inflater: InflateStream?
    private var crc = CRC32()
    private var size: UInt32 = 0
    private var finished = false
    public private(set) var originalName: String?
    public private(set) var modified: Date?

    public init(_ stream: ReadStream) throws {
        input = PushbackReadStream(stream)
        try readHeader(first: true)
    }

    public static func probe(_ head: [UInt8]) -> Bool {
        head.count >= 3 && head[0] == 0x1F && head[1] == 0x8B && head[2] == 8
    }

    private func readHeader(first: Bool) throws {
        let h = try input.readExactly(10)
        guard GzipDecodeStream.probe(h) else { throw ArchiveError.corrupt("not a gzip member") }
        let flags = h[3]
        let mtime = le32(h, 4)
        if first && mtime != 0 { modified = Date(timeIntervalSince1970: TimeInterval(mtime)) }
        if flags & 0x04 != 0 {
            let x = try input.readExactly(2)
            _ = try input.readExactly(Int(le16(x, 0)))
        }
        func zstring() throws -> [UInt8] {
            var s: [UInt8] = []
            while true {
                let b = try input.readExactly(1)[0]
                if b == 0 { break }
                s.append(b)
                if s.count > 65536 { throw ArchiveError.corrupt("gzip header string") }
            }
            return s
        }
        if flags & 0x08 != 0 {
            let n = try zstring()
            if first { originalName = TextDecoding.decode(n, codePage: 0) }
        }
        if flags & 0x10 != 0 { _ = try zstring() }
        if flags & 0x02 != 0 { _ = try input.readExactly(2) }
        inflater = InflateStream(input)
        crc = CRC32()
        size = 0
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while !finished {
            guard let inf = inflater else { break }
            let n = try inf.read(into: buffer)
            if n > 0 {
                crc.update(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
                size = size &+ UInt32(truncatingIfNeeded: n)
                return n
            }
            input.unread(inf.takeUnusedInput())
            let trailer = try input.readExactly(8)
            if le32(trailer, 0) != crc.value { throw ArchiveError(.crcMismatch, "gzip CRC") }
            if le32(trailer, 4) != size { throw ArchiveError.corrupt("gzip size mismatch") }
            // another member?
            let next = try input.readUpTo(3)
            if next.count == 3 && GzipDecodeStream.probe(next) {
                input.unread(next)
                try readHeader(first: false)
            } else {
                finished = true
            }
        }
        return 0
    }
}

/// gzip writer: wraps deflate output with header and trailer.
public final class GzipWriteStream: WriteStream {
    private let output: WriteStream
    private let deflate: DeflateWriteStream
    private var crc = CRC32()
    private var size: UInt32 = 0

    public init(_ output: WriteStream, level: Int, name: String? = nil, modified: Date? = nil) throws {
        self.output = output
        var h: [UInt8] = [0x1F, 0x8B, 8, name == nil ? 0 : 0x08]
        h.appendLE32(UInt32(truncatingIfNeeded: Int64(modified?.timeIntervalSince1970 ?? 0)))
        h.append(level >= 9 ? 2 : (level <= 1 ? 4 : 0))
        #if os(Windows)
        h.append(11)
        #else
        h.append(3)
        #endif
        if let n = name { h += Array(n.utf8) + [0] }
        try output.write(h)
        deflate = DeflateWriteStream(level: level, output: output)
    }

    public func write(_ buffer: UnsafeRawBufferPointer) throws {
        crc.update(buffer)
        size = size &+ UInt32(truncatingIfNeeded: buffer.count)
        try deflate.write(buffer)
    }

    public func finish() throws {
        try deflate.finish()
        var t: [UInt8] = []
        t.appendLE32(crc.value)
        t.appendLE32(size)
        try output.write(t)
    }
}
