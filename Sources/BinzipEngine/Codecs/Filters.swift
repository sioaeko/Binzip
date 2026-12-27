// SPDX-License-Identifier: MIT
// BinzipEngine - branch converters (BCJ) and delta filter used by 7z and xz.
// Each decoder is a ReadStream that converts data produced by an inner stream.

import Foundation

/// Base class for in-place converting filters that may need to hold back a few bytes.
class ConvertingStream: ReadStream {
    let base: ReadStream
    private var buf = [UInt8](repeating: 0, count: 64 * 1024 + 16)
    private var start = 0       // converted bytes ready in [start, ready)
    private var ready = 0
    private var filled = 0      // total valid bytes in buf
    private var eof = false

    init(_ base: ReadStream) { self.base = base }

    /// Converts buf[0..<count] in place; returns how many bytes are final. `last` is true at EOF.
    func convert(_ p: UnsafeMutablePointer<UInt8>, _ count: Int, last: Bool) -> Int { count }

    func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        while start == ready {
            // move unconverted tail to front
            let tail = filled - ready
            if tail > 0 && ready > 0 {
                buf.withUnsafeMutableBytes { $0.baseAddress!.copyMemory(from: $0.baseAddress! + ready, byteCount: tail) }
            }
            filled = tail
            start = 0
            ready = 0
            if eof {
                if filled == 0 { return 0 }
                ready = buf.withUnsafeMutableBufferPointer { convert($0.baseAddress!, filled, last: true) }
                ready = filled
                continue
            }
            let n = try buf.withUnsafeMutableBytes { try base.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[filled..<(64 * 1024)])) }
            if n == 0 { eof = true; continue }
            filled += n
            ready = buf.withUnsafeMutableBufferPointer { convert($0.baseAddress!, filled, last: false) }
        }
        let n = min(out.count, ready - start)
        buf.withUnsafeBytes { out.baseAddress!.copyMemory(from: $0.baseAddress! + start, byteCount: n) }
        start += n
        return n
    }
}

/// x86 BCJ decoder: converts absolute CALL/JMP targets (E8/E9) back to relative.
final class BCJX86DecodeStream: ConvertingStream {
    private var nowPos: UInt32
    private var prevPos: UInt32 = UInt32(bitPattern: -5)
    private var prevMask: UInt32 = 0

    init(_ base: ReadStream, startOffset: UInt32 = 0) {
        nowPos = startOffset
        super.init(base)
    }

    private static let allowed: [Bool] = [true, true, true, false, true, false, false, false]
    private static let bitNumber: [UInt32] = [0, 1, 2, 2, 3, 3, 3, 3]

    @inline(__always) private static func isMSByte(_ b: UInt8) -> Bool { b == 0 || b == 0xFF }

    override func convert(_ data: UnsafeMutablePointer<UInt8>, _ size: Int, last: Bool) -> Int {
        if size < 5 { return last ? size : 0 }
        if nowPos &- prevPos > 5 { prevPos = nowPos &- 5 }
        let limit = size - 5
        var pos = 0
        while pos <= limit {
            var b = data[pos]
            if b != 0xE8 && b != 0xE9 {
                pos += 1
                continue
            }
            let offset = nowPos &+ UInt32(pos) &- prevPos
            prevPos = nowPos &+ UInt32(pos)
            if offset > 5 {
                prevMask = 0
            } else {
                for _ in 0..<offset {
                    prevMask &= 0x77
                    prevMask <<= 1
                }
            }
            b = data[pos + 4]
            if BCJX86DecodeStream.isMSByte(b) && BCJX86DecodeStream.allowed[Int((prevMask >> 1) & 7)] && (prevMask >> 1) < 0x10 {
                var src = UInt32(b) << 24 | UInt32(data[pos + 3]) << 16 | UInt32(data[pos + 2]) << 8 | UInt32(data[pos + 1])
                var dest: UInt32
                while true {
                    dest = src &- (nowPos &+ UInt32(pos) &+ 5)
                    if prevMask == 0 { break }
                    let i = BCJX86DecodeStream.bitNumber[Int((prevMask >> 1) & 7)] * 8
                    b = UInt8(truncatingIfNeeded: dest >> (24 - i))
                    if !BCJX86DecodeStream.isMSByte(b) { break }
                    src = dest ^ ((1 << (32 - i)) &- 1)
                }
                data[pos + 4] = ((dest >> 24) & 1) != 0 ? 0xFF : 0x00
                data[pos + 3] = UInt8(truncatingIfNeeded: dest >> 16)
                data[pos + 2] = UInt8(truncatingIfNeeded: dest >> 8)
                data[pos + 1] = UInt8(truncatingIfNeeded: dest)
                pos += 5
                prevMask = 0
            } else {
                pos += 1
                prevMask |= 1
                if BCJX86DecodeStream.isMSByte(b) { prevMask |= 0x10 }
            }
        }
        let done = last ? size : pos
        nowPos &+= UInt32(done)
        return done
    }
}

/// ARM64 BCJ decoder (BL and ADRP instructions).
final class BCJARM64DecodeStream: ConvertingStream {
    private var pc: UInt32 = 0

    override func convert(_ data: UnsafeMutablePointer<UInt8>, _ size: Int, last: Bool) -> Int {
        var i = 0
        while i + 4 <= size {
            var ins = UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
            let p = pc &+ UInt32(i)
            if (ins >> 26) == 0x25 { // BL
                let src = ins & 0x03FF_FFFF
                ins = 0x9400_0000 | ((src &- (p >> 2)) & 0x03FF_FFFF)
            } else if (ins & 0x9F00_0000) == 0x9000_0000 { // ADRP
                let src = ((ins >> 29) & 3) | ((ins >> 3) & 0x001F_FFFC)
                if ((src &+ 0x0002_0000) & 0x001C_0000) == 0 {
                    let dest = src &- (p >> 12)
                    ins &= 0x9000_001F
                    ins |= (dest & 3) << 29
                    ins |= (dest & 0x0003_FFFC) << 3
                    ins |= (0 &- (dest & 0x0002_0000)) & 0x00E0_0000
                }
            }
            data[i] = UInt8(ins & 0xFF); data[i + 1] = UInt8((ins >> 8) & 0xFF)
            data[i + 2] = UInt8((ins >> 16) & 0xFF); data[i + 3] = UInt8(ins >> 24)
            i += 4
        }
        let done = last ? size : i
        pc &+= UInt32(i)
        return done
    }
}

/// ARM (little endian) BL converter.
final class BCJARMDecodeStream: ConvertingStream {
    private var pc: UInt32 = 0
    override func convert(_ data: UnsafeMutablePointer<UInt8>, _ size: Int, last: Bool) -> Int {
        var i = 0
        while i + 4 <= size {
            if data[i + 3] == 0xEB {
                let src = UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16
                let dest = ((src << 2) &- (pc &+ UInt32(i) &+ 8)) >> 2
                data[i] = UInt8(dest & 0xFF); data[i + 1] = UInt8((dest >> 8) & 0xFF); data[i + 2] = UInt8((dest >> 16) & 0xFF)
            }
            i += 4
        }
        pc &+= UInt32(i)
        return last ? size : i
    }
}

/// Delta filter decoder.
final class DeltaDecodeStream: ReadStream {
    private let base: ReadStream
    private let distance: Int
    private var history = [UInt8](repeating: 0, count: 256)
    private var pos = 0

    init(_ base: ReadStream, distance: Int) {
        self.base = base
        self.distance = max(1, min(256, distance))
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = try base.read(into: buffer)
        let p = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        for i in 0..<n {
            let v = p[i] &+ history[(pos - distance + 256) & 255]
            history[pos & 255] = v
            p[i] = v
            pos += 1
        }
        return n
    }
}

/// BCJ2 decoder (7z): x86 branch converter with separate CALL / JUMP target streams and a
/// range coded selector stream.
final class BCJ2DecodeStream: ReadStream {
    private let main: ByteInput
    private let call: ByteInput
    private let jump: ByteInput
    private let rc: ByteInput
    private var range: UInt32 = 0xFFFF_FFFF
    private var code: UInt32 = 0
    private var probs = [UInt16](repeating: 1024, count: 258)
    private var prevByte: UInt8 = 0
    private var outPos: UInt32 = 0
    private var remaining: Int64
    private var pending: [UInt8] = []
    private var started = false

    init(main: ReadStream, call: ReadStream, jump: ReadStream, rangeCoded: ReadStream, outSize: Int64) {
        self.main = ByteInput(main)
        self.call = ByteInput(call)
        self.jump = ByteInput(jump)
        self.rc = ByteInput(rangeCoded)
        remaining = outSize
    }

    private func decodeBit(_ i: Int) throws -> Bool {
        let bound = (range >> 11) &* UInt32(probs[i])
        let bit: Bool
        if code < bound {
            range = bound
            probs[i] &+= (2048 - probs[i]) >> 5
            bit = false
        } else {
            range &-= bound
            code &-= bound
            probs[i] &-= probs[i] >> 5
            bit = true
        }
        if range < (1 << 24) {
            range <<= 8
            code = (code << 8) | UInt32(try rc.byte())
        }
        return bit
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if !started {
            started = true
            for _ in 0..<5 { code = (code << 8) | UInt32(try rc.byte()) }
        }
        let out = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        var n = 0
        while n < buffer.count && remaining > 0 {
            if !pending.isEmpty {
                out[n] = pending.removeFirst()
                n += 1
                remaining -= 1
                continue
            }
            let b: UInt8
            do { b = try main.byte() } catch { if n > 0 { break }; throw error }
            out[n] = b
            n += 1
            remaining -= 1
            outPos &+= 1
            let isJ = (b & 0xFE) == 0xE8 || (prevByte == 0x0F && (b & 0xF0) == 0x80)
            if !isJ {
                prevByte = b
                continue
            }
            let probIndex = b == 0xE8 ? Int(prevByte) : (b == 0xE9 ? 256 : 257)
            if try decodeBit(probIndex) {
                let s = b == 0xE8 ? call : jump
                let src = UInt32(try s.byte()) << 24 | UInt32(try s.byte()) << 16 | UInt32(try s.byte()) << 8 | UInt32(try s.byte())
                let dest = src &- (outPos &+ 4)
                pending = [UInt8(dest & 0xFF), UInt8((dest >> 8) & 0xFF), UInt8((dest >> 16) & 0xFF), UInt8(dest >> 24)]
                outPos &+= 4
                prevByte = UInt8(dest >> 24)
            } else {
                prevByte = b
            }
        }
        return n
    }
}
