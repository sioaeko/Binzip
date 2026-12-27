// SPDX-License-Identifier: MIT
// BinzipEngine - .xz stream writer (one LZMA2 block, CRC64 check, index and footer),
// written from the published .xz file format description.

import Foundation

public final class XZWriteStream: WriteStream {
    private let output: WriteStream
    private let options: LZMAEncoderOptions
    private var counter: CountingWriteStream?
    private var encoder: LZMA2EncodeStream?
    private var crc64 = CRC64()
    private var uncompressed: Int64 = 0
    private var headerSize = 0
    private var finished = false

    /// Stream flags: check type 4 = CRC64.
    private static let flags: [UInt8] = [0x00, 0x04]

    public init(_ output: WriteStream, options: LZMAEncoderOptions = LZMAEncoderOptions()) throws {
        self.output = output
        self.options = options
        var h: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00] + XZWriteStream.flags
        h.appendLE32(CRC32.checksum(XZWriteStream.flags))
        try output.write(h)
    }

    static func varint(_ v: UInt64) -> [UInt8] {
        var v = v
        var out: [UInt8] = []
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    /// The block starts with the first byte, so an empty input gives a stream without blocks (like xz).
    private func startBlock() throws {
        let c = CountingWriteStream(output)
        let enc = LZMA2EncodeStream(c, options: options)
        // block header: size, flags (one filter, no sizes), LZMA2 filter with its property
        var h: [UInt8] = [0, 0x00, 0x21, 0x01, enc.dictionaryProperty]
        while (h.count + 4) % 4 != 0 { h.append(0) }
        h[0] = UInt8((h.count + 4) / 4 - 1)
        h.appendLE32(CRC32.checksum(h))
        try output.write(h)
        headerSize = h.count
        counter = c
        encoder = enc
    }

    public func write(_ buffer: UnsafeRawBufferPointer) throws {
        guard buffer.count > 0 else { return }
        if encoder == nil { try startBlock() }
        crc64.update(buffer)
        uncompressed += Int64(buffer.count)
        try encoder!.write(buffer)
    }

    public func finish() throws {
        guard !finished else { return }
        finished = true
        var index: [UInt8] = [0x00]
        if let enc = encoder, let c = counter {
            try enc.finish()
            let compressed = c.count
            let pad = Int((4 - compressed % 4) % 4)
            var tail = [UInt8](repeating: 0, count: pad)
            tail.appendLE64(crc64.value)
            try output.write(tail)
            index += XZWriteStream.varint(1)
            index += XZWriteStream.varint(UInt64(Int64(headerSize) + compressed + 8))
            index += XZWriteStream.varint(UInt64(uncompressed))
        } else {
            index += XZWriteStream.varint(0)
        }
        while index.count % 4 != 0 { index.append(0) }
        index.appendLE32(CRC32.checksum(index))
        try output.write(index)

        var footerBody: [UInt8] = []
        footerBody.appendLE32(UInt32(index.count / 4 - 1))
        footerBody += XZWriteStream.flags
        var footer: [UInt8] = []
        footer.appendLE32(CRC32.checksum(footerBody))
        footer += footerBody
        footer += [0x59, 0x5A]
        try output.write(footer)
    }
}
