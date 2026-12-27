// SPDX-License-Identifier: MIT
// BinzipEngine - bzip2 encoder written from the format description: RLE1, Burrows-Wheeler
// transform (cyclic prefix doubling), move-to-front with RUNA/RUNB zero runs, and up to six
// Huffman tables refined over four passes, with per-block and per-stream CRCs.

import Foundation

/// MSB-first bit writer.
private struct MSBBitWriter {
    var out: [UInt8] = []
    private var acc: UInt64 = 0
    private var count = 0

    @inline(__always)
    mutating func put(_ value: UInt32, _ bits: Int) {
        acc = (acc << UInt64(bits)) | UInt64(value & UInt32((UInt64(1) << UInt64(bits)) - 1))
        count += bits
        while count >= 8 {
            count -= 8
            out.append(UInt8(truncatingIfNeeded: acc >> UInt64(count)))
        }
    }

    mutating func flushToByte() {
        if count > 0 {
            out.append(UInt8(truncatingIfNeeded: acc << UInt64(8 - count)))
            count = 0
        }
        acc = 0
    }
}

/// Compresses everything written to it into a bzip2 stream on `output`. Call `finish()`.
public final class BZip2WriteStream: WriteStream {
    private let output: WriteStream
    private let level: Int
    private let blockLimit: Int
    private var block = [UInt8]()
    private var blockCRC = CRC32BZip2()
    private var combinedCRC: UInt32 = 0
    private var runByte: Int = -1
    private var runLength = 0
    private var bits = MSBBitWriter()
    private var finished = false

    public init(_ output: WriteStream, level: Int) throws {
        self.output = output
        self.level = max(1, min(9, level))
        blockLimit = self.level * 100_000 - 19
        block.reserveCapacity(blockLimit + 8)
        bits.put(0x42, 8); bits.put(0x5A, 8); bits.put(0x68, 8); bits.put(UInt32(0x30 + self.level), 8)
    }

    public func write(_ buffer: UnsafeRawBufferPointer) throws {
        for b in buffer {
            if Int(b) == runByte && runLength < 255 {
                runLength += 1
            } else {
                try flushRun()
                runByte = Int(b)
                runLength = 1
            }
        }
    }

    /// RLE1: runs of 4..255 equal bytes become 4 bytes plus a count byte.
    private func flushRun() throws {
        guard runByte >= 0 else { return }
        if block.count + 5 > blockLimit { try compressBlock() }
        let b = UInt8(runByte)
        for _ in 0..<runLength { blockCRC.update(byte: b) }
        if runLength < 4 {
            for _ in 0..<runLength { block.append(b) }
        } else {
            block.append(b); block.append(b); block.append(b); block.append(b)
            block.append(UInt8(runLength - 4))
        }
        runByte = -1
        runLength = 0
    }

    public func finish() throws {
        guard !finished else { return }
        try flushRun()
        if !block.isEmpty { try compressBlock() }
        bits.put(0x177245, 24); bits.put(0x385090, 24)
        bits.put(combinedCRC, 32)
        bits.flushToByte()
        try emit()
        finished = true
    }

    private func emit() throws {
        if !bits.out.isEmpty {
            try output.write(bits.out)
            bits.out.removeAll(keepingCapacity: true)
        }
    }

    // MARK: block

    /// Sorted rotation start positions (cyclic prefix doubling with counting sorts).
    static func sortRotations(_ data: [UInt8]) -> [Int32] {
        let n = data.count
        var sa = [Int32](repeating: 0, count: n)
        var rank = [Int32](repeating: 0, count: n)
        var tmp = [Int32](repeating: 0, count: n)
        var cnt = [Int32](repeating: 0, count: max(256, n) + 1)

        for b in data { cnt[Int(b) + 1] += 1 }
        for i in 0..<256 { cnt[i + 1] += cnt[i] }
        for i in 0..<n {
            let b = Int(data[i])
            sa[Int(cnt[b])] = Int32(i)
            cnt[b] += 1
        }
        var classes: Int32 = 0
        for j in 0..<n {
            if j > 0 && data[Int(sa[j])] != data[Int(sa[j - 1])] { classes += 1 }
            rank[Int(sa[j])] = classes
        }
        classes += 1

        var k = 1
        while Int(classes) < n && k < n {
            // order by second key: position p = sa[j] - k
            for j in 0..<n {
                var p = Int(sa[j]) - k
                if p < 0 { p += n }
                tmp[j] = Int32(p)
            }
            // stable counting sort by first key
            for i in 0...Int(classes) { cnt[i] = 0 }
            for i in 0..<n { cnt[Int(rank[i]) + 1] += 1 }
            for i in 0..<Int(classes) { cnt[i + 1] += cnt[i] }
            for j in 0..<n {
                let p = Int(tmp[j])
                let r = Int(rank[p])
                sa[Int(cnt[r])] = Int32(p)
                cnt[r] += 1
            }
            // new ranks
            var newRank = tmp
            var c: Int32 = 0
            newRank[Int(sa[0])] = 0
            for j in 1..<n {
                let a = Int(sa[j]), b = Int(sa[j - 1])
                let a2 = (a + k) % n, b2 = (b + k) % n
                if rank[a] != rank[b] || rank[a2] != rank[b2] { c += 1 }
                newRank[a] = c
            }
            tmp = rank
            rank = newRank
            classes = c + 1
            k <<= 1
        }
        return sa
    }

    private func compressBlock() throws {
        let n = block.count
        let crc = blockCRC.value
        combinedCRC = ((combinedCRC << 1) | (combinedCRC >> 31)) ^ crc

        // BWT
        let sa = BZip2WriteStream.sortRotations(block)
        var origPtr = 0
        var last = [UInt8](repeating: 0, count: n)
        for j in 0..<n {
            let s = Int(sa[j])
            if s == 0 { origPtr = j }
            last[j] = block[s == 0 ? n - 1 : s - 1]
        }

        // symbol map
        var inUse = [Bool](repeating: false, count: 256)
        for b in block { inUse[Int(b)] = true }
        var seqOf = [Int](repeating: 0, count: 256)
        var nInUse = 0
        for i in 0..<256 where inUse[i] { seqOf[i] = nInUse; nInUse += 1 }
        let alphaSize = nInUse + 2
        let eob = nInUse + 1

        // MTF + RUNA/RUNB
        var mtf = Array(0..<nInUse)
        var symbols: [UInt16] = []
        symbols.reserveCapacity(n + 1)
        var freq = [Int](repeating: 0, count: alphaSize)
        var zPend = 0
        func flushZeros() {
            guard zPend > 0 else { return }
            zPend -= 1
            while true {
                let s: UInt16 = (zPend & 1) != 0 ? 1 : 0
                symbols.append(s)
                freq[Int(s)] += 1
                if zPend < 2 { break }
                zPend = (zPend - 2) / 2
            }
            zPend = 0
        }
        for b in last {
            let seq = seqOf[Int(b)]
            if mtf[0] == seq {
                zPend += 1
                continue
            }
            flushZeros()
            var j = 1
            while mtf[j] != seq { j += 1 }
            mtf.remove(at: j)
            mtf.insert(seq, at: 0)
            symbols.append(UInt16(j + 1))
            freq[j + 1] += 1
        }
        flushZeros()
        symbols.append(UInt16(eob))
        freq[eob] += 1

        // Huffman tables
        let nMTF = symbols.count
        let nGroups = nMTF < 200 ? 2 : nMTF < 600 ? 3 : nMTF < 1200 ? 4 : nMTF < 2400 ? 5 : 6
        var lens = [[UInt8]](repeating: [UInt8](repeating: 15, count: alphaSize), count: nGroups)
        // initial tables: contiguous symbol ranges with roughly equal frequency
        var remaining = nMTF
        var gs = 0
        for t in 0..<nGroups {
            let target = remaining / (nGroups - t)
            var ge = gs - 1
            var acc = 0
            while acc < target && ge < alphaSize - 1 {
                ge += 1
                acc += freq[ge]
            }
            for v in 0..<alphaSize { lens[t][v] = (v >= gs && v <= ge) ? 0 : 15 }
            gs = ge + 1
            remaining -= acc
        }

        let nSelectors = (nMTF + 49) / 50
        var selectors = [UInt8](repeating: 0, count: nSelectors)
        for _ in 0..<4 {
            var rfreq = [[Int]](repeating: [Int](repeating: 0, count: alphaSize), count: nGroups)
            var start = 0
            var sel = 0
            while start < nMTF {
                let end = min(start + 50, nMTF)
                var best = 0
                var bestCost = Int.max
                for t in 0..<nGroups {
                    var cost = 0
                    for i in start..<end { cost += Int(lens[t][Int(symbols[i])]) }
                    if cost < bestCost { bestCost = cost; best = t }
                }
                selectors[sel] = UInt8(best)
                for i in start..<end { rfreq[best][Int(symbols[i])] += 1 }
                sel += 1
                start = end
            }
            for t in 0..<nGroups {
                // every symbol needs a code (lengths 1...17)
                lens[t] = huffmanLengths(rfreq[t].map { $0 + 1 }, limit: 17)
            }
        }

        // canonical codes (MSB-first, ordered by length then symbol)
        var codes = [[UInt32]](repeating: [UInt32](repeating: 0, count: alphaSize), count: nGroups)
        for t in 0..<nGroups {
            let minLen = Int(lens[t].min()!), maxLen = Int(lens[t].max()!)
            var vec: UInt32 = 0
            for l in minLen...maxLen {
                for s in 0..<alphaSize where Int(lens[t][s]) == l {
                    codes[t][s] = vec
                    vec += 1
                }
                vec <<= 1
            }
        }

        // block header
        bits.put(0x314159, 24); bits.put(0x265359, 24)
        bits.put(crc, 32)
        bits.put(0, 1)
        bits.put(UInt32(origPtr), 24)
        var used16: UInt32 = 0
        for i in 0..<16 where (0..<16).contains(where: { inUse[i * 16 + $0] }) { used16 |= 0x8000 >> UInt32(i) }
        bits.put(used16, 16)
        for i in 0..<16 where (used16 & (0x8000 >> UInt32(i))) != 0 {
            var w: UInt32 = 0
            for j in 0..<16 where inUse[i * 16 + j] { w |= 0x8000 >> UInt32(j) }
            bits.put(w, 16)
        }
        bits.put(UInt32(nGroups), 3)
        bits.put(UInt32(nSelectors), 15)
        var order = Array(0..<UInt8(nGroups))
        for s in selectors {
            let j = order.firstIndex(of: s)!
            for _ in 0..<j { bits.put(1, 1) }
            bits.put(0, 1)
            order.remove(at: j)
            order.insert(s, at: 0)
        }
        for t in 0..<nGroups {
            var curr = Int(lens[t][0])
            bits.put(UInt32(curr), 5)
            for s in 0..<alphaSize {
                let l = Int(lens[t][s])
                while curr < l { bits.put(2, 2); curr += 1 }
                while curr > l { bits.put(3, 2); curr -= 1 }
                bits.put(0, 1)
            }
        }
        // symbols
        for (i, s) in symbols.enumerated() {
            let t = Int(selectors[i / 50])
            bits.put(codes[t][Int(s)], Int(lens[t][Int(s)]))
            if bits.out.count > 1 << 16 { try emit() }
        }
        try emit()

        block.removeAll(keepingCapacity: true)
        blockCRC = CRC32BZip2()
    }
}

public enum BZip2 {
    public static func compress(_ data: [UInt8], level: Int = 9) throws -> [UInt8] {
        let sink = MemoryWriteStream()
        let w = try BZip2WriteStream(sink, level: level)
        try w.write(data)
        try w.finish()
        return sink.data
    }
}
