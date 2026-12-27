// SPDX-License-Identifier: MIT
// BinzipEngine - Deflate / Deflate64 decoder (RFC 1951), written from the specification.

import Foundation

/// Canonical Huffman decoding table with a single direct lookup level.
/// Entries are `symbol << 4 | codeLength`; 0 marks an unused code.
final class HuffmanTable {
    private(set) var bits = 0
    private(set) var entries: UnsafeMutablePointer<UInt16>
    private var capacity = 2
    static let maxBits = 15

    init() {
        entries = .allocate(capacity: 2)
    }

    deinit { entries.deallocate() }

    /// Builds the table from per-symbol code lengths (LSB-first bit order, as deflate uses).
    func build(_ lengths: UnsafeBufferPointer<UInt8>) throws {
        var count = [Int](repeating: 0, count: 16)
        var maxLen = 0
        for l in lengths where l > 0 {
            count[Int(l)] += 1
            maxLen = max(maxLen, Int(l))
        }
        bits = max(1, maxLen)
        let size = 1 << bits
        if size > capacity {
            entries.deallocate()
            entries = .allocate(capacity: size)
            capacity = size
        }
        entries.initialize(repeating: 0, count: size)
        if maxLen == 0 { return }

        // Over-subscribed code sets are invalid; incomplete ones are allowed.
        var left = 1
        for len in 1...15 {
            left <<= 1
            left -= count[len]
            if left < 0 { throw ArchiveError.corrupt("over-subscribed Huffman code") }
        }

        var next = [Int](repeating: 0, count: 16)
        var code = 0
        for len in 1...15 {
            code = (code + count[len - 1]) << 1
            next[len] = code
        }
        for (sym, l) in lengths.enumerated() where l > 0 {
            let len = Int(l)
            let c = next[len]
            next[len] += 1
            var rev = 0
            var v = c
            for _ in 0..<len {
                rev = (rev << 1) | (v & 1)
                v >>= 1
            }
            let entry = UInt16(sym << 4 | len)
            var i = rev
            while i < size {
                entries[i] = entry
                i += 1 << len
            }
        }
    }

    func build(_ lengths: [UInt8]) throws {
        try lengths.withUnsafeBufferPointer { try build($0) }
    }
}

private let lengthBase: [Int] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59,
                                 67, 83, 99, 115, 131, 163, 195, 227, 258]
private let lengthExtra: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
private let distBase: [Int] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
                               1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577, 32769, 49153]
private let distExtra: [Int] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
                                11, 11, 12, 12, 13, 13, 14, 14]
private let codeLengthOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

/// Pull-model inflater: decompresses a raw deflate stream read from `input`.
public final class InflateStream: ReadStream {
    private let input: ReadStream
    private let deflate64: Bool

    private let inCap = 64 * 1024
    private let inBuf: UnsafeMutableRawBufferPointer
    private var inPos = 0
    private var inEnd = 0
    private var inEOF = false
    private var padBytes = 0

    private var bitBuf: UInt64 = 0
    private var bitCount = 0

    private static let windowSize = 1 << 16
    private static let windowMask = windowSize - 1
    private let window: UnsafeMutablePointer<UInt8>
    private var wpos = 0
    public private(set) var totalOut: Int64 = 0

    private enum State { case header, stored(Int), codes, done }
    private var state: State = .header
    private var lastBlock = false
    private var copyLen = 0
    private var copyDist = 0

    private let dynamicLit = HuffmanTable(), dynamicDist = HuffmanTable(), clTable = HuffmanTable()
    private var lit = InflateStream.fixedLit
    private var dist = InflateStream.fixedDist

    public init(_ input: ReadStream, deflate64: Bool = false) {
        self.input = input
        self.deflate64 = deflate64
        inBuf = .allocate(byteCount: inCap, alignment: 16)
        window = .allocate(capacity: InflateStream.windowSize)
    }

    deinit {
        inBuf.deallocate()
        window.deallocate()
    }

    public var isFinished: Bool {
        if case .done = state { return true }
        return false
    }

    /// Input bytes that were read ahead but belong to whatever follows the deflate stream.
    public func takeUnusedInput() -> [UInt8] {
        var out: [UInt8] = []
        // drop partial byte, then return buffered whole bytes
        let drop = bitCount % 8
        bitBuf >>= UInt64(drop)
        bitCount -= drop
        while bitCount >= 8 {
            out.append(UInt8(bitBuf & 0xFF))
            bitBuf >>= 8
            bitCount -= 8
        }
        if padBytes > 0 { out.removeLast(min(padBytes, out.count)) }
        if inPos < inEnd { out.append(contentsOf: UnsafeRawBufferPointer(rebasing: inBuf[inPos..<inEnd])) }
        inPos = inEnd
        return out
    }

    // MARK: bit input

    private func fillInput() throws {
        inPos = 0
        inEnd = 0
        if inEOF { return }
        let n = try input.read(into: inBuf)
        if n == 0 { inEOF = true }
        inEnd = n
    }

    @inline(__always)
    private func need(_ n: Int) throws {
        if bitCount >= n { return }
        // Requests are at most 16 bits. Preserve any read-ahead for the gzip trailer.
        if inEnd - inPos >= 4 {
            let word = inBuf.loadUnaligned(fromByteOffset: inPos, as: UInt32.self)
            bitBuf |= UInt64(UInt32(littleEndian: word)) << UInt64(bitCount)
            inPos += 4
            bitCount += 32
            return
        }
        while bitCount < n {
            if inPos == inEnd {
                try fillInput()
                if inEnd == 0 {
                    // Allow a little zero padding so table lookups near the end work.
                    padBytes += 1
                    if padBytes > 4 { throw ArchiveError(.truncated, "deflate stream") }
                    bitCount += 8
                    continue
                }
            }
            bitBuf |= UInt64(inBuf[inPos]) << UInt64(bitCount)
            inPos += 1
            bitCount += 8
        }
    }

    @inline(__always)
    private func take(_ n: Int) throws -> Int {
        if n == 0 { return 0 }
        try need(n)
        let v = Int(bitBuf & ((1 << UInt64(n)) - 1))
        bitBuf >>= UInt64(n)
        bitCount -= n
        return v
    }

    @inline(__always)
    private func decode(_ t: HuffmanTable) throws -> Int {
        try need(t.bits)
        let e = Int(t.entries[Int(bitBuf & UInt64((1 << t.bits) - 1))])
        let len = e & 15
        if len == 0 { throw ArchiveError.corrupt("invalid Huffman code") }
        bitBuf >>= UInt64(len)
        bitCount -= len
        return e >> 4
    }

    // MARK: block headers

    // Immutable after construction. No dynamic table ever aliases a fixed one.
    private static let fixedLit: HuffmanTable = {
        var l = [UInt8](repeating: 0, count: 288)
        for i in 0..<144 { l[i] = 8 }
        for i in 144..<256 { l[i] = 9 }
        for i in 256..<280 { l[i] = 7 }
        for i in 280..<288 { l[i] = 8 }
        let table = HuffmanTable()
        try! table.build(l)
        return table
    }()
    private static let fixedDist: HuffmanTable = {
        let table = HuffmanTable()
        try! table.build([UInt8](repeating: 5, count: 32))
        return table
    }()

    private func readDynamicTables() throws {
        let hlit = try take(5) + 257
        let hdist = try take(5) + 1
        let hclen = try take(4) + 4
        if hlit > 288 || hdist > 32 { throw ArchiveError.corrupt("bad dynamic block header") }
        var clen = [UInt8](repeating: 0, count: 19)
        for i in 0..<hclen { clen[codeLengthOrder[i]] = UInt8(try take(3)) }
        try clTable.build(clen)

        var lengths = [UInt8](repeating: 0, count: hlit + hdist)
        var i = 0
        while i < lengths.count {
            let sym = try decode(clTable)
            switch sym {
            case 0...15:
                lengths[i] = UInt8(sym)
                i += 1
            case 16:
                if i == 0 { throw ArchiveError.corrupt("repeat without previous length") }
                let prev = lengths[i - 1]
                let r = 3 + (try take(2))
                if i + r > lengths.count { throw ArchiveError.corrupt("code lengths overflow") }
                for _ in 0..<r { lengths[i] = prev; i += 1 }
            case 17, 18:
                let r = sym == 17 ? 3 + (try take(3)) : 11 + (try take(7))
                if i + r > lengths.count { throw ArchiveError.corrupt("code lengths overflow") }
                i += r
            default:
                throw ArchiveError.corrupt("bad code length symbol")
            }
        }
        if lengths[256] == 0 { throw ArchiveError.corrupt("missing end-of-block code") }
        lit = dynamicLit
        dist = dynamicDist
        try lit.build(Array(lengths[0..<hlit]))
        try dist.build(Array(lengths[hlit...]))
    }

    // RFC 1951 needs at most 48 bits for one complete length/distance
    // pair (15 + 5 + 15 + 13), and produces at most 258 bytes. In the
    // interior of a buffer we can decode the pair with a single refill.
    // Leave partial reads, the history ring and Deflate64 to the general path.
    private func decodeBuffered(_ base: UnsafeMutablePointer<UInt8>, _ cap: Int, _ start: Int) throws -> Int {
        let literals = lit.entries, distances = dist.entries
        let lmask: UInt64 = (1 << lit.bits) - 1, dmask: UInt64 = (1 << dist.bits) - 1
        var bits = bitBuf, have = bitCount, cursor = inPos, pos = start
        while cap - pos >= 258 && inEnd - cursor >= 8 {
            if have < 48 {
                let word = inBuf.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                bits |= UInt64(littleEndian: word) << have
                let bytes = 7 - (have >> 3)
                cursor += bytes
                have += bytes << 3
            }
            let code = Int(literals[Int(bits & lmask)])
            guard code != 0 else { throw ArchiveError.corrupt("invalid Huffman code") }
            bits >>= code & 15
            have -= code & 15
            let symbol = code >> 4
            if symbol < 256 {
                base[pos] = UInt8(truncatingIfNeeded: symbol)
                pos += 1
                continue
            }
            if symbol == 256 { state = .header; break }
            let li = symbol - 257
            guard li < 29 else { throw ArchiveError.corrupt("invalid length symbol") }
            let lbits = lengthExtra[li]
            let length = lengthBase[li] + Int(bits & ((1 << lbits) - 1))
            bits >>= lbits
            have -= lbits
            let dc = Int(distances[Int(bits & dmask)])
            let ds = dc >> 4
            guard dc != 0 && ds < 30 else { throw ArchiveError.corrupt("invalid distance code") }
            bits >>= dc & 15
            have -= dc & 15
            let dbits = distExtra[ds]
            let d = distBase[ds] + Int(bits & ((1 << dbits) - 1))
            bits >>= dbits
            have -= dbits
            if d <= pos && d >= length {
                (base + pos).update(from: base + (pos - d), count: length)
            } else if d == 1 && pos > 0 {
                (base + pos).update(repeating: base[pos - 1], count: length)
            } else {
                guard d <= wpos + pos else { throw ArchiveError.corrupt("distance too far back") }
                copyLen = length
                copyDist = d
                break
            }
            pos += length
        }
        // The high partial byte belongs to the next refill, not the trailer.
        bitBuf = bits & ((1 << have) - 1)
        bitCount = have
        inPos = cursor
        return pos
    }

    // MARK: ReadStream

    public func read(into out: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let base = out.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let cap = out.count
        var produced = 0
        let w = window
        let mask = InflateStream.windowMask

        outer: while produced < cap {
            if copyLen > 0 {
                let n = min(copyLen, cap - produced)
                // Only the prefix outside this read lives in the history ring.
                // Once the output contains a whole period, double it in-place.
                let end = produced + n
                if copyDist > produced {
                    let past = min(n, copyDist - produced)
                    let src = (wpos + produced - copyDist) & mask
                    let first = min(past, Self.windowSize - src)
                    (base + produced).update(from: w + src, count: first)
                    if first < past { (base + produced + first).update(from: w, count: past - first) }
                    produced += past
                }
                if produced < end {
                    let src = produced - copyDist
                    if copyDist == 1 {
                        (base + produced).update(repeating: base[src], count: end - produced)
                    } else {
                        repeat {
                            let size = min(produced - src, end - produced)
                            (base + produced).update(from: base + src, count: size)
                            produced += size
                        } while produced < end
                    }
                    produced = end
                }
                copyLen -= n
                continue
            }

            switch state {
            case .done:
                break outer

            case .header:
                if lastBlock {
                    state = .done
                    if padBytes * 8 > bitCount { throw ArchiveError(.truncated, "deflate stream") }
                    continue
                }
                lastBlock = try take(1) == 1
                switch try take(2) {
                case 0:
                    let drop = bitCount % 8
                    bitBuf >>= UInt64(drop)
                    bitCount -= drop
                    let len = try take(16)
                    let nlen = try take(16)
                    if len != (~nlen & 0xFFFF) { throw ArchiveError.corrupt("stored block length check failed") }
                    state = .stored(len)
                case 1:
                    lit = Self.fixedLit
                    dist = Self.fixedDist
                    state = .codes
                case 2:
                    try readDynamicTables()
                    state = .codes
                default:
                    throw ArchiveError.corrupt("invalid block type")
                }

            case .stored(var remaining):
                while remaining > 0 && produced < cap {
                    if bitCount >= 8 {
                        base[produced] = UInt8(truncatingIfNeeded: bitBuf)
                        bitBuf >>= 8
                        bitCount -= 8
                        produced += 1
                        remaining -= 1
                        continue
                    }
                    if inPos == inEnd {
                        try fillInput()
                        if inEnd == 0 { throw ArchiveError(.truncated, "stored block") }
                    }
                    let n = min(remaining, cap - produced, inEnd - inPos)
                    (out.baseAddress! + produced).copyMemory(from: inBuf.baseAddress! + inPos, byteCount: n)
                    inPos += n
                    produced += n
                    remaining -= n
                }
                state = remaining == 0 ? .header : .stored(remaining)

            case .codes:
                while produced < cap {
                    if !deflate64 && cap - produced >= 258 && inEnd - inPos >= 8 {
                        produced = try decodeBuffered(base, cap, produced)
                        continue outer
                    }
                    let sym = try decode(lit)
                    if sym < 256 {
                        base[produced] = UInt8(sym)
                        produced += 1
                        continue
                    }
                    if sym == 256 {
                        state = .header
                        continue outer
                    }
                    let li = sym - 257
                    if li >= 29 { throw ArchiveError.corrupt("invalid length symbol") }
                    let length: Int
                    if li == 28 && deflate64 {
                        length = 3 + (try take(16))
                    } else {
                        length = lengthBase[li] + (try take(lengthExtra[li]))
                    }
                    let ds = try decode(dist)
                    if ds >= (deflate64 ? 32 : 30) { throw ArchiveError.corrupt("invalid distance symbol") }
                    let d = distBase[ds] + (try take(distExtra[ds]))
                    if d > wpos + produced { throw ArchiveError.corrupt("distance too far back") }
                    copyLen = length
                    copyDist = d
                    continue outer
                }
            }
        }
        if !isFinished && produced > 0 {
            let keep = min(Self.windowSize, produced)
            let start = (wpos + produced - keep) & mask
            let first = min(keep, Self.windowSize - start)
            (w + start).update(from: base + (produced - keep), count: first)
            if first < keep { w.update(from: base + (produced - keep + first), count: keep - first) }
        }
        wpos += produced
        totalOut += Int64(produced)
        return produced
    }
}

public enum Inflate {
    /// One-shot helper for small buffers.
    public static func decompress(_ data: [UInt8], deflate64: Bool = false) throws -> [UInt8] {
        try InflateStream(MemoryReadStream(data), deflate64: deflate64).readAll()
    }
}
