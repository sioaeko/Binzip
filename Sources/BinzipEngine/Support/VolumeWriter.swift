// SPDX-License-Identifier: MIT
// BinzipEngine - buffered, seekable archive output with optional splitting into volumes.

import Foundation

public final class VolumeWriter: WriteStream {
    public enum Naming {
        case single            // one file, written to a temp name and renamed on success
        case zipSpanned        // name.z01, name.z02, ..., last volume renamed to name.zip
        case numbered          // name.001, name.002, ...
    }

    public let url: URL
    public let splitSize: Int64
    public let naming: Naming

    public private(set) var disk = 0              // current volume index
    public private(set) var position: Int64 = 0   // offset inside current volume
    public private(set) var totalWritten: Int64 = 0
    public private(set) var volumeURLs: [URL] = []
    private var closedSizes: [Int64] = []

    private var handle: FileHandle?
    private var buffer = Data()
    private let bufferLimit = 1 << 20
    private var finished = false

    public init(url: URL, splitSize: Int64 = 0, naming: Naming = .single) throws {
        self.url = url
        self.splitSize = splitSize > 0 ? max(splitSize, 64 * 1024) : 0
        self.naming = splitSize > 0 ? naming : .single
        try openVolume()
    }

    deinit {
        if !finished { abort() }
    }

    public var isSplit: Bool { splitSize > 0 }

    private func volumeURL(_ index: Int) -> URL {
        switch naming {
        case .single:
            return url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".binzip-tmp")
        case .zipSpanned:
            let base = url.deletingPathExtension()
            return base.appendingPathExtension(String(format: "z%02d", index + 1))
        case .numbered:
            return url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + String(format: ".%03d", index + 1))
        }
    }

    private func closeVolume() throws {
        try flushBuffer()
        try handle?.close()
        handle = nil
        closedSizes.append(position)
    }

    private func openVolume() throws {
        let u = volumeURL(volumeURLs.count)
        FileManager.default.createFile(atPath: u.path, contents: nil)
        guard let h = try? FileHandle(forUpdating: u) else { throw ArchiveError(.io, "cannot create \(u.path)") }
        try h.truncate(atOffset: 0)
        handle = h
        volumeURLs.append(u)
        disk = volumeURLs.count - 1
        position = 0
    }

    private func flushBuffer() throws {
        guard !buffer.isEmpty, let h = handle else { return }
        do {
            try h.write(contentsOf: buffer)
        } catch {
            throw ArchiveError(.io, "write failed: \(error.localizedDescription)")
        }
        buffer.removeAll(keepingCapacity: true)
    }

    public func write(_ data: UnsafeRawBufferPointer) throws {
        guard !finished, handle != nil else { throw ArchiveError(.invalidArgument, "archive output is closed") }
        var off = 0
        while off < data.count {
            if isSplit && position >= splitSize {
                try closeVolume()
                try openVolume()
            }
            var n = min(data.count - off, bufferLimit - buffer.count)
            if isSplit { n = Int(min(Int64(n), splitSize - position)) }
            buffer.append(contentsOf: UnsafeRawBufferPointer(rebasing: data[off..<off + n]))
            position += Int64(n)
            totalWritten += Int64(n)
            off += n
            if buffer.count >= bufferLimit { try flushBuffer() }
        }
    }

    /// Starts a new volume if fewer than `count` bytes fit in the current one (keeps headers whole).
    public func ensureContiguous(_ count: Int) throws {
        guard isSplit, splitSize - position < Int64(count), position > 0 else { return }
        try closeVolume()
        try openVolume()
    }

    /// Overwrites bytes previously written at (disk, offset).
    public func patch(disk targetDisk: Int, offset: Int64, bytes: [UInt8]) throws {
        // Most local ZIP headers are still in the pending output buffer.
        let start = position - Int64(buffer.count)
        if targetDisk == disk && offset >= start && offset <= position - Int64(bytes.count) {
            let i = Int(offset - start)
            buffer.replaceSubrange(i..<(i + bytes.count), with: bytes)
            return
        }
        try flushBuffer()
        var d = targetDisk
        var off = offset
        var remaining = bytes[...]
        while !remaining.isEmpty {
            let h: FileHandle
            var temp: FileHandle?
            if d == disk, let cur = handle {
                h = cur
            } else {
                guard d < volumeURLs.count, let t = try? FileHandle(forUpdating: volumeURLs[d]) else {
                    throw ArchiveError(.io, "cannot reopen volume \(d + 1)")
                }
                temp = t
                h = t
            }
            let volSize = d == disk ? position : closedSizes[d]
            let n = Int(min(Int64(remaining.count), volSize - off))
            try h.seek(toOffset: UInt64(off))
            try h.write(contentsOf: Data(remaining.prefix(n)))
            if d == disk { try h.seekToEnd() }
            try temp?.close()
            remaining = remaining.dropFirst(n)
            d += 1
            off = 0
        }
    }

    /// Discards everything after (disk, offset) — only supported within the current volume.
    public func truncate(toOffset offset: Int64) throws {
        if offset >= position - Int64(buffer.count) && offset <= position {
            buffer.removeLast(Int(position - offset))
            totalWritten -= position - offset
            position = offset
            return
        }
        try flushBuffer()
        guard let h = handle else { return }
        try h.truncate(atOffset: UInt64(offset))
        try h.seekToEnd()
        totalWritten -= position - offset
        position = offset
    }

    /// Completes the output and returns the final file URLs.
    @discardableResult
    public func finish() throws -> [URL] {
        try flushBuffer()
        try handle?.synchronize()
        try handle?.close()
        handle = nil
        finished = true
        let fm = FileManager.default
        switch naming {
        case .single:
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
            try fm.moveItem(at: volumeURLs[0], to: url)
            volumeURLs = [url]
        case .zipSpanned:
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
            try fm.moveItem(at: volumeURLs.last!, to: url)
            volumeURLs[volumeURLs.count - 1] = url
        case .numbered:
            break
        }
        return volumeURLs
    }

    public func abort() {
        try? handle?.close()
        handle = nil
        finished = true
        for u in volumeURLs { try? FileManager.default.removeItem(at: u) }
        volumeURLs.removeAll()
    }
}

/// Counts bytes passing through to another stream.
final class CountingWriteStream: WriteStream {
    private let base: WriteStream
    private(set) var count: Int64 = 0
    init(_ base: WriteStream) { self.base = base }
    func write(_ buffer: UnsafeRawBufferPointer) throws {
        count += Int64(buffer.count)
        try base.write(buffer)
    }
}
