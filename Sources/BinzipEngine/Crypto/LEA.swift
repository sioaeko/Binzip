// SPDX-License-Identifier: MIT
// BinzipEngine - LEA block cipher (KS X 3246 / ISO/IEC 29192-2), 128-bit block, 128/192/256-bit keys.
// Written from the published standard. Used by EGG archives (LEA-128 / LEA-256).

struct LEA {
    private static let delta: [UInt32] = [0xC3EF_E9DB, 0x4462_6B02, 0x79E2_7C8A, 0x78DF_30EC,
                                          0x715E_A49E, 0xC785_DA0A, 0xE04E_F22A, 0xE5C4_0957]
    private let rounds: Int
    private var rk: [UInt32]   // 6 words per round

    @inline(__always) private static func rol(_ x: UInt32, _ n: Int) -> UInt32 {
        let s = UInt32(n & 31)
        return s == 0 ? x : (x << s) | (x >> (32 - s))
    }

    @inline(__always) private static func ror(_ x: UInt32, _ n: Int) -> UInt32 { rol(x, 32 - (n & 31)) }

    init(key: [UInt8]) {
        precondition(key.count == 16 || key.count == 24 || key.count == 32)
        var t = (0..<(key.count / 4)).map { i in
            UInt32(key[4 * i]) | UInt32(key[4 * i + 1]) << 8 | UInt32(key[4 * i + 2]) << 16 | UInt32(key[4 * i + 3]) << 24
        }
        let d = LEA.delta
        switch key.count {
        case 16:
            rounds = 24
            rk = []
            for i in 0..<24 {
                let c = d[i % 4]
                t[0] = LEA.rol(t[0] &+ LEA.rol(c, i), 1)
                t[1] = LEA.rol(t[1] &+ LEA.rol(c, i + 1), 3)
                t[2] = LEA.rol(t[2] &+ LEA.rol(c, i + 2), 6)
                t[3] = LEA.rol(t[3] &+ LEA.rol(c, i + 3), 11)
                rk += [t[0], t[1], t[2], t[1], t[3], t[1]]
            }
        case 24:
            rounds = 28
            rk = []
            let shifts = [1, 3, 6, 11, 13, 17]
            for i in 0..<28 {
                let c = d[i % 6]
                for j in 0..<6 { t[j] = LEA.rol(t[j] &+ LEA.rol(c, i + j), shifts[j]) }
                rk += t
            }
        default:
            rounds = 32
            rk = []
            let shifts = [1, 3, 6, 11, 13, 17]
            for i in 0..<32 {
                let c = d[i % 8]
                var round: [UInt32] = []
                for j in 0..<6 {
                    let idx = (6 * i + j) % 8
                    t[idx] = LEA.rol(t[idx] &+ LEA.rol(c, i + j), shifts[j])
                    round.append(t[idx])
                }
                rk += round
            }
        }
    }

    func encryptBlock(_ input: UnsafePointer<UInt8>, _ output: UnsafeMutablePointer<UInt8>) {
        func load(_ i: Int) -> UInt32 {
            UInt32(input[i]) | UInt32(input[i + 1]) << 8 | UInt32(input[i + 2]) << 16 | UInt32(input[i + 3]) << 24
        }
        var x0 = load(0), x1 = load(4), x2 = load(8), x3 = load(12)
        rk.withUnsafeBufferPointer { k in
            for r in 0..<rounds {
                let b = 6 * r
                let n0 = LEA.rol((x0 ^ k[b]) &+ (x1 ^ k[b + 1]), 9)
                let n1 = LEA.ror((x1 ^ k[b + 2]) &+ (x2 ^ k[b + 3]), 5)
                let n2 = LEA.ror((x2 ^ k[b + 4]) &+ (x3 ^ k[b + 5]), 3)
                x3 = x0
                x0 = n0; x1 = n1; x2 = n2
            }
        }
        for (i, v) in [x0, x1, x2, x3].enumerated() {
            output[4 * i] = UInt8(v & 0xFF)
            output[4 * i + 1] = UInt8((v >> 8) & 0xFF)
            output[4 * i + 2] = UInt8((v >> 16) & 0xFF)
            output[4 * i + 3] = UInt8(v >> 24)
        }
    }

    func encrypt(_ block: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        block.withUnsafeBufferPointer { i in out.withUnsafeMutableBufferPointer { encryptBlock(i.baseAddress!, $0.baseAddress!) } }
        return out
    }
}
