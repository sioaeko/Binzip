// SPDX-License-Identifier: MIT
// BinzipEngine - deterministic selection of incompressible regions.

enum BlockProbe {
    static let region = 65536
    private static let slots = 65536

    // Bits represent 64 KiB spans in a unit of at most 4 MiB.
    static func all(_ length: Int) -> UInt64 {
        UInt64.max >> (63 - (length - 1) / region)
    }

    static func preferStored(_ data: [UInt8], history: [[UInt8]]) -> Bool {
        data.count >= 32768 && storedMask(data, history: history) == all(data.count)
    }

    @inline(__always) private static func index(_ word: UInt64) -> Int {
        Int((UInt32(truncatingIfNeeded: word) &* 0x9E37_79B1) >> 16)
    }

    static func storedMask(_ data: [UInt8], history: [[UInt8]]) -> UInt64 {
        guard data.count >= 32768 else { return 0 }
        var mask: UInt64 = 0
        var frequencies = [Int](repeating: 0, count: 256)
        var differences = [Int](repeating: 0, count: 256)
        for start in stride(from: 0, to: data.count, by: region) {
            let length = min(region, data.count - start)
            if length < 4096 { break }
            frequencies.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
            differences.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
            for i in 0..<16 {
                let p = start + i * (length / 16)
                var previous = data[p + 255]
                for j in p..<(p + 256) {
                    let b = data[j]
                    frequencies[Int(b)] += 1
                    differences[Int(b &- previous)] += 1
                    previous = b
                }
            }
            // A flat histogram alone can hide simple deltas or repeated byte pairs.
            var deviation = 0, correlation = 0
            for f in frequencies { deviation += (f - 16) * (f - 16) }
            for f in differences { correlation += (f - 16) * (f - 16) }
            if deviation <= 6200 && correlation <= 6200 { mask |= 1 << (start / region) }
        }
        if mask == 0 { return 0 }

        // Spread anchors across the entire history, even at level 9. Dense probes
        // at all alignments detect shifted duplicates with a nearly flat histogram.
        let historyBytes = history.count * (history.first?.count ?? 0)
        var step = 16
        while step * slots < historyBytes + data.count { step *= 2 }
        var tags = [UInt64](repeating: 0, count: slots)
        for previous in history {
            previous.withUnsafeBytes { bytes in
                var p = 0
                while p <= bytes.count - 8 {
                    let word = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: p, as: UInt64.self))
                    tags[index(word)] = word
                    p += step
                }
            }
        }
        data.withUnsafeBytes { bytes in
            for start in stride(from: 0, to: bytes.count, by: region) {
                let bit = UInt64(1) << (start / region)
                let end = min(bytes.count, start + region)
                var hits = 0, p = start
                while p <= end - 8 {
                    let word = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: p, as: UInt64.self))
                    let key = index(word)
                    if mask & bit != 0 {
                        if tags[key] == word { hits += 1 }
                        if p & 2047 == 0 && p + step + 7 <= end {
                            for k in 1..<step {
                                let v = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: p + k, as: UInt64.self))
                                if tags[index(v)] == v { hits += 1 }
                            }
                        }
                        if hits >= 3 { mask &= ~bit }
                    }
                    tags[key] = word
                    p += step
                }
            }
        }
        return mask
    }
}
