// SPDX-License-Identifier: MIT
// BinzipEngine - BLAKE2s and BLAKE2sp (RFC 7693 and the BLAKE2 specification, "BLAKE2: simpler,
// smaller, fast as MD5", section 2.10 parallel modes). BLAKE2sp is the file hash of RAR 5.0.

struct BLAKE2s {
    static let iv: [UInt32] = [0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A,
                               0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19]
    static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]

    private var h: [UInt32]
    private var block = [UInt8](repeating: 0, count: 64)
    private var blockLen = 0
    private var counter: UInt64 = 0
    private let lastNode: Bool

    /// Parameter block fields used by the tree modes (key length is always 0 here).
    init(fanout: UInt8 = 1, depth: UInt8 = 1, nodeOffset: UInt64 = 0, nodeDepth: UInt8 = 0,
         innerLength: UInt8 = 0, lastNode: Bool = false) {
        var p = [UInt32](repeating: 0, count: 8)
        p[0] = 32 | UInt32(fanout) << 16 | UInt32(depth) << 24
        p[1] = 0 // leaf length
        p[2] = UInt32(truncatingIfNeeded: nodeOffset)
        p[3] = UInt32(truncatingIfNeeded: nodeOffset >> 32) & 0xFFFF | UInt32(nodeDepth) << 16 | UInt32(innerLength) << 24
        h = (0..<8).map { BLAKE2s.iv[$0] ^ p[$0] }
        self.lastNode = lastNode
    }

    mutating func update(_ data: UnsafeRawBufferPointer) {
        var i = 0
        while i < data.count {
            // The last block must be compressed with the final flag, so only compress a full
            // buffer when more input follows.
            if blockLen == 64 {
                counter += 64
                compress(final: false)
                blockLen = 0
            }
            let n = min(64 - blockLen, data.count - i)
            for k in 0..<n { block[blockLen + k] = data[i + k] }
            blockLen += n
            i += n
        }
    }

    mutating func update(_ bytes: [UInt8]) { bytes.withUnsafeBytes { update($0) } }

    mutating func finalize() -> [UInt8] {
        counter += UInt64(blockLen)
        for k in blockLen..<64 { block[k] = 0 }
        compress(final: true)
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for v in h { out += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)] }
        return out
    }

    @inline(__always) private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    private mutating func compress(final: Bool) {
        var m = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 { m[i] = le32(block, i * 4) }
        var v = h + BLAKE2s.iv
        v[12] ^= UInt32(truncatingIfNeeded: counter)
        v[13] ^= UInt32(truncatingIfNeeded: counter >> 32)
        if final {
            v[14] = ~v[14]
            if lastNode { v[15] = ~v[15] }
        }
        @inline(__always) func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt32, _ y: UInt32) {
            v[a] = v[a] &+ v[b] &+ x; v[d] = BLAKE2s.rotr(v[d] ^ v[a], 16)
            v[c] = v[c] &+ v[d]; v[b] = BLAKE2s.rotr(v[b] ^ v[c], 12)
            v[a] = v[a] &+ v[b] &+ y; v[d] = BLAKE2s.rotr(v[d] ^ v[a], 8)
            v[c] = v[c] &+ v[d]; v[b] = BLAKE2s.rotr(v[b] ^ v[c], 7)
        }
        for r in 0..<10 {
            let s = BLAKE2s.sigma[r]
            g(0, 4, 8, 12, m[s[0]], m[s[1]])
            g(1, 5, 9, 13, m[s[2]], m[s[3]])
            g(2, 6, 10, 14, m[s[4]], m[s[5]])
            g(3, 7, 11, 15, m[s[6]], m[s[7]])
            g(0, 5, 10, 15, m[s[8]], m[s[9]])
            g(1, 6, 11, 12, m[s[10]], m[s[11]])
            g(2, 7, 8, 13, m[s[12]], m[s[13]])
            g(3, 4, 9, 14, m[s[14]], m[s[15]])
        }
        for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
    }
}

/// BLAKE2sp: eight BLAKE2s leaves fed 64 byte blocks round robin, combined by a root node.
public struct BLAKE2sp {
    private var leaves: [BLAKE2s]
    private var stripe = [UInt8](repeating: 0, count: 512)
    private var stripeLen = 0

    public init() {
        leaves = (0..<8).map { BLAKE2s(fanout: 8, depth: 2, nodeOffset: UInt64($0), nodeDepth: 0, innerLength: 32, lastNode: $0 == 7) }
    }

    public mutating func update(_ data: UnsafeRawBufferPointer) {
        var i = 0
        while i < data.count {
            let n = min(512 - stripeLen, data.count - i)
            stripe.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: stripeLen).copyMemory(from: data.baseAddress! + i, byteCount: n) }
            stripeLen += n
            i += n
            // Keep a full stripe buffered until more data arrives: its blocks may be the last ones.
            if stripeLen == 512 && i < data.count { flushStripe() }
        }
    }

    public mutating func update(_ bytes: [UInt8]) { bytes.withUnsafeBytes { update($0) } }

    private mutating func flushStripe() {
        stripe.withUnsafeBytes { s in
            for k in 0..<8 { leaves[k].update(UnsafeRawBufferPointer(rebasing: s[(k * 64)..<(k * 64 + 64)])) }
        }
        stripeLen = 0
    }

    public mutating func finalize() -> [UInt8] {
        stripe.withUnsafeBytes { s in
            for k in 0..<8 where stripeLen > k * 64 {
                let end = min(stripeLen, k * 64 + 64)
                leaves[k].update(UnsafeRawBufferPointer(rebasing: s[(k * 64)..<end]))
            }
        }
        var root = BLAKE2s(fanout: 8, depth: 2, nodeOffset: 0, nodeDepth: 1, innerLength: 32, lastNode: true)
        for k in 0..<8 { root.update(leaves[k].finalize()) }
        return root.finalize()
    }

    public static func hash(_ bytes: [UInt8]) -> [UInt8] {
        var h = BLAKE2sp()
        h.update(bytes)
        return h.finalize()
    }
}
