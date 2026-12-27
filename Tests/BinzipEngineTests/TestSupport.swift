import Foundation
@testable import BinzipEngine

enum TestData {
    static func random(_ n: Int, seed: UInt64 = 42) -> [UInt8] {
        var x = seed
        var out = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17
            out[i] = UInt8(truncatingIfNeeded: x)
        }
        return out
    }

    /// Compressible text-like data.
    static func text(_ n: Int) -> [UInt8] {
        let words = ["archive", "binzip", "압축", "deflate", "the", "quick", "brown", "fox", "jumps", "over",
                     "lazy", "dog", "한글", "파일", "0123456789", "\n", "lorem", "ipsum"]
        var out: [UInt8] = []
        var x: UInt64 = 7
        while out.count < n {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17
            out.append(contentsOf: Array(words[Int(x % UInt64(words.count))].utf8))
            out.append(32)
        }
        return Array(out[0..<n])
    }

    static func fixture(_ name: String) -> URL {
        Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)!
    }

    static func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("binzip-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
