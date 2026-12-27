// SPDX-License-Identifier: MIT
// BinzipEngine - random access byte sources (files, split volumes, memory).

import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public protocol RandomAccessSource: AnyObject {
    var size: Int64 { get }
    /// Reads up to buffer.count bytes at `offset`. Returns 0 at/after the end.
    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

public extension RandomAccessSource {
    func bytes(at offset: Int64, count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var done = 0
        try out.withUnsafeMutableBytes { buf in
            while done < count {
                let n = try read(at: offset + Int64(done), into: UnsafeMutableRawBufferPointer(rebasing: buf[done...]))
                if n == 0 { throw ArchiveError(.truncated) }
                done += n
            }
        }
        return out
    }

    /// Like `bytes` but returns fewer bytes at the end of the source.
    func bytesUpTo(at offset: Int64, count: Int) throws -> [UInt8] {
        let n = Int(max(0, min(Int64(count), size - offset)))
        return n == 0 ? [] : try bytes(at: offset, count: n)
    }

    func stream(from offset: Int64, length: Int64? = nil) -> SourceStream {
        SourceStream(self, offset: offset, length: length ?? (size - offset))
    }
}

/// A file opened for reading.
public final class FileSource: RandomAccessSource {
    public let url: URL
    public let size: Int64
    #if os(Windows)
    private let handle: HANDLE
    private let lock = NSLock()
    #else
    private let fd: Int32
    #endif

    public init(url: URL) throws {
        self.url = url
        #if os(Windows)
        let path = Array(url.path.utf16) + [0]
        let opened = path.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_READ),
                        DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                        nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard let opened, opened != INVALID_HANDLE_VALUE else {
            throw ArchiveError(.io, "cannot open \(url.path) (Windows error \(GetLastError()))")
        }
        var length = LARGE_INTEGER()
        guard GetFileSizeEx(opened, &length) else {
            let code = GetLastError()
            CloseHandle(opened)
            throw ArchiveError(.io, "cannot stat \(url.path) (Windows error \(code))")
        }
        handle = opened
        size = length.QuadPart
        #else
        let fd = open(url.path, O_RDONLY)
        if fd < 0 { throw ArchiveError(.io, "cannot open \(url.path): \(String(cString: strerror(errno)))") }
        var st = stat()
        if fstat(fd, &st) != 0 {
            close(fd)
            throw ArchiveError(.io, "cannot stat \(url.path)")
        }
        self.fd = fd
        self.size = Int64(st.st_size)
        #endif
    }

    deinit {
        #if os(Windows)
        CloseHandle(handle)
        #else
        close(fd)
        #endif
    }

    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if offset >= size || buffer.count == 0 { return 0 }
        #if os(Windows)
        lock.lock()
        defer { lock.unlock() }
        var position = LARGE_INTEGER()
        position.QuadPart = offset
        guard SetFilePointerEx(handle, position, nil, DWORD(FILE_BEGIN)) else {
            throw ArchiveError(.io, "cannot seek (Windows error \(GetLastError()))")
        }
        let want = DWORD(min(Int64(UInt32.max), min(Int64(buffer.count), size - offset)))
        var count: DWORD = 0
        guard ReadFile(handle, buffer.baseAddress, want, &count, nil) else {
            throw ArchiveError(.io, "cannot read (Windows error \(GetLastError()))")
        }
        return Int(count)
        #else
        while true {
            let n = pread(fd, buffer.baseAddress, buffer.count, off_t(offset))
            if n >= 0 { return n }
            if errno == EINTR { continue }
            throw ArchiveError(.io, String(cString: strerror(errno)))
        }
        #endif
    }
}

/// Several files read as one continuous source (split archives: .001/.002, .z01..., etc.).
public final class MultiFileSource: RandomAccessSource {
    public let parts: [RandomAccessSource]
    private let starts: [Int64]
    public let size: Int64

    public init(parts: [RandomAccessSource]) {
        self.parts = parts
        var starts: [Int64] = []
        var total: Int64 = 0
        for p in parts {
            starts.append(total)
            total += p.size
        }
        self.starts = starts
        self.size = total
    }

    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if offset >= size || buffer.count == 0 { return 0 }
        // binary search the part containing offset
        let lo = partIndex(for: offset)
        let local = offset - starts[lo]
        let avail = Int(min(Int64(buffer.count), parts[lo].size - local))
        return try parts[lo].read(at: local, into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<avail]))
    }

    /// Index of the part that contains `offset` (for reporting volume changes).
    public func partIndex(for offset: Int64) -> Int {
        var lo = 0, hi = max(0, starts.count - 1)
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            if starts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
}

public final class MemorySource: RandomAccessSource {
    public let data: [UInt8]
    public init(_ data: [UInt8]) { self.data = data }
    public var size: Int64 { Int64(data.count) }
    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard offset < size, !buffer.isEmpty else { return 0 }
        let n = min(buffer.count, data.count - Int(offset))
        data.withUnsafeBytes { buffer.baseAddress!.copyMemory(from: $0.baseAddress! + Int(offset), byteCount: n) }
        return n
    }
}

/// Window of a source exposed as a random access source (e.g. data after an SFX stub).
public final class SubSource: RandomAccessSource {
    private let base: RandomAccessSource
    private let start: Int64
    public let size: Int64
    public init(_ base: RandomAccessSource, start: Int64, size: Int64? = nil) {
        self.base = base
        self.start = start
        self.size = size ?? (base.size - start)
    }
    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard offset < size else { return 0 }
        let avail = Int(min(Int64(buffer.count), size - offset))
        return try base.read(at: start + offset, into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<avail]))
    }
}

/// Buffered sequential reader over a range of a random access source.
public final class SourceStream: ReadStream {
    private let source: RandomAccessSource
    public private(set) var position: Int64
    private let end: Int64
    private var buffer: [UInt8]
    private var bufStart: Int64 = 0
    private var bufCount = 0

    public init(_ source: RandomAccessSource, offset: Int64, length: Int64, bufferSize: Int = 128 * 1024) {
        self.source = source
        self.position = offset
        self.end = offset + max(0, length)
        // Tiny archive entries should not allocate a full read-ahead buffer.
        let capacity = Int(min(Int64(max(1, bufferSize)), max(1, length)))
        self.buffer = [UInt8](repeating: 0, count: capacity)
    }

    public var remaining: Int64 { end - position }

    public func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        if position >= end || out.count == 0 { return 0 }
        let want = Int(min(Int64(out.count), end - position))
        // Large reads bypass the buffer.
        if want >= buffer.count && !(position >= bufStart && position < bufStart + Int64(bufCount)) {
            let n = try source.read(at: position, into: UnsafeMutableRawBufferPointer(rebasing: out[0..<want]))
            if n == 0 { throw ArchiveError(.truncated) }
            position += Int64(n)
            return n
        }
        if !(position >= bufStart && position < bufStart + Int64(bufCount)) {
            let fill = Int(min(Int64(buffer.count), end - position))
            let n = try buffer.withUnsafeMutableBytes {
                try source.read(at: position, into: UnsafeMutableRawBufferPointer(rebasing: $0[0..<fill]))
            }
            if n == 0 { throw ArchiveError(.truncated) }
            bufStart = position
            bufCount = n
        }
        let offsetInBuf = Int(position - bufStart)
        let n = min(want, bufCount - offsetInBuf)
        buffer.withUnsafeBytes { src in
            out.baseAddress!.copyMemory(from: src.baseAddress! + offsetInBuf, byteCount: n)
        }
        position += Int64(n)
        return n
    }

    public func seek(to offset: Int64) {
        position = offset
    }
}

/// Little endian cursor over a byte array (header parsing).
public struct ByteCursor {
    public let bytes: [UInt8]
    public var pos: Int

    public init(_ bytes: [UInt8], pos: Int = 0) {
        self.bytes = bytes
        self.pos = pos
    }

    public var remaining: Int { bytes.count - pos }
    public var atEnd: Bool { pos >= bytes.count }

    @inline(__always) private func need(_ n: Int) throws {
        if pos + n > bytes.count || n < 0 { throw ArchiveError(.truncated, "header") }
    }

    public mutating func u8() throws -> UInt8 {
        try need(1)
        defer { pos += 1 }
        return bytes[pos]
    }

    public mutating func u16() throws -> UInt16 {
        try need(2)
        defer { pos += 2 }
        return UInt16(bytes[pos]) | UInt16(bytes[pos + 1]) << 8
    }

    public mutating func u32() throws -> UInt32 {
        try need(4)
        defer { pos += 4 }
        return UInt32(bytes[pos]) | UInt32(bytes[pos + 1]) << 8 | UInt32(bytes[pos + 2]) << 16 | UInt32(bytes[pos + 3]) << 24
    }

    public mutating func u64() throws -> UInt64 {
        let lo = UInt64(try u32())
        let hi = UInt64(try u32())
        return lo | hi << 32
    }

    public mutating func take(_ n: Int) throws -> [UInt8] {
        try need(n)
        defer { pos += n }
        return Array(bytes[pos..<pos + n])
    }

    public mutating func skip(_ n: Int) throws {
        try need(n)
        pos += n
    }
}

@inline(__always) func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
@inline(__always) func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
}
@inline(__always) func le64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(le32(b, i)) | UInt64(le32(b, i + 4)) << 32 }

extension Array where Element == UInt8 {
    mutating func appendLE16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func appendLE32(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF)); append(UInt8((v >> 16) & 0xFF)); append(UInt8(v >> 24))
    }
    mutating func appendLE64(_ v: UInt64) { appendLE32(UInt32(v & 0xFFFF_FFFF)); appendLE32(UInt32(v >> 32)) }
}
