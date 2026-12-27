// SPDX-License-Identifier: MIT
// BinzipEngine - LZMA and LZMA2 decoders, written from the published format description
// (range coder, literal/match/rep state machine, LZMA2 chunk framing).

import Foundation

/// Byte reader with exact consumption accounting (needed for LZMA2 chunk boundaries).
final class ByteInput {
    private let input: ReadStream
    private var buf = [UInt8](repeating: 0, count: 64 * 1024)
    private var pos = 0
    private var end = 0
    private(set) var consumed: Int64 = 0

    init(_ input: ReadStream) { self.input = input }

    @inline(__always)
    func byte() throws -> UInt8 {
        if pos == end {
            end = try buf.withUnsafeMutableBytes { try input.read(into: $0) }
            pos = 0
            if end == 0 { throw ArchiveError(.truncated, "LZMA input") }
        }
        let b = buf[pos]
        pos += 1
        consumed += 1
        return b
    }

    func bytes(_ n: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: n)
        try bytes.withUnsafeMutableBytes { try read(into: $0) }
        return bytes
    }

    func read(into destination: UnsafeMutableRawBufferPointer) throws {
        var done = 0
        while done < destination.count {
            if pos == end {
                end = try buf.withUnsafeMutableBytes { try input.read(into: $0) }
                pos = 0
                if end == 0 { throw ArchiveError(.truncated, "LZMA input") }
            }
            let count = min(destination.count - done, end - pos)
            buf.withUnsafeBytes { source in
                (destination.baseAddress! + done).copyMemory(from: source.baseAddress! + pos, byteCount: count)
            }
            pos += count
            done += count
            consumed += Int64(count)
        }
    }

    /// Bytes buffered but not consumed (for containers that continue after the codec).
    func remainingBuffered() -> [UInt8] { Array(buf[pos..<end]) }
}

struct RangeDecoder {
    var range: UInt32 = 0xFFFF_FFFF
    var code: UInt32 = 0
    let input: ByteInput

    init(_ input: ByteInput) { self.input = input }

    mutating func start() throws {
        range = 0xFFFF_FFFF
        code = 0
        let first = try input.byte()
        if first != 0 { throw ArchiveError.corrupt("LZMA range coder init") }
        for _ in 0..<4 { code = (code << 8) | UInt32(try input.byte()) }
        if code == range { throw ArchiveError.corrupt("LZMA range coder init") }
    }

    var isFinishedOK: Bool { code == 0 }

    @inline(__always)
    mutating func normalize() throws {
        if range < (1 << 24) {
            range <<= 8
            code = (code << 8) | UInt32(try input.byte())
        }
    }

    @inline(__always)
    mutating func bit(_ p: inout UInt16) throws -> Int {
        let bound = (range >> 11) &* UInt32(p)
        // Select the interval and probability update with a single comparison.
        // Arithmetic right shift gives (31 - p) >> 5 == -(p >> 5).
        let lower: UInt32 = code < bound ? .max : 0
        range = (bound & lower) | ((range &- bound) & ~lower)
        code &-= bound & ~lower
        let target = 31 &+ ((2048 - 31) & Int(lower))
        p = UInt16(truncatingIfNeeded: Int(p) &+ ((target &- Int(p)) >> 5))
        try normalize()
        return Int(lower &+ 1)
    }

    @inline(__always)
    mutating func direct(_ count: Int) throws -> UInt32 {
        var res: UInt32 = 0
        for _ in 0..<count {
            range >>= 1
            code &-= range
            let t = 0 &- (code >> 31)
            code &+= range & t
            if code == range { throw ArchiveError.corrupt("LZMA direct bits") }
            try normalize()
            res = (res << 1) &+ (t &+ 1)
        }
        return res
    }
}

private struct BitTree {
    var probs: [UInt16]
    let bits: Int
    init(_ bits: Int) {
        self.bits = bits
        probs = [UInt16](repeating: 1024, count: 1 << bits)
    }
    mutating func reset() { for i in 0..<probs.count { probs[i] = 1024 } }

    mutating func decode(_ rc: inout RangeDecoder) throws -> Int {
        var m = 1
        for _ in 0..<bits { m = (m << 1) + (try rc.bit(&probs[m])) }
        return m - (1 << bits)
    }

    mutating func decodeReverse(_ rc: inout RangeDecoder) throws -> Int {
        var m = 1, sym = 0
        for i in 0..<bits {
            let b = try rc.bit(&probs[m])
            m = (m << 1) + b
            sym |= b << i
        }
        return sym
    }
}

private struct LengthDecoder {
    var choice: UInt16 = 1024
    var choice2: UInt16 = 1024
    var low = [BitTree](repeating: BitTree(3), count: 16)
    var mid = [BitTree](repeating: BitTree(3), count: 16)
    var high = BitTree(8)

    mutating func reset() {
        choice = 1024; choice2 = 1024
        for i in 0..<16 { low[i].reset(); mid[i].reset() }
        high.reset()
    }

    mutating func decode(_ rc: inout RangeDecoder, posState: Int) throws -> Int {
        if try rc.bit(&choice) == 0 { return try low[posState].decode(&rc) }
        if try rc.bit(&choice2) == 0 { return 8 + (try mid[posState].decode(&rc)) }
        return 16 + (try high.decode(&rc))
    }
}

/// LZMA decoding engine with an output dictionary. Used directly by `.lzma`/ZIP/7z and by LZMA2.
final class LZMACore {
    // dictionary (circular)
    private(set) var dict: [UInt8]
    private var dictSize: Int
    private var dictPos = 0
    private(set) var totalPos: Int64 = 0

    private var lc = 3, lp = 0, pb = 2
    private var literalProbs: [UInt16] = []
    private var isMatch = [UInt16](repeating: 1024, count: 192)
    private var isRep = [UInt16](repeating: 1024, count: 12)
    private var isRepG0 = [UInt16](repeating: 1024, count: 12)
    private var isRepG1 = [UInt16](repeating: 1024, count: 12)
    private var isRepG2 = [UInt16](repeating: 1024, count: 12)
    private var isRep0Long = [UInt16](repeating: 1024, count: 192)
    private var posSlot = [BitTree](repeating: BitTree(6), count: 4)
    private var posSpecial = [UInt16](repeating: 1024, count: 115)
    private var align = BitTree(4)
    private var lenDec = LengthDecoder()
    private var repLenDec = LengthDecoder()

    private var state = 0
    private var rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0
    private(set) var pendingLen = 0
    private(set) var sawEndMarker = false

    init(dictSize: Int) {
        self.dictSize = max(dictSize, 4096)
        dict = [UInt8](repeating: 0, count: self.dictSize)
    }

    func setProperties(lc: Int, lp: Int, pb: Int) throws {
        guard lc <= 8, lp <= 4, pb <= 4 else { throw ArchiveError.corrupt("LZMA properties") }
        self.lc = lc; self.lp = lp; self.pb = pb
        literalProbs = [UInt16](repeating: 1024, count: 0x300 << (lc + lp))
    }

    func setProperties(byte d: UInt8) throws {
        var v = Int(d)
        guard v < 9 * 5 * 5 else { throw ArchiveError.corrupt("LZMA properties byte") }
        let lc = v % 9; v /= 9
        let lp = v % 5
        let pb = v / 5
        try setProperties(lc: lc, lp: lp, pb: pb)
    }

    func resetDictionary() {
        dictPos = 0
        totalPos = 0
    }

    func resetState() {
        for i in 0..<literalProbs.count { literalProbs[i] = 1024 }
        for i in 0..<192 { isMatch[i] = 1024; isRep0Long[i] = 1024 }
        for i in 0..<12 { isRep[i] = 1024; isRepG0[i] = 1024; isRepG1[i] = 1024; isRepG2[i] = 1024 }
        for i in 0..<4 { posSlot[i].reset() }
        for i in 0..<115 { posSpecial[i] = 1024 }
        align.reset()
        lenDec.reset()
        repLenDec.reset()
        state = 0
        rep0 = 0; rep1 = 0; rep2 = 0; rep3 = 0
        pendingLen = 0
    }

    /// Writes uncompressed bytes into the dictionary (LZMA2 stored chunks).
    func putUncompressed(_ bytes: UnsafeRawBufferPointer, into out: UnsafeMutablePointer<UInt8>) {
        guard let source = bytes.baseAddress else { return }
        UnsafeMutableRawPointer(out).copyMemory(from: source, byteCount: bytes.count)
        remember(bytes)
    }

    /// Remember a span already placed in the caller's output buffer.
    func remember(_ bytes: UnsafeRawBufferPointer) {
        guard let source = bytes.baseAddress else { return }
        // Skip bytes that would be overwritten within this call, advancing
        // the ring as if each byte had been written at totalPos % dictSize.
        var done = max(0, bytes.count - dictSize)
        var position = done == 0 ? dictPos : (dictPos + done) % dictSize
        dict.withUnsafeMutableBytes { destination in
            while done < bytes.count {
                let count = min(bytes.count - done, dictSize - position)
                destination.baseAddress!.advanced(by: position).copyMemory(
                    from: source.advanced(by: done), byteCount: count)
                position += count
                done += count
                if position == dictSize { position = 0 }
            }
        }
        dictPos = position
        totalPos += Int64(bytes.count)
    }

    @inline(__always)
    private func byteAt(_ distance: Int, _ out: UnsafeMutablePointer<UInt8>, _ n: Int) -> UInt8 {
        var index = n - distance
        if index >= 0 { return out[index] }
        index += dictPos
        if index < 0 { index += dictSize }
        return dict[index]
    }

    // Only the prefix that predates this read still lives in the ring.
    // Copy a full period, then double it for self-overlapping matches.
    private func copyMatch(_ out: UnsafeMutablePointer<UInt8>, at offset: Int, count: Int, distance: Int) {
        let end = offset + count
        var n = offset
        if distance > n {
            let past = min(count, distance - n)
            var start = dictPos - (distance - n)
            if start < 0 { start += dictSize }
            let first = min(past, dictSize - start)
            dict.withUnsafeBufferPointer { src in
                (out + n).update(from: src.baseAddress! + start, count: first)
                if first < past { (out + n + first).update(from: src.baseAddress!, count: past - first) }
            }
            n += past
        }
        if n == end { return }
        if distance == 1 {
            (out + n).update(repeating: out[n - 1], count: end - n)
            return
        }
        let src = n - distance
        repeat {
            let amount = min(n - src, end - n)
            (out + n).update(from: out + src, count: amount)
            n += amount
        } while n < end
    }

    /// Decodes until `limit` bytes were appended to `out`, the end marker is seen, or
    /// `outputLimit` total bytes for this stream were produced.
    func decode(_ rc: inout RangeDecoder, into out: UnsafeMutablePointer<UInt8>, capacity: Int, remaining: Int64?) throws -> Int {
        var n = 0
        let pbMask = (1 << pb) - 1
        let lpMask = (1 << lp) - 1

        let limit = Int(min(Int64(capacity), remaining ?? Int64.max))
        let startPosition = totalPos
        while n < limit {
            if pendingLen > 0 {
                let count = min(pendingLen, limit - n)
                copyMatch(out, at: n, count: count, distance: rep0 + 1)
                n += count
                pendingLen -= count
                continue
            }
            if sawEndMarker { break }

            let position = startPosition + Int64(n)
            let posState = Int(position) & pbMask
            if try rc.bit(&isMatch[(state << 4) + posState]) == 0 {
                // literal
                let prev = position > 0 ? Int(byteAt(1, out, n)) : 0
                let base = 0x300 * (((Int(position) & lpMask) << lc) + (prev >> (8 - lc)))
                var sym = 1
                if state >= 7 {
                    var matchByte = Int(byteAt(rep0 + 1, out, n))
                    while sym < 0x100 {
                        let matchBit = (matchByte >> 7) & 1
                        matchByte <<= 1
                        let b = try rc.bit(&literalProbs[base + ((1 + matchBit) << 8) + sym])
                        sym = (sym << 1) | b
                        if matchBit != b { break }
                    }
                }
                while sym < 0x100 { sym = (sym << 1) | (try rc.bit(&literalProbs[base + sym])) }
                out[n] = UInt8(sym - 0x100)
                n += 1
                state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
                continue
            }

            var len: Int
            if try rc.bit(&isRep[state]) != 0 {
                if position == 0 { throw ArchiveError.corrupt("LZMA rep at start") }
                if try rc.bit(&isRepG0[state]) == 0 {
                    if try rc.bit(&isRep0Long[(state << 4) + posState]) == 0 {
                        state = state < 7 ? 9 : 11
                        out[n] = byteAt(rep0 + 1, out, n)
                        n += 1
                        continue
                    }
                } else {
                    let dist: Int
                    if try rc.bit(&isRepG1[state]) == 0 {
                        dist = rep1
                    } else {
                        if try rc.bit(&isRepG2[state]) == 0 {
                            dist = rep2
                        } else {
                            dist = rep3
                            rep3 = rep2
                        }
                        rep2 = rep1
                    }
                    rep1 = rep0
                    rep0 = dist
                }
                len = try repLenDec.decode(&rc, posState: posState)
                state = state < 7 ? 8 : 11
            } else {
                rep3 = rep2; rep2 = rep1; rep1 = rep0
                len = try lenDec.decode(&rc, posState: posState)
                state = state < 7 ? 7 : 10
                let lenState = min(len, 3)
                let slot = try posSlot[lenState].decode(&rc)
                if slot < 4 {
                    rep0 = slot
                } else {
                    let numDirect = (slot >> 1) - 1
                    var dist = (2 | (slot & 1)) << numDirect
                    if slot < 14 {
                        // reverse bit tree in posSpecial starting at dist - slot
                        var m = 1
                        let base = dist - slot
                        for i in 0..<numDirect {
                            let b = try rc.bit(&posSpecial[base + m])
                            m = (m << 1) + b
                            dist |= b << i
                        }
                    } else {
                        dist += Int(try rc.direct(numDirect - 4)) << 4
                        dist += try align.decodeReverse(&rc)
                    }
                    rep0 = dist
                    if rep0 == 0xFFFF_FFFF {
                        sawEndMarker = true
                        break
                    }
                }
                if Int64(rep0) >= position || rep0 >= dictSize {
                    throw ArchiveError.corrupt("LZMA distance beyond dictionary")
                }
            }
            pendingLen = len + 2
        }
        remember(UnsafeRawBufferPointer(start: out, count: n))
        return n
    }
}

/// Raw LZMA stream (properties given separately, as in ZIP and 7z).
public final class LZMADecodeStream: ReadStream {
    private let input: ByteInput
    private var rc: RangeDecoder
    private let core: LZMACore
    private var remaining: Int64?
    private var started = false

    /// properties: 5 bytes (lc/lp/pb byte + 32-bit dictionary size).
    public init(_ stream: ReadStream, properties: [UInt8], uncompressedSize: Int64?) throws {
        guard properties.count >= 5 else { throw ArchiveError.corrupt("LZMA properties") }
        input = ByteInput(stream)
        rc = RangeDecoder(input)
        let dictSize = Int(le32(properties, 1))
        core = LZMACore(dictSize: max(4096, min(dictSize, 1 << 30)))
        try core.setProperties(byte: properties[0])
        core.resetState()
        remaining = (uncompressedSize ?? -1) >= 0 ? uncompressedSize : nil
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if !started {
            started = true
            try rc.start()
        }
        if let r = remaining, r <= 0 { return 0 }
        let n = try core.decode(&rc, into: buffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                capacity: buffer.count, remaining: remaining)
        if let r = remaining { remaining = r - Int64(n) }
        if n == 0 && remaining != nil && remaining! > 0 && core.sawEndMarker {
            throw ArchiveError(.truncated, "LZMA stream ended early")
        }
        return n
    }
}

/// `.lzma` (LZMA-alone) file: 13 byte header followed by an LZMA stream.
public enum LZMAAlone {
    public static func open(_ stream: ReadStream) throws -> ReadStream {
        let header = try stream.readExactly(13)
        let size = Int64(bitPattern: le64(header, 5))
        return try LZMADecodeStream(stream, properties: Array(header[0..<5]), uncompressedSize: size == -1 ? nil : size)
    }
}

/// LZMA2 stream (7z, xz).
public final class LZMA2DecodeStream: ReadStream {
    private let input: ByteInput
    private var rc: RangeDecoder
    private let core: LZMACore
    private var chunkUnpacked = 0
    private var chunkPackedStart: Int64 = 0
    private var chunkPacked = 0
    private var chunkIsLZMA = false
    private var storedRemaining = 0
    private var finished = false
    private var needProps = true
    private var needDictReset = true

    public init(_ stream: ReadStream, dictionarySize: Int) {
        input = ByteInput(stream)
        rc = RangeDecoder(input)
        core = LZMACore(dictSize: max(4096, min(dictionarySize, 1 << 30)))
    }

    /// Dictionary size from the 1-byte LZMA2 property.
    public static func dictionarySize(property p: UInt8) throws -> Int {
        guard p <= 40 else { throw ArchiveError.corrupt("LZMA2 dictionary property") }
        if p == 40 { return Int(UInt32.max) }
        return (2 | Int(p & 1)) << (Int(p) / 2 + 11)
    }

    private func nextChunk() throws -> Bool {
        let control = try input.byte()
        if control == 0 { finished = true; return false }
        if control == 1 || control == 2 {
            if control == 1 { core.resetDictionary(); needDictReset = false }
            else if needDictReset { throw ArchiveError.corrupt("LZMA2 missing dictionary reset") }
            storedRemaining = (Int(try input.byte()) << 8 | Int(try input.byte())) + 1
            chunkIsLZMA = false
            return true
        }
        guard control >= 0x80 else { throw ArchiveError.corrupt("LZMA2 control byte") }
        chunkUnpacked = ((Int(control) & 0x1F) << 16 | Int(try input.byte()) << 8 | Int(try input.byte())) + 1
        chunkPacked = (Int(try input.byte()) << 8 | Int(try input.byte())) + 1
        let mode = (Int(control) >> 5) & 3
        if mode == 3 { core.resetDictionary(); needDictReset = false }
        else if needDictReset { throw ArchiveError.corrupt("LZMA2 missing dictionary reset") }
        if mode >= 2 {
            try core.setProperties(byte: try input.byte())
            needProps = false
        } else if needProps {
            throw ArchiveError.corrupt("LZMA2 missing properties")
        }
        if mode >= 1 { core.resetState() }
        chunkPackedStart = input.consumed
        try rc.start()
        chunkIsLZMA = true
        return true
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let out = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        var n = 0
        while n < buffer.count && !finished {
            if storedRemaining > 0 {
                let k = min(buffer.count - n, storedRemaining)
                let stored = UnsafeMutableRawBufferPointer(start: out + n, count: k)
                try input.read(into: stored)
                core.remember(UnsafeRawBufferPointer(stored))
                storedRemaining -= k
                n += k
                continue
            }
            if chunkIsLZMA && chunkUnpacked > 0 {
                let got = try core.decode(&rc, into: out + n, capacity: buffer.count - n, remaining: Int64(chunkUnpacked))
                chunkUnpacked -= got
                n += got
                if chunkUnpacked == 0 {
                    if core.pendingLen > 0 { throw ArchiveError.corrupt("LZMA2 match crosses chunk") }
                    let used = Int(input.consumed - chunkPackedStart)
                    if used > chunkPacked { throw ArchiveError.corrupt("LZMA2 packed size") }
                    for _ in used..<chunkPacked { _ = try input.byte() }
                    chunkIsLZMA = false
                }
                if got == 0 && chunkUnpacked > 0 { throw ArchiveError.corrupt("LZMA2 chunk stalled") }
                continue
            }
            if try !nextChunk() { break }
        }
        return n
    }

    /// Input bytes read ahead past the end of the LZMA2 stream.
    func remainingBuffered() -> [UInt8] { input.remainingBuffered() }
    var inputConsumed: Int64 { input.consumed }
}
