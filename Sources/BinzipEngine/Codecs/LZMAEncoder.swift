// SPDX-License-Identifier: MIT
// BinzipEngine - LZMA encoder with LZMA2 chunk framing, written from the published format
// description: range encoder, literal / match / rep coding with the 12-state machine,
// a hash-chain match finder and a price-driven (optimal) or greedy-lazy (fast) parser.

import Foundation

/// Encoder tuning. Levels 0–9 trade speed for ratio, like the familiar `xz -0`…`-9` presets.
public struct LZMAEncoderOptions: Sendable {
    public var dictionarySize: Int
    /// A match at least this long is taken at once without further search.
    public var niceLength: Int
    /// How many hash-chain candidates are examined per position.
    public var depth: Int
    /// Price-based parsing (levels 4+) instead of greedy with one step of lazy evaluation.
    public var optimal: Bool
    public var lc = 3, lp = 0, pb = 2

    public init(level: Int = 6) {
        let l = max(0, min(9, level))
        dictionarySize = 1 << [18, 20, 21, 22, 22, 23, 23, 24, 25, 26][l]
        niceLength = [32, 32, 48, 64, 32, 48, 64, 96, 128, 273][l]
        depth = [4, 8, 16, 32, 16, 32, 48, 64, 128, 256][l]
        optimal = l >= 4
    }

    /// Shrinks the dictionary to the smallest LZMA2 size that still covers an input of known size.
    public mutating func fit(inputSize: Int64) {
        guard inputSize >= 0 else { return }
        let want = min(Int64(dictionarySize), max(4096, inputSize))
        var p = 0
        while p < 39 && Int64(LZMA2EncodeStream.dictionarySize(property: p)) < want { p += 1 }
        dictionarySize = min(dictionarySize, LZMA2EncodeStream.dictionarySize(property: p))
    }
}

/// LZMA2 encoder (as used by .xz and 7z). Feed it with `write`, then call `finish`.
public final class LZMA2EncodeStream: WriteStream {
    private let encoder: BlockEncoder
    public let dictionaryProperty: UInt8

    /// Base-2 logarithm of a positive value using only the standard library (no C math on every platform):
    /// the exponent gives the integer part, repeated squaring of the mantissa the fraction bits.
    static func log2(_ x: Double) -> Double {
        var m = x.significand              // in [1, 2)
        var result = Double(x.exponent)
        var bit = 0.5
        for _ in 0..<40 {
            m *= m
            if m >= 2 {
                m /= 2
                result += bit
            }
            bit /= 2
        }
        return result
    }

    public static func dictionarySize(property p: Int) -> Int { (2 | (p & 1)) << (p / 2 + 11) }

    public static func dictionaryProperty(for size: Int) -> UInt8 {
        var p = 0
        while p < 39 && dictionarySize(property: p) < size { p += 1 }
        return UInt8(p)
    }

    public init(_ output: WriteStream, options: LZMAEncoderOptions = LZMAEncoderOptions()) {
        var o = options
        o.dictionarySize = max(4096, min(o.dictionarySize, 1 << 30))
        dictionaryProperty = Self.dictionaryProperty(for: o.dictionarySize)
        let unit = o.dictionarySize >= 1 << 23 ? 4 << 20 : 2 << 20
        let history = min(o.dictionarySize, 64 << 20) & ~15
        // Budget includes input, a working window, hash tables, chains and output.
        let budget = max(1, min(8, 320 / (10 + 6 * (unit >> 20) + (history >> 20))))
        encoder = BlockEncoder(output: output, unit: unit, historySize: history, parallelism: budget) {
            try LZMA2Block.encode($0, options: o)
        }
    }

    public func write(_ data: UnsafeRawBufferPointer) throws { try encoder.write(data) }
    public func finish() throws { try encoder.finish() }
}

/// One LZMA2 fragment. Dictionary history survives a probability-state reset.
private final class LZMA2Block {
    private let output: WriteStream
    private let dictSize: Int
    private let nice: Int
    private let depth: Int
    private let optimal: Bool
    private let lc: Int, lp: Int, pb: Int
    private let pbMask: Int, lpMask: Int
    private let propsByte: UInt8
    private let buf: UnsafeMutablePointer<UInt8>
    private let bufEnd: Int
    private var mfPos: Int
    private let hash4Bits: Int
    private let head2: UnsafeMutablePointer<UInt32>
    private let head3: UnsafeMutablePointer<UInt32>
    private let head4: UnsafeMutablePointer<UInt32>
    private let chain: UnsafeMutablePointer<UInt32>
    private let chainStart: Int
    private let matchLens = UnsafeMutablePointer<Int>.allocate(capacity: 280)
    private let matchDists = UnsafeMutablePointer<Int>.allocate(capacity: 280)
    private var matchCount = 0

    // MARK: probability model
    private static let oIsMatch = 0
    private static let oIsRep = 192
    private static let oRepG0 = 204
    private static let oRepG1 = 216
    private static let oRepG2 = 228
    private static let oRep0Long = 240
    private static let oPosSlot = 432
    private static let oPosSpecial = 688
    private static let oAlign = 804
    private static let oLen = 820
    private static let oRepLen = 1334
    private static let oLiteral = 1848
    private let probs: UnsafeMutablePointer<UInt16>
    private let probCount: Int

    private var state = 0
    private var rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0
    private var encPos = 0

    // MARK: range encoder
    private var low: UInt64 = 0
    private var range: UInt32 = 0xFFFF_FFFF
    private var cache: UInt8 = 0
    private var cacheSize = 1
    private let out = UnsafeMutablePointer<UInt8>.allocate(capacity: 70_000)
    private var outCount = 0

    // MARK: LZMA2 chunking
    private static let maxChunkUnpacked = 1 << 21
    private static let maxChunkPacked = 1 << 16
    private var chunkStart = 0
    private var needDictReset = true
    private var needProps = true
    private var needStateReset = false

    // MARK: prices (1/16 bit units)
    private let priceTab = UnsafeMutablePointer<UInt32>.allocate(capacity: 129)
    private let lenPrices = UnsafeMutablePointer<UInt32>.allocate(capacity: 16 * 274)
    private let repLenPrices = UnsafeMutablePointer<UInt32>.allocate(capacity: 16 * 274)
    private let slotPrices = UnsafeMutablePointer<UInt32>.allocate(capacity: 4 * 64)
    private let distPrices = UnsafeMutablePointer<UInt32>.allocate(capacity: 4 * 128)
    private let alignPrices = UnsafeMutablePointer<UInt32>.allocate(capacity: 16)
    // Scratch space for a complete 8-bit price tree, reused at every refresh.
    private let treePrices = UnsafeMutablePointer<UInt32>.allocate(capacity: 512)
    private var sinceRefresh = Int.max / 2
    private let distSlotCount: Int

    // MARK: optimal parser nodes
    private static let optLimit = 1 << 11
    private static let optCap = optLimit + 276
    private static let infinity = UInt32.max / 2
    private let optPrice = UnsafeMutablePointer<UInt32>.allocate(capacity: optCap)
    private let optPrev = UnsafeMutablePointer<Int>.allocate(capacity: optCap)
    private let optKind = UnsafeMutablePointer<UInt8>.allocate(capacity: optCap)    // 0 lit, 1 shortrep, 2 rep, 3 match
    private let optDist = UnsafeMutablePointer<Int>.allocate(capacity: optCap)      // match distance or rep index
    private let optState = UnsafeMutablePointer<UInt8>.allocate(capacity: optCap)
    private let optReps = UnsafeMutablePointer<Int>.allocate(capacity: optCap * 4)
    private let pathNodes = UnsafeMutablePointer<Int>.allocate(capacity: optCap)

    // fast parser lookahead cache
    private var haveCached = false
    private var cachedLen = 0
    private var cachedDist = 0

    static func encode(_ block: BlockEncoder.Block, options: LZMAEncoderOptions) throws -> [UInt8] {
        if block.bytes.isEmpty { return [0] }
        let stored = BlockProbe.storedMask(block.bytes, history: block.history)
        if stored == BlockProbe.all(block.bytes.count) {
            var raw = [UInt8](), offset = 0
            raw.reserveCapacity(block.bytes.count + ((block.bytes.count + 65535) >> 16) * 3 + 1)
            while offset < block.bytes.count {
                let n = min(65536, block.bytes.count - offset)
                raw.append(offset == 0 && block.history.isEmpty ? 1 : 2)
                raw.append(UInt8((n - 1) >> 8))
                raw.append(UInt8(truncatingIfNeeded: n - 1))
                raw.append(contentsOf: block.bytes[offset..<(offset + n)])
                offset += n
            }
            if block.last { raw.append(0) }
            return raw
        }

        let output = MemoryWriteStream()
        let worker = LZMA2Block(output, options: options, block: block)
        try worker.encodeAvailable(stored: stored)
        try worker.flushChunk()
        if block.last { try output.write([0]) }
        return output.data
    }

    private init(_ output: WriteStream, options: LZMAEncoderOptions, block: BlockEncoder.Block) {
        self.output = output
        let prefix = block.historyLength
        bufEnd = prefix + block.bytes.count
        dictSize = min(options.dictionarySize, max(4096, bufEnd))
        nice = max(8, min(273, options.niceLength))
        depth = max(1, options.depth)
        optimal = options.optimal
        lc = max(0, min(4, options.lc))
        lp = max(0, min(4 - lc, options.lp))
        pb = max(0, min(4, options.pb))
        pbMask = (1 << pb) - 1
        lpMask = (1 << lp) - 1
        propsByte = UInt8((pb * 5 + lp) * 9 + lc)

        let log2Dict = Int.bitWidth - 1 - dictSize.leadingZeroBitCount
        distSlotCount = min(64, 2 * log2Dict + 2)
        hash4Bits = max(12, min(20, log2Dict - 1))
        func zeroed(_ n: Int) -> UnsafeMutablePointer<UInt32> {
            let t = UnsafeMutablePointer<UInt32>.allocate(capacity: n)
            t.initialize(repeating: 0, count: n)
            return t
        }
        head2 = zeroed(1 << 16)
        head3 = zeroed(1 << 16)
        head4 = zeroed(1 << hash4Bits)
        chainStart = prefix
        chain = .allocate(capacity: block.bytes.count)
        buf = .allocate(capacity: bufEnd)
        encPos = prefix
        mfPos = prefix
        chunkStart = prefix
        needDictReset = prefix == 0

        probCount = LZMA2Block.oLiteral + (0x300 << (lc + lp))
        probs = UnsafeMutablePointer<UInt16>.allocate(capacity: probCount)

        for i in 0...128 {
            let p = (Double(i) * 16 + 8) / 2048
            priceTab[i] = UInt32((-LZMA2EncodeStream.log2(min(p, 1)) * 16).rounded())
        }
        var offset = 0
        for previous in block.history {
            previous.withUnsafeBufferPointer { (buf + offset).initialize(from: $0.baseAddress!, count: $0.count) }
            offset += previous.count
        }
        block.bytes.withUnsafeBufferPointer { (buf + prefix).initialize(from: $0.baseAddress!, count: $0.count) }
        seedHistory(prefix)
        resetState()
    }

    deinit {
        buf.deallocate()
        head2.deallocate(); head3.deallocate(); head4.deallocate(); chain.deallocate()
        matchLens.deallocate(); matchDists.deallocate()
        probs.deallocate(); out.deallocate()
        priceTab.deallocate(); lenPrices.deallocate(); repLenPrices.deallocate()
        slotPrices.deallocate(); distPrices.deallocate(); alignPrices.deallocate()
        treePrices.deallocate()
        optPrice.deallocate(); optPrev.deallocate(); optKind.deallocate()
        optDist.deallocate(); optState.deallocate(); optReps.deallocate(); pathNodes.deallocate()
    }

    private func resetState() {
        for i in 0..<probCount { probs[i] = 1024 }
        state = 0
        rep0 = 0; rep1 = 0; rep2 = 0; rep3 = 0
        sinceRefresh = Int.max / 2
    }

    // Whole units and 16-byte aligned tails keep all position contexts in sync
    // with the decoder (lp, pb <= 4), including a dictionary smaller than a unit.
    private func seedHistory(_ prefix: Int) {
        let end = max(0, min(prefix, bufEnd - 3))
        let dense = max(0, end - 32768)
        for p in stride(from: 0, to: dense, by: 32) {
            let v = UInt32(littleEndian: UnsafeRawPointer(buf + p).loadUnaligned(as: UInt32.self))
            head4[Int((v &* 0x9E37_79B1) >> UInt32(32 - hash4Bits))] = UInt32(p + 1)
        }
        for p in dense..<end {
            let v = UInt32(littleEndian: UnsafeRawPointer(buf + p).loadUnaligned(as: UInt32.self))
            let cur = UInt32(p + 1)
            head2[Int(v & 0xFFFF)] = cur
            head3[Int(((v & 0xFF_FFFF) &* 0x9E37_79B1) >> 16)] = cur
            head4[Int((v &* 0x9E37_79B1) >> UInt32(32 - hash4Bits))] = cur
        }
    }

    private func encodeAvailable(stored: UInt64) throws {
        var nextProbe = chainStart
        while encPos < bufEnd {
            if stored != 0 && encPos >= nextProbe && !haveCached {
                // Decide only between symbols. Raw bytes stay in the dictionary
                // and can be referenced by later compressed data.
                var i = (encPos - chainStart) / BlockProbe.region
                nextProbe = min(bufEnd, chainStart + (i + 1) * BlockProbe.region)
                if stored & (1 << i) != 0 {
                    while nextProbe < bufEnd && stored & (1 << (i + 1)) != 0 {
                        i += 1
                        nextProbe = min(bufEnd, nextProbe + BlockProbe.region)
                    }
                    try flushChunk()
                    try writeStored(from: encPos, to: nextProbe)
                    skip(nextProbe - encPos, stored: true)
                    encPos = nextProbe
                    chunkStart = nextProbe
                    continue
                }
            }
            // A full rep0 is already the longest possible match.
            if !haveCached && rep0 < encPos && bufEnd - encPos >= 273 {
                let p = buf + encPos
                if matchLength(p, p - rep0 - 1, 273) == 273 {
                    try encodeSymbol(len: 273, dist: rep0)
                    skip(273)
                    continue
                }
            }
            if optimal { try parseOptimal() } else { try parseFast() }
        }
    }

    // MARK: match finder

    @inline(__always)
    private func matchLength(_ p: UnsafeMutablePointer<UInt8>, _ q: UnsafeMutablePointer<UInt8>, _ limit: Int) -> Int {
        var len = 0
        while len + 8 <= limit {
            let a = UInt64(littleEndian: UnsafeRawPointer(p + len).loadUnaligned(as: UInt64.self))
            let b = UInt64(littleEndian: UnsafeRawPointer(q + len).loadUnaligned(as: UInt64.self))
            let x = a ^ b
            if x != 0 { return len + x.trailingZeroBitCount >> 3 }
            len += 8
        }
        while len < limit && p[len] == q[len] { len += 1 }
        return len
    }

    /// Finds matches at `mfPos` (each strictly longer than the previous, nearest first) and inserts it.
    private func findMatches() {
        let pos = mfPos
        mfPos += 1
        matchCount = 0
        let avail = bufEnd - pos
        if avail < 4 { return }
        let maxLen = min(273, avail)
        let p = buf + pos
        let v = UInt32(littleEndian: UnsafeRawPointer(p).loadUnaligned(as: UInt32.self))
        let h2 = Int(v & 0xFFFF)
        let h3 = Int(((v & 0xFF_FFFF) &* 0x9E37_79B1) >> 16)
        let h4 = Int((v &* 0x9E37_79B1) >> UInt32(32 - hash4Bits))
        let cur = UInt32(pos + 1)
        let minPos = pos - dictSize
        var best = 1

        let c2 = head2[h2]
        head2[h2] = cur
        if c2 != 0 {
            let cp = Int(c2) - 1
            if cp >= minPos {
                let len = matchLength(p, buf + cp, maxLen)
                if len > best {
                    matchLens[0] = len; matchDists[0] = pos - cp - 1; matchCount = 1
                    best = len
                }
            }
        }
        let c3 = head3[h3]
        head3[h3] = cur
        if c3 != 0 && best < maxLen {
            let cp = Int(c3) - 1
            if cp >= minPos && buf[cp + best] == p[best] {
                let q = buf + cp
                let len = matchLength(p, q, maxLen)
                if len > best {
                    matchLens[matchCount] = len; matchDists[matchCount] = pos - cp - 1; matchCount += 1
                    best = len
                }
            }
        }
        var c = head4[h4]
        head4[h4] = cur
        chain[pos - chainStart] = c
        var left = depth
        while c != 0 && left > 0 && best < maxLen {
            let cp = Int(c) - 1
            if cp < minPos { break }
            let q = buf + cp
            if UnsafeRawPointer(q + best - 1).loadUnaligned(as: UInt16.self) == UnsafeRawPointer(p + best - 1).loadUnaligned(as: UInt16.self)
                && UnsafeRawPointer(q).loadUnaligned(as: UInt16.self) == UnsafeRawPointer(p).loadUnaligned(as: UInt16.self) {
                let len = matchLength(p, q, maxLen)
                if len > best {
                    matchLens[matchCount] = len; matchDists[matchCount] = pos - cp - 1; matchCount += 1
                    best = len
                }
            }
            if cp < chainStart { break }
            c = chain[cp - chainStart]
            left -= 1
        }
    }

    /// Inserts `n` positions without searching.
    private func skip(_ n: Int, stored: Bool = false) {
        let end = mfPos + n
        // Unindexed positions are never referenced by the chains.
        let step = stored ? 16 : (n >= 96 && depth <= 64 ? 8 : 1)
        while mfPos < end {
            let pos = mfPos
            mfPos += end - pos > 16 ? step : 1
            if bufEnd - pos < 4 { continue }
            let v = UInt32(littleEndian: UnsafeRawPointer(buf + pos).loadUnaligned(as: UInt32.self))
            let cur = UInt32(pos + 1)
            head2[Int(v & 0xFFFF)] = cur
            head3[Int(((v & 0xFF_FFFF) &* 0x9E37_79B1) >> 16)] = cur
            let h4 = Int((v &* 0x9E37_79B1) >> UInt32(32 - hash4Bits))
            chain[pos - chainStart] = head4[h4]
            head4[h4] = cur
        }
    }

    // MARK: range encoder

    private func resetRangeEncoder() {
        low = 0
        range = 0xFFFF_FFFF
        cache = 0
        cacheSize = 1
        outCount = 0
    }

    @inline(__always)
    private func shiftLow() {
        if low < 0xFF00_0000 || low >= (1 << 32) {
            let carry = UInt8(truncatingIfNeeded: low >> 32)
            var t = cache
            repeat {
                out[outCount] = t &+ carry
                outCount += 1
                t = 0xFF
                cacheSize -= 1
            } while cacheSize != 0
            cache = UInt8(truncatingIfNeeded: low >> 24)
        }
        cacheSize += 1
        low = (low & 0x00FF_FFFF) << 8
    }

    @inline(__always)
    private func bit(_ i: Int, _ b: Int) {
        let p = UInt32(probs[i])
        let bound = (range >> 11) &* p
        if b == 0 {
            range = bound
            probs[i] = UInt16(p + ((2048 - p) >> 5))
        } else {
            low &+= UInt64(bound)
            range &-= bound
            probs[i] = UInt16(p - (p >> 5))
        }
        while range < (1 << 24) {
            range <<= 8
            shiftLow()
        }
    }

    private func directBits(_ v: Int, _ count: Int) {
        var i = count
        while i > 0 {
            i -= 1
            range >>= 1
            if (v >> i) & 1 != 0 { low &+= UInt64(range) }
            if range < (1 << 24) {
                range <<= 8
                shiftLow()
            }
        }
    }

    private func flushRangeEncoder() {
        for _ in 0..<5 { shiftLow() }
    }

    @inline(__always)
    private func tree(_ base: Int, _ bits: Int, _ sym: Int) {
        var m = 1
        var i = bits
        while i > 0 {
            i -= 1
            let b = (sym >> i) & 1
            bit(base + m, b)
            m = (m << 1) | b
        }
    }

    @inline(__always)
    private func reverseTree(_ base: Int, _ bits: Int, _ sym: Int) {
        var m = 1
        for i in 0..<bits {
            let b = (sym >> i) & 1
            bit(base + m, b)
            m = (m << 1) | b
        }
    }

    private func encodeLength(_ base: Int, _ len: Int, _ posState: Int) {
        let l = len - 2
        if l < 8 {
            bit(base, 0)
            tree(base + 2 + posState * 8, 3, l)
        } else if l < 16 {
            bit(base, 1)
            bit(base + 1, 0)
            tree(base + 2 + 128 + posState * 8, 3, l - 8)
        } else {
            bit(base, 1)
            bit(base + 1, 1)
            tree(base + 2 + 256, 8, l - 16)
        }
    }

    @inline(__always)
    private static func distSlot(_ d: Int) -> Int {
        if d < 4 { return d }
        let n = Int.bitWidth - 1 - d.leadingZeroBitCount
        return (n << 1) | ((d >> (n - 1)) & 1)
    }

    @inline(__always)
    private func literalBase(_ pos: Int, _ prev: Int) -> Int {
        LZMA2Block.oLiteral + 0x300 * (((pos & lpMask) << lc) + (prev >> (8 - lc)))
    }

    // MARK: symbol output

    /// Encodes one symbol at `encPos`: a literal (`dist < 0`), or `len` bytes copied from
    /// `dist + 1` bytes back. Rep distances are detected here, so callers only give real distances.
    private func encodeSymbol(len: Int, dist: Int) throws {
        if encPos - chunkStart + len > LZMA2Block.maxChunkUnpacked
            || outCount + cacheSize + 64 > LZMA2Block.maxChunkPacked {
            try flushChunk()
        }
        let pos = encPos
        let ps = pos & pbMask
        let isMatch = LZMA2Block.oIsMatch + (state << 4) + ps
        let ptr = buf + pos

        if dist < 0 || (len == 1 && (dist != rep0 || rep0 >= pos)) {
            bit(isMatch, 0)
            let prev = pos > 0 ? Int(ptr[-1]) : 0
            let base = literalBase(pos, prev)
            let byte = Int(ptr[0])
            var sym = 1
            var i = 8
            if state >= 7 {
                let mb = Int(ptr[-rep0 - 1])
                while i > 0 {
                    i -= 1
                    let matchBit = (mb >> i) & 1
                    let b = (byte >> i) & 1
                    bit(base + ((1 + matchBit) << 8) + sym, b)
                    sym = (sym << 1) | b
                    if matchBit != b { break }
                }
            }
            while i > 0 {
                i -= 1
                let b = (byte >> i) & 1
                bit(base + sym, b)
                sym = (sym << 1) | b
            }
            state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
            encPos += 1
            sinceRefresh &+= 1
            return
        }

        bit(isMatch, 1)
        if len == 1 {
            // short rep: one byte from rep0
            bit(LZMA2Block.oIsRep + state, 1)
            bit(LZMA2Block.oRepG0 + state, 0)
            bit(LZMA2Block.oRep0Long + (state << 4) + ps, 0)
            state = state < 7 ? 9 : 11
            encPos += 1
            sinceRefresh &+= 1
            return
        }

        let repIndex = dist == rep0 ? 0 : dist == rep1 ? 1 : dist == rep2 ? 2 : dist == rep3 ? 3 : -1
        if repIndex >= 0 {
            bit(LZMA2Block.oIsRep + state, 1)
            if repIndex == 0 {
                bit(LZMA2Block.oRepG0 + state, 0)
                bit(LZMA2Block.oRep0Long + (state << 4) + ps, 1)
            } else {
                bit(LZMA2Block.oRepG0 + state, 1)
                if repIndex == 1 {
                    bit(LZMA2Block.oRepG1 + state, 0)
                } else {
                    bit(LZMA2Block.oRepG1 + state, 1)
                    bit(LZMA2Block.oRepG2 + state, repIndex - 2)
                    if repIndex == 3 { rep3 = rep2 }
                    rep2 = rep1
                }
                rep1 = rep0
                rep0 = dist
            }
            encodeLength(LZMA2Block.oRepLen, len, ps)
            state = state < 7 ? 8 : 11
        } else {
            bit(LZMA2Block.oIsRep + state, 0)
            encodeLength(LZMA2Block.oLen, len, ps)
            let lenState = min(len - 2, 3)
            let slot = LZMA2Block.distSlot(dist)
            tree(LZMA2Block.oPosSlot + lenState * 64, 6, slot)
            if slot >= 4 {
                let footer = (slot >> 1) - 1
                let base = (2 | (slot & 1)) << footer
                let reduced = dist - base
                if slot < 14 {
                    reverseTree(LZMA2Block.oPosSpecial + base - slot, footer, reduced)
                } else {
                    directBits(reduced >> 4, footer - 4)
                    reverseTree(LZMA2Block.oAlign, 4, reduced & 15)
                }
            }
            rep3 = rep2; rep2 = rep1; rep1 = rep0; rep0 = dist
            state = state < 7 ? 7 : 10
        }
        encPos += len
        sinceRefresh &+= 1
    }

    /// Ends the current LZMA2 chunk; stores it uncompressed when LZMA did not help.
    private func flushChunk() throws {
        let u = encPos - chunkStart
        guard u > 0 else { return }
        flushRangeEncoder()
        let packed = outCount
        if packed < u {
            var ctrl: UInt8 = needDictReset ? 0xE0 : needProps ? 0xC0 : needStateReset ? 0xA0 : 0x80
            ctrl |= UInt8((u - 1) >> 16)
            var h: [UInt8] = [ctrl, UInt8(((u - 1) >> 8) & 0xFF), UInt8((u - 1) & 0xFF),
                              UInt8((packed - 1) >> 8), UInt8((packed - 1) & 0xFF)]
            if ctrl >= 0xC0 { h.append(propsByte) }
            try output.write(h)
            try output.write(UnsafeRawBufferPointer(start: out, count: packed))
            needDictReset = false
            needProps = false
            needStateReset = false
        } else {
            try writeStored(from: chunkStart, to: encPos)
        }
        resetRangeEncoder()
        chunkStart = encPos
    }

    private func writeStored(from start: Int, to end: Int) throws {
        var p = start
        while p < end {
            let n = min(BlockProbe.region, end - p)
            try output.write([needDictReset ? 1 : 2, UInt8((n - 1) >> 8), UInt8(truncatingIfNeeded: n - 1)])
            try output.write(UnsafeRawBufferPointer(start: buf + p, count: n))
            needDictReset = false
            p += n
        }
        resetState()
        needStateReset = true
    }

    // MARK: fast parser

    private func longestMatch() -> (Int, Int) {
        matchCount > 0 ? (matchLens[matchCount - 1], matchDists[matchCount - 1]) : (0, 0)
    }

    private func parseFast() throws {
        let pos = encPos
        var mainLen: Int, mainDist: Int
        if haveCached {
            mainLen = cachedLen; mainDist = cachedDist
            haveCached = false
        } else {
            findMatches()
            (mainLen, mainDist) = longestMatch()
        }
        let maxLen = min(273, bufEnd - pos)
        let ptr = buf + pos
        var repLen = 0, repDist = 0
        if maxLen >= 2 {
            for k in 0..<4 {
                let d = k == 0 ? rep0 : k == 1 ? rep1 : k == 2 ? rep2 : rep3
                guard d < pos else { continue }
                let q = ptr - d - 1
                if q[0] == ptr[0] && q[1] == ptr[1] {
                    let l = matchLength(ptr, q, maxLen)
                    if l > repLen { repLen = l; repDist = d }
                }
            }
        }
        if repLen >= nice {
            try encodeSymbol(len: repLen, dist: repDist)
            skip(repLen - 1)
            return
        }
        if mainLen >= nice {
            try encodeSymbol(len: mainLen, dist: mainDist)
            skip(mainLen - 1)
            return
        }
        if mainLen == 2 && mainDist >= 128 { mainLen = 0 }
        if repLen >= 2 && (repLen + 1 >= mainLen || (repLen + 2 >= mainLen && mainDist >= 1 << 9)
                           || (repLen + 3 >= mainLen && mainDist >= 1 << 15)) {
            try encodeSymbol(len: repLen, dist: repDist)
            skip(repLen - 1)
            return
        }
        if mainLen < 2 {
            try encodeSymbol(len: 1, dist: -1)
            return
        }
        // one step of lazy evaluation
        findMatches()
        let (nextLen, nextDist) = longestMatch()
        if nextLen >= 2 && (nextLen > mainLen + 1 || (nextLen == mainLen + 1 && nextDist >> 7 <= mainDist)
                            || (nextLen == mainLen && nextDist < mainDist >> 7)) {
            cachedLen = nextLen; cachedDist = nextDist
            haveCached = true
            try encodeSymbol(len: 1, dist: -1)
            return
        }
        try encodeSymbol(len: mainLen, dist: mainDist)
        skip(mainLen - 2)
    }

    // MARK: prices

    @inline(__always) private func price0(_ i: Int) -> UInt32 { priceTab[Int(probs[i]) >> 4] }
    @inline(__always) private func price1(_ i: Int) -> UInt32 { priceTab[(2048 - Int(probs[i])) >> 4] }
    @inline(__always) private func price(_ i: Int, _ b: Int) -> UInt32 { b == 0 ? price0(i) : price1(i) }

    private func treePrice(_ base: Int, _ bits: Int, _ sym: Int) -> UInt32 {
        var p: UInt32 = 0
        var m = 1
        var i = bits
        while i > 0 {
            i -= 1
            let b = (sym >> i) & 1
            p += price(base + m, b)
            m = (m << 1) | b
        }
        return p
    }

    private func reverseTreePrice(_ base: Int, _ bits: Int, _ sym: Int) -> UInt32 {
        var p: UInt32 = 0
        var m = 1
        for i in 0..<bits {
            let b = (sym >> i) & 1
            p += price(base + m, b)
            m = (m << 1) | b
        }
        return p
    }

    private func fillLengthPrices(_ base: Int, _ dst: UnsafeMutablePointer<UInt32>) {
        let a0 = price0(base), a1 = price1(base)
        let b0 = price0(base + 1), b1 = price1(base + 1)
        // Each edge contributes to every leaf below it. Compute a prefix once
        // per node instead of retracing eight edges for each of 256 symbols.
        treePrices[1] = a1 + b1
        let highBase = base + 2 + 256
        for node in 1..<256 {
            let prefix = treePrices[node]
            treePrices[node * 2] = prefix + price0(highBase + node)
            treePrices[node * 2 + 1] = prefix + price1(highBase + node)
        }
        for ps in 0...pbMask {
            let row = dst + ps * 274
            for l in 0..<8 { row[l + 2] = a0 + treePrice(base + 2 + ps * 8, 3, l) }
            for l in 8..<16 { row[l + 2] = a1 + b0 + treePrice(base + 2 + 128 + ps * 8, 3, l - 8) }
            (row + 18).update(from: treePrices + 256, count: 256)
        }
    }

    private func refreshPrices() {
        fillLengthPrices(LZMA2Block.oLen, lenPrices)
        fillLengthPrices(LZMA2Block.oRepLen, repLenPrices)
        for ls in 0..<4 {
            // Walk each six-bit tree once. All leaves share their parents.
            let base = LZMA2Block.oPosSlot + ls * 64
            treePrices[1] = 0
            for node in 1..<64 {
                let prefix = treePrices[node]
                treePrices[node * 2] = prefix + price0(base + node)
                treePrices[node * 2 + 1] = prefix + price1(base + node)
            }
            for slot in 0..<distSlotCount {
                var p = treePrices[64 + slot]
                if slot >= 14 { p += UInt32((slot >> 1) - 5) * 16 }
                slotPrices[ls * 64 + slot] = p
            }
        }
        // The distance footer is identical for all four length states.
        for d in 0..<128 {
            let slot = LZMA2Block.distSlot(d)
            var footerPrice: UInt32 = 0
            if slot >= 4 {
                let footer = (slot >> 1) - 1
                let base = (2 | (slot & 1)) << footer
                footerPrice = reverseTreePrice(LZMA2Block.oPosSpecial + base - slot, footer, d - base)
            }
            for ls in 0..<4 {
                distPrices[ls * 128 + d] = slotPrices[ls * 64 + slot] + footerPrice
            }
        }
        for i in 0..<16 { alignPrices[i] = reverseTreePrice(LZMA2Block.oAlign, 4, i) }
        sinceRefresh = 0
    }

    @inline(__always)
    private func distPrice(_ d: Int, _ lenState: Int) -> UInt32 {
        if d < 128 { return distPrices[lenState * 128 + d] }
        return slotPrices[lenState * 64 + LZMA2Block.distSlot(d)] + alignPrices[d & 15]
    }

    private func literalPrice(_ pos: Int, _ ptr: UnsafeMutablePointer<UInt8>, matched: Bool, matchByte: Int) -> UInt32 {
        let prev = pos > 0 ? Int(ptr[-1]) : 0
        let base = literalBase(pos, prev)
        let byte = Int(ptr[0])
        var p: UInt32 = 0
        var sym = 1
        var i = 8
        if matched {
            while i > 0 {
                i -= 1
                let matchBit = (matchByte >> i) & 1
                let b = (byte >> i) & 1
                p += price(base + ((1 + matchBit) << 8) + sym, b)
                sym = (sym << 1) | b
                if matchBit != b { break }
            }
        }
        while i > 0 {
            i -= 1
            let b = (byte >> i) & 1
            p += price(base + sym, b)
            sym = (sym << 1) | b
        }
        return p
    }

    // MARK: optimal parser

    /// Chooses the cheapest symbol sequence for the next stretch of input by a forward pass
    /// over up to `optLimit` positions, then encodes it.
    private func parseOptimal() throws {
        if sinceRefresh >= 256 { refreshPrices() }
        let p0 = encPos
        var end = 0
        optPrice[0] = 0
        var i = 0

        @inline(__always) func extend(_ to: Int) {
            while end < to {
                end += 1
                optPrice[end] = LZMA2Block.infinity
            }
        }

        while true {
            let pos = p0 + i
            var st: Int
            var r0: Int, r1: Int, r2: Int, r3: Int
            if i == 0 {
                st = state; r0 = rep0; r1 = rep1; r2 = rep2; r3 = rep3
            } else {
                let pr = optPrev[i]
                st = Int(optState[pr])
                r0 = optReps[pr * 4]; r1 = optReps[pr * 4 + 1]; r2 = optReps[pr * 4 + 2]; r3 = optReps[pr * 4 + 3]
                switch optKind[i] {
                case 0:
                    st = st < 4 ? 0 : (st < 10 ? st - 3 : st - 6)
                case 1:
                    st = st < 7 ? 9 : 11
                case 2:
                    switch optDist[i] {
                    case 1: swap(&r0, &r1)
                    case 2: (r0, r1, r2) = (r2, r0, r1)
                    case 3: (r0, r1, r2, r3) = (r3, r0, r1, r2)
                    default: break
                    }
                    st = st < 7 ? 8 : 11
                default:
                    (r0, r1, r2, r3) = (optDist[i], r0, r1, r2)
                    st = st < 7 ? 7 : 10
                }
            }
            optState[i] = UInt8(st)
            optReps[i * 4] = r0; optReps[i * 4 + 1] = r1; optReps[i * 4 + 2] = r2; optReps[i * 4 + 3] = r3

            let maxLen = min(273, bufEnd - pos)
            let ptr = buf + pos
            let ps = pos & pbMask
            findMatches()
            let (mainLen, mainDist) = longestMatch()

            var repLens = (0, 0, 0, 0)
            var bestRep = 0, bestRepIndex = 0
            if maxLen >= 2 {
                for k in 0..<4 {
                    let d = k == 0 ? r0 : k == 1 ? r1 : k == 2 ? r2 : r3
                    guard d < pos else { continue }
                    let q = ptr - d - 1
                    guard UnsafeRawPointer(q).loadUnaligned(as: UInt16.self) == UnsafeRawPointer(ptr).loadUnaligned(as: UInt16.self) else { continue }
                    let l = matchLength(ptr, q, maxLen)
                    switch k {
                    case 0: repLens.0 = l
                    case 1: repLens.1 = l
                    case 2: repLens.2 = l
                    default: repLens.3 = l
                    }
                    if l > bestRep { bestRep = l; bestRepIndex = k }
                }
            }

            // Long enough: take it and stop looking further ahead.
            if bestRep >= nice || mainLen >= nice {
                let j: Int
                if bestRep >= mainLen {
                    j = i + bestRep
                    optKind[j] = 2; optDist[j] = bestRepIndex
                } else {
                    j = i + mainLen
                    optKind[j] = 3; optDist[j] = mainDist
                }
                optPrev[j] = i
                end = j
                skip(j - i - 1)
                break
            }

            if i == 0 && mainLen == 0 && bestRep == 0 && (r0 >= pos || ptr[0] != ptr[-r0 - 1]) {
                try encodeSymbol(len: 1, dist: -1)
                return
            }

            let base = optPrice[i]
            let isMatchIdx = LZMA2Block.oIsMatch + (st << 4) + ps
            let curByte = Int(ptr[0])
            let matchByte = r0 < pos ? Int(ptr[-r0 - 1]) : -1

            extend(i + 1)
            let lit = base + price0(isMatchIdx) + literalPrice(pos, ptr, matched: st >= 7, matchByte: max(0, matchByte))
            if lit < optPrice[i + 1] {
                optPrice[i + 1] = lit; optPrev[i + 1] = i; optKind[i + 1] = 0
            }
            let matchBase = base + price1(isMatchIdx)
            let repBase = matchBase + price1(LZMA2Block.oIsRep + st)
            if curByte == matchByte {
                let c = repBase + price0(LZMA2Block.oRepG0 + st) + price0(LZMA2Block.oRep0Long + (st << 4) + ps)
                if c < optPrice[i + 1] {
                    optPrice[i + 1] = c; optPrev[i + 1] = i; optKind[i + 1] = 1
                }
            }
            for k in 0..<4 {
                let rl = k == 0 ? repLens.0 : k == 1 ? repLens.1 : k == 2 ? repLens.2 : repLens.3
                guard rl >= 2 else { continue }
                var rp = repBase
                if k == 0 {
                    rp += price0(LZMA2Block.oRepG0 + st) + price1(LZMA2Block.oRep0Long + (st << 4) + ps)
                } else {
                    rp += price1(LZMA2Block.oRepG0 + st)
                    if k == 1 {
                        rp += price0(LZMA2Block.oRepG1 + st)
                    } else {
                        rp += price1(LZMA2Block.oRepG1 + st) + price(LZMA2Block.oRepG2 + st, k - 2)
                    }
                }
                extend(i + rl)
                let row = repLenPrices + ps * 274
                for l in 2...rl {
                    let c = rp + row[l]
                    if c < optPrice[i + l] {
                        optPrice[i + l] = c; optPrev[i + l] = i; optKind[i + l] = 2; optDist[i + l] = k
                    }
                }
            }
            if matchCount > 0 {
                let nb = matchBase + price0(LZMA2Block.oIsRep + st)
                extend(i + mainLen)
                let row = lenPrices + ps * 274
                var l = 2
                for m in 0..<matchCount {
                    let ml = matchLens[m], d = matchDists[m]
                    let longPrice = ml >= 5 ? distPrice(d, 3) : 0
                    while l <= ml {
                        let c = nb + row[l] + (l >= 5 ? longPrice : distPrice(d, l - 2))
                        if c < optPrice[i + l] {
                            optPrice[i + l] = c; optPrev[i + l] = i; optKind[i + l] = 3; optDist[i + l] = d
                        }
                        l += 1
                    }
                }
            }

            i += 1
            if i >= end { break }
            if i >= LZMA2Block.optLimit {
                end = i
                break
            }
        }

        // Walk back from the end, then encode front to back.
        var n = 0
        var j = end
        while j > 0 {
            pathNodes[n] = j
            n += 1
            j = optPrev[j]
        }
        while n > 0 {
            n -= 1
            let node = pathNodes[n]
            let pr = optPrev[node]
            switch optKind[node] {
            case 0: try encodeSymbol(len: 1, dist: -1)
            case 1: try encodeSymbol(len: 1, dist: optReps[pr * 4])
            case 2: try encodeSymbol(len: node - pr, dist: optReps[pr * 4 + optDist[node]])
            default: try encodeSymbol(len: node - pr, dist: optDist[node])
            }
        }
    }
}
