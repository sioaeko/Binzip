// SPDX-License-Identifier: MIT
// BinzipEngine - AES-128/192/256 block cipher (FIPS-197), table based.

final class AES {
    private static let sbox: [UInt8] = {
        // Generate the S-box from GF(2^8) inverses and the affine transform.
        var s = [UInt8](repeating: 0, count: 256)
        var p: UInt8 = 1, q: UInt8 = 1
        repeat {
            p = p ^ (p << 1) ^ ((p & 0x80) != 0 ? 0x1B : 0)
            q ^= q << 1
            q ^= q << 2
            q ^= q << 4
            if (q & 0x80) != 0 { q ^= 0x09 }
            let x = q ^ (q << 1 | q >> 7) ^ (q << 2 | q >> 6) ^ (q << 3 | q >> 5) ^ (q << 4 | q >> 4)
            s[Int(p)] = x ^ 0x63
        } while p != 1
        s[0] = 0x63
        return s
    }()

    private static let invSbox: [UInt8] = {
        var inv = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 { inv[Int(sbox[i])] = UInt8(i) }
        return inv
    }()

    @inline(__always) private static func xtime(_ x: UInt8) -> UInt8 { (x << 1) ^ ((x & 0x80) != 0 ? 0x1B : 0) }
    private static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var a = a, b = b, r: UInt8 = 0
        while b != 0 {
            if (b & 1) != 0 { r ^= a }
            a = xtime(a)
            b >>= 1
        }
        return r
    }

    private static let te: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            let s = sbox[i]
            t[i] = UInt32(mul(s, 2)) << 24 | UInt32(s) << 16 | UInt32(s) << 8 | UInt32(mul(s, 3))
        }
        return t
    }()

    private static let td: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            let s = invSbox[i]
            t[i] = UInt32(mul(s, 14)) << 24 | UInt32(mul(s, 9)) << 16 | UInt32(mul(s, 13)) << 8 | UInt32(mul(s, 11))
        }
        return t
    }()

    @inline(__always) private static func ror(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    private let rounds: Int
    private var ek: [UInt32]
    private var dk: [UInt32]

    init(key: [UInt8]) {
        precondition(key.count == 16 || key.count == 24 || key.count == 32)
        let nk = key.count / 4
        rounds = nk + 6
        let total = 4 * (rounds + 1)
        ek = [UInt32](repeating: 0, count: total)
        for i in 0..<nk {
            ek[i] = UInt32(key[4 * i]) << 24 | UInt32(key[4 * i + 1]) << 16 | UInt32(key[4 * i + 2]) << 8 | UInt32(key[4 * i + 3])
        }
        var rcon: UInt8 = 1
        for i in nk..<total {
            var t = ek[i - 1]
            if i % nk == 0 {
                t = (t << 8) | (t >> 24)
                t = AES.subWord(t) ^ (UInt32(rcon) << 24)
                rcon = AES.xtime(rcon)
            } else if nk > 6 && i % nk == 4 {
                t = AES.subWord(t)
            }
            ek[i] = ek[i - nk] ^ t
        }
        // Decryption keys: reversed round order with InvMixColumns on inner rounds.
        dk = [UInt32](repeating: 0, count: total)
        for r in 0...rounds {
            for c in 0..<4 {
                var w = ek[(rounds - r) * 4 + c]
                if r > 0 && r < rounds {
                    let b0 = Int(w >> 24), b1 = Int((w >> 16) & 0xFF), b2 = Int((w >> 8) & 0xFF), b3 = Int(w & 0xFF)
                    w = AES.td[Int(AES.sbox[b0])] ^ AES.ror(AES.td[Int(AES.sbox[b1])], 8)
                        ^ AES.ror(AES.td[Int(AES.sbox[b2])], 16) ^ AES.ror(AES.td[Int(AES.sbox[b3])], 24)
                }
                dk[r * 4 + c] = w
            }
        }
    }

    @inline(__always) private static func subWord(_ w: UInt32) -> UInt32 {
        UInt32(sbox[Int(w >> 24)]) << 24 | UInt32(sbox[Int((w >> 16) & 0xFF)]) << 16
            | UInt32(sbox[Int((w >> 8) & 0xFF)]) << 8 | UInt32(sbox[Int(w & 0xFF)])
    }

    // Keep each lookup separately typed for Swift 6.1's constraint solver.
    @inline(__always) private static func roundWord(_ table: UnsafeBufferPointer<UInt32>,
        _ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ key: UInt32) -> UInt32 {
        let t0 = table[Int(a >> 24)]
        let t1 = ror(table[Int((b >> 16) & 0xFF)], 8)
        let t2 = ror(table[Int((c >> 8) & 0xFF)], 16)
        let t3 = ror(table[Int(d & 0xFF)], 24)
        return t0 ^ t1 ^ t2 ^ t3 ^ key
    }

    @inline(__always) private static func finalWord(_ table: UnsafeBufferPointer<UInt8>,
        _ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32, _ key: UInt32) -> UInt32 {
        let t0 = UInt32(table[Int(a >> 24)]) << 24
        let t1 = UInt32(table[Int((b >> 16) & 0xFF)]) << 16
        let t2 = UInt32(table[Int((c >> 8) & 0xFF)]) << 8
        let t3 = UInt32(table[Int(d & 0xFF)])
        return (t0 | t1 | t2 | t3) ^ key
    }

    func encryptBlock(_ input: UnsafePointer<UInt8>, _ output: UnsafeMutablePointer<UInt8>) {
        AES.te.withUnsafeBufferPointer { te in
            AES.sbox.withUnsafeBufferPointer { sb in
                ek.withUnsafeBufferPointer { k in
                    var s0 = load(input, 0) ^ k[0], s1 = load(input, 4) ^ k[1]
                    var s2 = load(input, 8) ^ k[2], s3 = load(input, 12) ^ k[3]
                    var r = 1
                    while r < rounds {
                        let t0 = AES.roundWord(te, s0, s1, s2, s3, k[4 * r])
                        let t1 = AES.roundWord(te, s1, s2, s3, s0, k[4 * r + 1])
                        let t2 = AES.roundWord(te, s2, s3, s0, s1, k[4 * r + 2])
                        let t3 = AES.roundWord(te, s3, s0, s1, s2, k[4 * r + 3])
                        s0 = t0; s1 = t1; s2 = t2; s3 = t3
                        r += 1
                    }
                    let o = 4 * rounds
                    let f0 = AES.finalWord(sb, s0, s1, s2, s3, k[o])
                    let f1 = AES.finalWord(sb, s1, s2, s3, s0, k[o + 1])
                    let f2 = AES.finalWord(sb, s2, s3, s0, s1, k[o + 2])
                    let f3 = AES.finalWord(sb, s3, s0, s1, s2, k[o + 3])
                    store(output, 0, f0); store(output, 4, f1); store(output, 8, f2); store(output, 12, f3)
                }
            }
        }
    }

    func decryptBlock(_ input: UnsafePointer<UInt8>, _ output: UnsafeMutablePointer<UInt8>) {
        AES.td.withUnsafeBufferPointer { td in
            AES.invSbox.withUnsafeBufferPointer { sb in
                dk.withUnsafeBufferPointer { k in
                    var s0 = load(input, 0) ^ k[0], s1 = load(input, 4) ^ k[1]
                    var s2 = load(input, 8) ^ k[2], s3 = load(input, 12) ^ k[3]
                    var r = 1
                    while r < rounds {
                        let t0 = AES.roundWord(td, s0, s3, s2, s1, k[4 * r])
                        let t1 = AES.roundWord(td, s1, s0, s3, s2, k[4 * r + 1])
                        let t2 = AES.roundWord(td, s2, s1, s0, s3, k[4 * r + 2])
                        let t3 = AES.roundWord(td, s3, s2, s1, s0, k[4 * r + 3])
                        s0 = t0; s1 = t1; s2 = t2; s3 = t3
                        r += 1
                    }
                    let o = 4 * rounds
                    let f0 = AES.finalWord(sb, s0, s3, s2, s1, k[o])
                    let f1 = AES.finalWord(sb, s1, s0, s3, s2, k[o + 1])
                    let f2 = AES.finalWord(sb, s2, s1, s0, s3, k[o + 2])
                    let f3 = AES.finalWord(sb, s3, s2, s1, s0, k[o + 3])
                    store(output, 0, f0); store(output, 4, f1); store(output, 8, f2); store(output, 12, f3)
                }
            }
        }
    }

    func encrypt(_ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        block.withUnsafeBufferPointer { i in out.withUnsafeMutableBufferPointer { encryptBlock(i.baseAddress!, $0.baseAddress!) } }
        return out
    }

    func decrypt(_ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        block.withUnsafeBufferPointer { i in out.withUnsafeMutableBufferPointer { decryptBlock(i.baseAddress!, $0.baseAddress!) } }
        return out
    }
}

@inline(__always) private func load(_ p: UnsafePointer<UInt8>, _ i: Int) -> UInt32 {
    UInt32(p[i]) << 24 | UInt32(p[i + 1]) << 16 | UInt32(p[i + 2]) << 8 | UInt32(p[i + 3])
}

@inline(__always) private func store(_ p: UnsafeMutablePointer<UInt8>, _ i: Int, _ v: UInt32) {
    p[i] = UInt8(v >> 24); p[i + 1] = UInt8((v >> 16) & 0xFF); p[i + 2] = UInt8((v >> 8) & 0xFF); p[i + 3] = UInt8(v & 0xFF)
}
