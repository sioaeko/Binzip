// SPDX-License-Identifier: MIT
// BinzipEngine - Deflate encoder (RFC 1951): hash-chain LZ77 with lazy matching and
// per-block choice between stored, fixed and dynamic Huffman coding.

import Foundation

/// Bit writer producing LSB-first deflate bit order.
struct BitWriter {
    var out: [UInt8] = []
    private var acc: UInt64 = 0
    private var count = 0

    init() { out.reserveCapacity(1 << 17) }

    @inline(__always)
    mutating func put(_ value: Int, _ bits: Int) {
        acc |= UInt64(value) << UInt64(count)
        count += bits
        // A code and its extra bits occupy at most 28 bits. Flush whole
        // words so there are at most 31 pending bits between calls.
        if count >= 32 {
            out.appendLE32(UInt32(truncatingIfNeeded: acc))
            acc >>= 32
            count -= 32
        }
    }

    mutating func alignToByte() {
        while count > 0 {
            out.append(UInt8(truncatingIfNeeded: acc))
            acc >>= 8
            count -= 8
        }
        count = 0
    }

    var bitPosition: Int { out.count * 8 + count }
}

/// Builds length-limited Huffman code lengths for the given symbol frequencies.
func huffmanLengths(_ freq: [Int], limit: Int) -> [UInt8] {
    let n = freq.count
    var lengths = [UInt8](repeating: 0, count: n)
    let used = (0..<n).filter { freq[$0] > 0 }
    if used.isEmpty { return lengths }
    if used.count == 1 {
        lengths[used[0]] = 1
        return lengths
    }

    // Leaves and merged nodes are each ordered by (weight, node index). A pair
    // of queues avoids sorting and shifting all active nodes at every merge,
    // while preserving the original deterministic tie breaking.
    struct Node { var weight: Int; var left: Int; var right: Int }
    var nodes: [Node] = used.map { Node(weight: freq[$0], left: -1, right: -1) }
    nodes.reserveCapacity(used.count * 2 - 1)
    let leaves = (0..<used.count).sorted {
        nodes[$0].weight < nodes[$1].weight || (nodes[$0].weight == nodes[$1].weight && $0 < $1)
    }
    var leaf = 0
    var merged = used.count
    func takeSmallest() -> Int {
        if leaf < leaves.count {
            let candidate = leaves[leaf]
            // Every leaf has a smaller index than every merged node.
            if merged == nodes.count || nodes[candidate].weight <= nodes[merged].weight {
                leaf += 1
                return candidate
            }
        }
        let candidate = merged
        merged += 1
        return candidate
    }
    for _ in 1..<used.count {
        let a = takeSmallest()
        let b = takeSmallest()
        nodes.append(Node(weight: nodes[a].weight + nodes[b].weight, left: a, right: b))
    }
    var depth = [Int](repeating: 0, count: nodes.count)
    var stack = [nodes.count - 1]
    while let i = stack.popLast() {
        let node = nodes[i]
        if node.left >= 0 {
            depth[node.left] = depth[i] + 1
            depth[node.right] = depth[i] + 1
            stack.append(node.left)
            stack.append(node.right)
        }
    }
    var lens = (0..<used.count).map { min(depth[$0], limit) }

    // Clipping deep leaves oversubscribes the tree. Redistribute entire leaves
    // until Kraft equality is restored: merely avoiding overlap can leave an
    // incomplete tree, which independent Deflate decoders reject.
    let target = 1 << limit
    var kraft = lens.reduce(0) { $0 + (1 << (limit - $1)) }
    if kraft > target {
        var counts = [Int](repeating: 0, count: limit + 1)
        for length in lens { counts[length] += 1 }
        while kraft > target {
            var bits = limit - 1
            while counts[bits] == 0 { bits -= 1 }
            // Splitting a shorter leaf keeps its weight; removing one deepest
            // leaf reduces the excess by exactly one and preserves leaf count.
            counts[bits] -= 1
            counts[bits + 1] += 2
            counts[limit] -= 1
            kraft -= 1
        }
        let order = (0..<used.count).sorted {
            freq[used[$0]] == freq[used[$1]] ? $0 < $1 : freq[used[$0]] < freq[used[$1]]
        }
        var next = 0
        for bits in stride(from: limit, through: 1, by: -1) {
            for _ in 0..<counts[bits] {
                lens[order[next]] = bits
                next += 1
            }
        }
    }
    for (k, s) in used.enumerated() { lengths[s] = UInt8(lens[k]) }
    return lengths
}

/// Canonical codes (already bit-reversed for LSB-first output).
func canonicalCodes(_ lengths: [UInt8]) -> [Int] {
    var count = [Int](repeating: 0, count: 16)
    for l in lengths where l > 0 { count[Int(l)] += 1 }
    var next = [Int](repeating: 0, count: 16)
    var code = 0
    for len in 1...15 {
        code = (code + count[len - 1]) << 1
        next[len] = code
    }
    var codes = [Int](repeating: 0, count: lengths.count)
    for (s, l) in lengths.enumerated() where l > 0 {
        let len = Int(l)
        var c = next[len]
        next[len] += 1
        var rev = 0
        for _ in 0..<len {
            rev = (rev << 1) | (c & 1)
            c >>= 1
        }
        codes[s] = rev
    }
    return codes
}

private let kLengthBase: [Int] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59,
                                  67, 83, 99, 115, 131, 163, 195, 227, 258]
private let kLengthExtra: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
private let kDistBase: [Int] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
                                1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
private let kDistExtra: [Int] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
                                 11, 11, 12, 12, 13, 13]
private let kCodeLengthOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

/// length (3...258) -> length symbol index (0...28)
private let kLengthCode: [UInt8] = {
    var t = [UInt8](repeating: 0, count: 259)
    for code in 0..<29 {
        let lo = kLengthBase[code]
        let hi = code == 28 ? 258 : kLengthBase[code] + (1 << kLengthExtra[code]) - 1
        for l in lo...min(hi, 258) { t[l] = UInt8(code) }
    }
    t[258] = 28
    return t
}()

@inline(__always)
private func distCode(_ d: Int) -> Int {
    // distance (1...32768) -> code (0...29)
    if d <= 4 { return d - 1 }
    let bits = Int.bitWidth - (d - 1).leadingZeroBitCount
    // bits >= 3 here
    let extra = bits - 2
    return 2 * extra + 2 + (((d - 1) >> (extra)) & 1)
}

private struct LevelConfig {
    let good: Int, lazy: Int, nice: Int, chain: Int, useLazy: Bool
}

private let kLevels: [LevelConfig] = [
    LevelConfig(good: 0, lazy: 0, nice: 0, chain: 0, useLazy: false),       // 0 store
    LevelConfig(good: 4, lazy: 4, nice: 8, chain: 4, useLazy: false),
    LevelConfig(good: 4, lazy: 5, nice: 16, chain: 8, useLazy: false),
    LevelConfig(good: 4, lazy: 6, nice: 32, chain: 32, useLazy: false),
    LevelConfig(good: 4, lazy: 4, nice: 16, chain: 16, useLazy: true),
    LevelConfig(good: 8, lazy: 16, nice: 32, chain: 32, useLazy: true),
    LevelConfig(good: 8, lazy: 16, nice: 128, chain: 128, useLazy: true),
    LevelConfig(good: 8, lazy: 32, nice: 128, chain: 256, useLazy: true),
    LevelConfig(good: 32, lazy: 128, nice: 258, chain: 1024, useLazy: true),
    LevelConfig(good: 32, lazy: 258, nice: 258, chain: 4096, useLazy: true),
]

/// Push-model deflate compressor. Feed with `write`, then call `finish`.
public final class DeflateEncoder {
    static let unit = 512 * 1024
    private let encoder: BlockEncoder

    public init(level: Int, sink: @escaping (UnsafeRawBufferPointer) throws -> Void) {
        let level = max(0, min(level, 9))
        encoder = BlockEncoder(output: ClosureWriteStream(sink), unit: Self.unit,
                               historySize: level == 0 ? 0 : 32768, parallelism: 16) {
            DeflateBlock.encode($0, level: level)
        }
    }

    public func write(_ data: UnsafeRawBufferPointer) throws { try encoder.write(data) }
    public func write(_ bytes: [UInt8]) throws { try encoder.write(bytes) }
    public func finish() throws { try encoder.finish() }

    static func encode(_ block: BlockEncoder.Block, level: Int) -> [UInt8] {
        DeflateBlock.encode(block, level: level)
    }
}

/// Independent LZ77 parse with the previous window as a read-only dictionary.
private final class DeflateBlock {
    private static let wsize = 32768
    private static let wmask = wsize - 1
    private static let minMatch = 3
    private static let maxMatch = 258
    private static let hashBits = 15
    private static let hashSize = 1 << hashBits
    private static let maxSymbols = 16384

    private static let pool = ContextPool<DeflateBlock>(capacity: 16) { DeflateBlock() }
    private var cfg = kLevels[0]

    private let buf: UnsafeMutablePointer<UInt8>
    private var end = 0
    private var pos = 0
    private var blockStart = 0
    private var symEnd = 0      // bytes [blockStart, symEnd) are covered by recorded symbols
    private var head: [Int32]
    private var prev: [Int32]

    private var symLit: [UInt16] = []
    private var symDist: [UInt16] = []
    private var litFreq = [Int](repeating: 0, count: 286)
    private var distFreq = [Int](repeating: 0, count: 30)

    private var bits = BitWriter()

    // lazy matching state
    private var matchAvailable = false
    private var prevLength = 2
    private var prevMatch = 0

    private init() {
        buf = .allocate(capacity: DeflateEncoder.unit + Self.wsize)
        head = [Int32](repeating: -1, count: Self.hashSize)
        prev = [Int32](repeating: -1, count: Self.wsize)
        symLit.reserveCapacity(Self.maxSymbols)
        symDist.reserveCapacity(Self.maxSymbols)
    }

    deinit { buf.deallocate() }

    static func encode(_ block: BlockEncoder.Block, level: Int) -> [UInt8] {
        if level == 0 || BlockProbe.preferStored(block.bytes, history: block.history) {
            return stored(block.bytes, last: block.last)
        }
        let worker = pool.rent()
        defer { pool.giveBack(worker) }
        return worker.compress(block, level: level)
    }

    private static func stored(_ bytes: [UInt8], last: Bool) -> [UInt8] {
        var result = [UInt8](), offset = 0
        result.reserveCapacity(bytes.count + (bytes.count / 65535 + 1) * 5)
        repeat {
            let n = min(65535, bytes.count - offset)
            result.append(last && offset + n == bytes.count ? 1 : 0)
            result.appendLE16(UInt16(n))
            result.appendLE16(~UInt16(n))
            result.append(contentsOf: bytes[offset..<(offset + n)])
            offset += n
        } while offset < bytes.count
        return result
    }

    private func compress(_ block: BlockEncoder.Block, level: Int) -> [UInt8] {
        cfg = kLevels[level]
        bits.out.removeAll(keepingCapacity: true)
        prevLength = 2
        matchAvailable = false
        pos = block.historyLength
        symEnd = pos
        blockStart = pos
        end = pos + block.bytes.count
        block.history.first?.withUnsafeBufferPointer {
            if let p = $0.baseAddress { buf.update(from: p, count: $0.count) }
        }
        block.bytes.withUnsafeBufferPointer {
            if let p = $0.baseAddress { (buf + pos).update(from: p, count: $0.count) }
        }
        // Only reachable chain links are read. Overwritten positions have aged out.
        head.withUnsafeMutableBufferPointer { $0.update(repeating: -1) }
        for p in 0..<pos where p + 2 < end { _ = insert(p) }
        process()
        flushBlock(final: block.last)
        if !block.last {
            // RFC 1951 permits alignment padding only inside a stored block.
            bits.put(0, 3)
            bits.alignToByte()
            bits.put(0, 16)
            bits.put(65535, 16)
        }
        bits.alignToByte()
        let bytes = bits.out
        bits.out = []
        return bytes
    }

    @inline(__always)
    private func hash(at p: Int) -> Int {
        ((Int(buf[p]) << 10) ^ (Int(buf[p + 1]) << 5) ^ Int(buf[p + 2])) & (DeflateBlock.hashSize - 1)
    }

    /// Inserts position p into the hash chains; returns the previous head.
    @inline(__always)
    private func insert(_ p: Int) -> Int {
        let h = hash(at: p)
        let old = Int(head[h])
        prev[p & DeflateBlock.wmask] = Int32(old)
        head[h] = Int32(p)
        return old
    }

    private func longestMatch(_ startCandidate: Int, prevLen: Int) -> (length: Int, start: Int) {
        var chain = cfg.chain
        if prevLen >= cfg.good { chain >>= 2 }
        let maxLen = min(DeflateBlock.maxMatch, end - pos)
        if maxLen <= prevLen { return (0, 0) }
        let limit = max(0, pos - DeflateBlock.wsize)
        var bestLen = prevLen
        var bestStart = 0
        var cand = startCandidate
        let nice = min(cfg.nice, maxLen)
        let scan = buf + pos
        let prefix = UnsafeRawPointer(scan).loadUnaligned(as: UInt16.self)
        var suffix = UnsafeRawPointer(scan + bestLen - 1).loadUnaligned(as: UInt16.self)
        while cand >= limit && cand < pos && chain > 0 {
            let m = buf + cand
            if UnsafeRawPointer(m + bestLen - 1).loadUnaligned(as: UInt16.self) == suffix
                && UnsafeRawPointer(m).loadUnaligned(as: UInt16.self) == prefix {
                var len = 2
                // Compare complete words only inside the available lookahead.
                // Little-endian conversion makes the first differing byte the
                // least significant nonzero byte on either host byte order.
                while len + 8 <= maxLen {
                    let a = UInt64(littleEndian: UnsafeRawPointer(m + len).loadUnaligned(as: UInt64.self))
                    let b = UInt64(littleEndian: UnsafeRawPointer(scan + len).loadUnaligned(as: UInt64.self))
                    let difference = a ^ b
                    if difference != 0 {
                        len += difference.trailingZeroBitCount >> 3
                        break
                    }
                    len += 8
                }
                while len < maxLen && m[len] == scan[len] { len += 1 }
                if len > bestLen {
                    bestLen = len
                    bestStart = cand
                    if len >= nice { break }
                    suffix = UnsafeRawPointer(scan + bestLen - 1).loadUnaligned(as: UInt16.self)
                }
            }
            let next = Int(prev[cand & DeflateBlock.wmask])
            if next >= cand { break }
            cand = next
            chain -= 1
        }
        return bestLen > prevLen ? (bestLen, bestStart) : (0, 0)
    }

    // MARK: symbol recording

    @inline(__always)
    private func literal(_ b: UInt8) {
        symLit.append(UInt16(b))
        symDist.append(0)
        litFreq[Int(b)] += 1
        symEnd += 1
        if symLit.count >= DeflateBlock.maxSymbols { flushBlock(final: false) }
    }

    @inline(__always)
    private func match(length: Int, distance: Int) {
        symLit.append(UInt16(length))
        symDist.append(UInt16(distance))
        litFreq[257 + Int(kLengthCode[length])] += 1
        distFreq[distCode(distance)] += 1
        symEnd += length
        if symLit.count >= DeflateBlock.maxSymbols { flushBlock(final: false) }
    }

    // MARK: LZ77 driver

    private func process() {
        if cfg.useLazy {
            while pos < end {
                var hashHead = -1
                if end - pos >= DeflateBlock.minMatch { hashHead = insert(pos) }
                let lastLen = prevLength
                let lastMatch = prevMatch
                var matchLen = 2
                var matchStart = 0
                if hashHead >= 0 && lastLen < cfg.lazy && pos - hashHead <= DeflateBlock.wsize {
                    let r = longestMatch(hashHead, prevLen: lastLen)
                    if r.length >= 3 {
                        matchLen = r.length
                        matchStart = r.start
                        if matchLen == 3 && pos - matchStart > 4096 { matchLen = 2 }
                    }
                }
                if lastLen >= 3 && matchLen <= lastLen {
                    let maxInsert = pos + lastLen - 2
                    match(length: lastLen, distance: pos - 1 - lastMatch)
                    // positions pos ... pos+lastLen-2 are covered by the match
                    var p = pos + 1
                    while p <= maxInsert {
                        if end - p >= DeflateBlock.minMatch { _ = insert(p) }
                        p += 1
                    }
                    pos = maxInsert + 1
                    matchAvailable = false
                    prevLength = 2
                } else if matchAvailable {
                    literal(buf[pos - 1])
                    prevLength = matchLen
                    prevMatch = matchStart
                    pos += 1
                } else {
                    matchAvailable = true
                    prevLength = matchLen
                    prevMatch = matchStart
                    pos += 1
                }
            }
            if matchAvailable {
                literal(buf[pos - 1])
                matchAvailable = false
                prevLength = 2
            }
        } else {
            while pos < end {
                var hashHead = -1
                if end - pos >= DeflateBlock.minMatch { hashHead = insert(pos) }
                var len = 0
                var start = 0
                if hashHead >= 0 && pos - hashHead <= DeflateBlock.wsize {
                    (len, start) = longestMatch(hashHead, prevLen: 2)
                }
                if len >= 3 {
                    match(length: len, distance: pos - start)
                    let stop = pos + len
                    if len <= cfg.lazy {
                        var p = pos + 1
                        while p < stop {
                            if end - p >= DeflateBlock.minMatch { _ = insert(p) }
                            p += 1
                        }
                    }
                    pos = stop
                } else {
                    literal(buf[pos])
                    pos += 1
                }
            }
        }
    }

    // MARK: block output

    private func writeStored(final: Bool) {
        var start = blockStart
        let stop = symEnd
        repeat {
            let n = min(65535, stop - start)
            let isLast = final && start + n >= stop
            bits.put(isLast ? 1 : 0, 1)
            bits.put(0, 2)
            bits.alignToByte()
            bits.put(n, 16)
            bits.put(~n & 0xFFFF, 16)
            bits.out.append(contentsOf: UnsafeBufferPointer(start: buf + start, count: n))
            start += n
        } while start < stop
    }

    private func flushBlock(final: Bool) {
        let rawLen = symEnd - blockStart
        if symLit.isEmpty && !final {
            blockStart = symEnd
            return
        }

        litFreq[256] = 1
        let litLens = huffmanLengths(litFreq, limit: 15)
        var distLensRaw = huffmanLengths(distFreq, limit: 15)
        if distLensRaw.allSatisfy({ $0 == 0 }) { distLensRaw[0] = 1 }
        let distLens = distLensRaw

        // extra bits are the same for fixed and dynamic coding
        var extraBits = 0
        for i in kLengthExtra.indices { extraBits += litFreq[257 + i] * kLengthExtra[i] }
        for i in kDistExtra.indices { extraBits += distFreq[i] * kDistExtra[i] }

        // dynamic header
        var hlit = 286
        while hlit > 257 && litLens[hlit - 1] == 0 { hlit -= 1 }
        var hdist = 30
        while hdist > 1 && distLens[hdist - 1] == 0 { hdist -= 1 }
        let all = Array(litLens[0..<hlit]) + Array(distLens[0..<hdist])
        var rle: [(Int, Int)] = [] // (symbol, extra value)
        var i = 0
        while i < all.count {
            let l = all[i]
            var run = 1
            while i + run < all.count && all[i + run] == l { run += 1 }
            if l == 0 && run >= 3 {
                var r = run
                while r >= 3 {
                    if r >= 11 {
                        let n = min(r, 138); rle.append((18, n - 11)); r -= n
                    } else {
                        let n = min(r, 10); rle.append((17, n - 3)); r -= n
                    }
                }
                for _ in 0..<r { rle.append((0, 0)) }
            } else if l != 0 && run >= 4 {
                rle.append((Int(l), 0))
                var r = run - 1
                while r >= 3 {
                    let n = min(r, 6); rle.append((16, n - 3)); r -= n
                }
                for _ in 0..<r { rle.append((Int(l), 0)) }
            } else {
                for _ in 0..<run { rle.append((Int(l), 0)) }
            }
            i += run
        }
        var clFreq = [Int](repeating: 0, count: 19)
        for (s, _) in rle { clFreq[s] += 1 }
        let clLens = huffmanLengths(clFreq, limit: 7)
        var hclen = 19
        while hclen > 4 && clLens[kCodeLengthOrder[hclen - 1]] == 0 { hclen -= 1 }

        var dynBits = 3 + 5 + 5 + 4 + 3 * hclen
        for (s, _) in rle {
            dynBits += Int(clLens[s]) + (s == 16 ? 2 : s == 17 ? 3 : s == 18 ? 7 : 0)
        }
        for s in 0..<286 { dynBits += litFreq[s] * Int(litLens[s]) }
        for s in 0..<30 { dynBits += distFreq[s] * Int(distLens[s]) }
        dynBits += extraBits

        var fixedBits = 3 + extraBits
        for s in 0..<286 {
            let l = s < 144 ? 8 : s < 256 ? 9 : s < 280 ? 7 : 8
            fixedBits += litFreq[s] * l
        }
        for s in 0..<30 { fixedBits += distFreq[s] * 5 }

        let storedBits = rawLen * 8 + ((rawLen / 65535) + 1) * 40

        if storedBits <= min(dynBits, fixedBits) && rawLen > 0 {
            writeStored(final: final)
        } else if fixedBits <= dynBits {
            var fl = [UInt8](repeating: 0, count: 288)
            for s in 0..<288 { fl[s] = s < 144 ? 8 : s < 256 ? 9 : s < 280 ? 7 : 8 }
            bits.put(final ? 1 : 0, 1)
            bits.put(1, 2)
            writeSymbols(litLens: fl, distLens: [UInt8](repeating: 5, count: 30))
        } else {
            bits.put(final ? 1 : 0, 1)
            bits.put(2, 2)
            bits.put(hlit - 257, 5)
            bits.put(hdist - 1, 5)
            bits.put(hclen - 4, 4)
            for k in 0..<hclen { bits.put(Int(clLens[kCodeLengthOrder[k]]), 3) }
            let clCodes = canonicalCodes(clLens)
            for (s, extra) in rle {
                bits.put(clCodes[s], Int(clLens[s]))
                if s == 16 { bits.put(extra, 2) } else if s == 17 { bits.put(extra, 3) } else if s == 18 { bits.put(extra, 7) }
            }
            writeSymbols(litLens: litLens, distLens: distLens)
        }

        symLit.removeAll(keepingCapacity: true)
        symDist.removeAll(keepingCapacity: true)
        for k in 0..<litFreq.count { litFreq[k] = 0 }
        for k in 0..<distFreq.count { distFreq[k] = 0 }
        blockStart = symEnd
    }

    private func writeSymbols(litLens: [UInt8], distLens: [UInt8]) {
        let litCodes = canonicalCodes(litLens)
        let distCodes = canonicalCodes(distLens)
        for i in 0..<symLit.count {
            let v = Int(symLit[i])
            let d = Int(symDist[i])
            if d == 0 {
                bits.put(litCodes[v], Int(litLens[v]))
            } else {
                let lc = Int(kLengthCode[v])
                let lbits = Int(litLens[257 + lc])
                bits.put(litCodes[257 + lc] | ((v - kLengthBase[lc]) << lbits), lbits + kLengthExtra[lc])
                let dc = distCode(d)
                let dbits = Int(distLens[dc])
                bits.put(distCodes[dc] | ((d - kDistBase[dc]) << dbits), dbits + kDistExtra[dc])
            }
        }
        bits.put(litCodes[256], Int(litLens[256]))
    }
}

/// WriteStream adapter: compresses everything written to it into `output`.
public final class DeflateWriteStream: WriteStream {
    private var encoder: DeflateEncoder!
    public private(set) var compressedSize: Int64 = 0

    public init(level: Int, output: WriteStream) {
        encoder = DeflateEncoder(level: level) { [unowned self] buf in
            self.compressedSize += Int64(buf.count)
            try output.write(buf)
        }
    }

    public func write(_ buffer: UnsafeRawBufferPointer) throws {
        try encoder.write(buffer)
    }

    public func finish() throws {
        try encoder.finish()
    }
}

public enum Deflate {
    public static func compress(_ data: [UInt8], level: Int = 6) throws -> [UInt8] {
        if data.count <= DeflateEncoder.unit {
            return DeflateBlock.encode(.init(bytes: data, history: [], last: true), level: min(9, max(0, level)))
        }
        var out: [UInt8] = []
        let enc = DeflateEncoder(level: level) { out.append(contentsOf: $0) }
        try enc.write(data)
        try enc.finish()
        return out
    }
}
