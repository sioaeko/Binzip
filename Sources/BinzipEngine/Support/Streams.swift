// SPDX-License-Identifier: MIT
// BinzipEngine - pull based byte streams used to chain sources, decryptors and decoders.

import Foundation

/// A sequential byte source. `read` returns 0 only at the end of the stream.
public protocol ReadStream: AnyObject {
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

/// A sequential byte sink.
public protocol WriteStream: AnyObject {
    func write(_ buffer: UnsafeRawBufferPointer) throws
}

public extension ReadStream {
    /// Reads exactly `count` bytes or throws `.truncated`.
    func readExactly(_ count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        try out.withUnsafeMutableBytes { try readFully(into: $0) }
        return out
    }

    func readFully(into buffer: UnsafeMutableRawBufferPointer) throws {
        var done = 0
        while done < buffer.count {
            let n = try read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[done...]))
            if n == 0 { throw ArchiveError(.truncated) }
            done += n
        }
    }

    /// Reads up to `count` bytes (fewer only at end of stream).
    func readUpTo(_ count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var done = 0
        try out.withUnsafeMutableBytes { buf in
            while done < count {
                let n = try read(into: UnsafeMutableRawBufferPointer(rebasing: buf[done...]))
                if n == 0 { break }
                done += n
            }
        }
        out.removeSubrange(done...)
        return out
    }

    /// Discards `count` bytes. Returns how many were actually skipped.
    @discardableResult
    func skip(_ count: Int64) throws -> Int64 {
        var left = count
        var scratch = [UInt8](repeating: 0, count: 64 * 1024)
        try scratch.withUnsafeMutableBytes { buf in
            while left > 0 {
                let want = Int(min(Int64(buf.count), left))
                let n = try read(into: UnsafeMutableRawBufferPointer(rebasing: buf[0..<want]))
                if n == 0 { break }
                left -= Int64(n)
            }
        }
        return count - left
    }

    /// Reads everything that is left.
    func readAll(limit: Int = Int.max) throws -> [UInt8] {
        guard limit > 0 else { return [] }
        var out: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: min(limit, 64 * 1024))
        while out.count < limit {
            let want = min(chunk.count, limit - out.count)
            let n = try chunk.withUnsafeMutableBytes {
                try read(into: UnsafeMutableRawBufferPointer(rebasing: $0[..<want]))
            }
            if n == 0 { break }
            out.append(contentsOf: chunk[0..<n])
        }
        return out
    }

    /// Pumps the whole stream into `sink`, calling `progress` with each chunk size.
    func copy(to sink: WriteStream, bufferSize: Int = 256 * 1024, progress: ((Int) throws -> Void)? = nil) throws {
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buf.deallocate() }
        while true {
            let n = try read(into: buf)
            if n == 0 { break }
            try sink.write(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
            try progress?(n)
        }
    }
}

public extension WriteStream {
    func write(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try write($0) }
    }
}

/// Stream over an in-memory byte array.
public final class MemoryReadStream: ReadStream {
    private let data: [UInt8]
    private var pos = 0

    public init(_ data: [UInt8]) { self.data = data }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = min(buffer.count, data.count - pos)
        if n <= 0 { return 0 }
        data.withUnsafeBytes { src in
            buffer.baseAddress!.copyMemory(from: src.baseAddress! + pos, byteCount: n)
        }
        pos += n
        return n
    }
}

/// Collects written bytes in memory.
public final class MemoryWriteStream: WriteStream {
    public private(set) var data: [UInt8] = []
    public init() {}
    public func write(_ buffer: UnsafeRawBufferPointer) throws {
        data.append(contentsOf: buffer)
    }
}

/// Discards everything (used by "test archive").
public final class NullWriteStream: WriteStream {
    public init() {}
    public func write(_ buffer: UnsafeRawBufferPointer) throws {}
}

/// Limits another stream to `count` bytes.
public final class LimitedReadStream: ReadStream {
    private let base: ReadStream
    public private(set) var remaining: Int64

    public init(_ base: ReadStream, count: Int64) {
        self.base = base
        self.remaining = count
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if remaining <= 0 { return 0 }
        let want = Int(min(Int64(buffer.count), remaining))
        let n = try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<want]))
        if n == 0 { throw ArchiveError(.truncated) }
        remaining -= Int64(n)
        return n
    }
}

/// Computes CRC32 of everything read and verifies it at the end of the stream.
public final class CRCCheckingStream: ReadStream {
    private let base: ReadStream
    private let expected: UInt32?
    private var crc = CRC32()
    public private(set) var count: Int64 = 0
    private let expectedSize: Int64?

    public init(_ base: ReadStream, expectedCRC: UInt32?, expectedSize: Int64? = nil) {
        self.base = base
        self.expected = expectedCRC
        self.expectedSize = expectedSize
    }

    public var value: UInt32 { crc.value }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = try base.read(into: buffer)
        if n > 0 {
            crc.update(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
            count += Int64(n)
        } else {
            if let size = expectedSize, size >= 0, size != count {
                throw ArchiveError(.corrupted, "size mismatch (expected \(size), got \(count))")
            }
            if let e = expected, e != crc.value {
                throw ArchiveError(.crcMismatch)
            }
        }
        return n
    }
}

/// Write stream that forwards to a closure.
public final class ClosureWriteStream: WriteStream {
    private let body: (UnsafeRawBufferPointer) throws -> Void
    public init(_ body: @escaping (UnsafeRawBufferPointer) throws -> Void) { self.body = body }
    public func write(_ buffer: UnsafeRawBufferPointer) throws { try body(buffer) }
}

/// Stream that concatenates several streams.
public final class ConcatReadStream: ReadStream {
    private var streams: [ReadStream?]
    private var index = 0
    public init(_ streams: [ReadStream]) { self.streams = streams }
    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        while index < streams.count {
            let n = try streams[index]!.read(into: buffer)
            if n > 0 { return n }
            streams[index] = nil
            index += 1
        }
        return 0
    }
}
