// SPDX-License-Identifier: MIT
// BinzipEngine - bzip2 decoder (Burrows-Wheeler + MTF + Huffman), written from the format
// description. Supports concatenated streams and verifies block and stream CRCs.

import Foundation

/// MSB-first bit reader over a ReadStream.
final class MSBBitReader {
    private let input: ReadStream
    private var buf = [UInt8](repeating: 0, count: 64 * 1024)
    private var pos = 0
    private var end = 0
    private var acc: UInt64 = 0
    private var count = 0
    private(set) var exhausted = false

    init(_ input: ReadStream) { self.input = input }

    @inline(__always)
    private func fill(_ n: Int) throws {
        while count < n {
            if pos == end {
                end = try buf.withUnsafeMutableBytes { try input.read(into: $0) }
                pos = 0
                if end == 0 {
                    exhausted = true
                    throw ArchiveError(.truncated, "bzip2 stream")
                }
            }
            acc = (acc << 8) | UInt64(buf[pos])
            pos += 1
            count += 8
        }
    }

    @inline(__always)
    func bits(_ n: Int) throws -> UInt32 {
        try fill(n)
        count -= n
        return UInt32((acc >> UInt64(count)) & ((1 << UInt64(n)) - 1))
    }

    @inline(__always)
    func bit() throws -> Bool { try bits(1) == 1 }

    /// Peeks up to n bits, padding with zeros at the end of input.
    @inline(__always)
    func peek(_ n: Int) throws -> UInt32 {
        do { try fill(n) } catch {
            if count == 0 { throw error }
            let pad = n - count
            return UInt32((acc << UInt64(pad)) & ((1 << UInt64(n)) - 1))
        }
        return UInt32((acc >> UInt64(count - n)) & ((1 << UInt64(n)) - 1))
    }

    @inline(__always)
    func consume(_ n: Int) throws {
        if count < n { try fill(n) }
        count -= n
    }

    func alignToByte() { count -= count % 8 }

    /// True if no more input exists after the current position.
    func atEnd() throws -> Bool {
        if count >= 8 { return false }
        if pos < end { return false }
        end = try buf.withUnsafeMutableBytes { try input.read(into: $0) }
        pos = 0
        return end == 0
    }
}

public final class BZip2DecodeStream: ReadStream {
    /// `.alz` is ALZip's variant: no stream header, 32-bit "DLZ\u{1}" block markers without
    /// block CRC or randomisation bit, and a bit-aligned "DLZ\u{2}" end marker without stream CRC.
    public enum Variant { case standard, alz }

    private let br: MSBBitReader
    private let variant: Variant
    private var blockSize100k = 0
    private var tt: [UInt32] = []
    private var streamCRC: UInt32 = 0
    private var finished = false
    private var started = false

    // output state of the current block
    private var blockLength = 0
    private var tPos: UInt32 = 0
    private var produced = 0          // symbols taken from the BWT output
    private var lastByte = -1
    private var runCount = 0
    private var pendingRun = 0
    private var pendingByte: UInt8 = 0
    private var blockCRC = CRC32BZip2()
    private var expectedBlockCRC: UInt32 = 0
    private var inBlock = false

    public init(_ input: ReadStream, variant: Variant = .standard) {
        br = MSBBitReader(input)
        self.variant = variant
    }

    private func readStreamHeader() throws -> Bool {
        let b = try br.bits(8), z = try br.bits(8), h = try br.bits(8), level = try br.bits(8)
        guard b == 0x42, z == 0x5A, h == 0x68, level >= 0x31, level <= 0x39 else {
            throw ArchiveError.corrupt("not a bzip2 stream")
        }
        blockSize100k = Int(level - 0x30)
        if tt.count < blockSize100k * 100_000 { tt = [UInt32](repeating: 0, count: blockSize100k * 100_000) }
        streamCRC = 0
        return true
    }

    /// Reads the next block; returns false at the end of all streams.
    private func nextBlock() throws -> Bool {
        if !started {
            started = true
            if variant == .alz {
                blockSize100k = 9
                tt = [UInt32](repeating: 0, count: 900_000)
            } else {
                _ = try readStreamHeader()
            }
        }
        if variant == .alz {
            let marker = try br.bits(32)
            if marker == 0x444C_5A01 {
                try decodeBlock()
                return true
            }
            if marker == 0x444C_5A02 { return false }
            throw ArchiveError.corrupt("bad ALZ bzip2 block marker")
        }
        while true {
            let magicHi = try br.bits(24)
            let magicLo = try br.bits(24)
            if magicHi == 0x314159 && magicLo == 0x265359 {
                try decodeBlock()
                return true
            }
            if magicHi == 0x177245 && magicLo == 0x385090 {
                let stored = try br.bits(32)
                if stored != streamCRC { throw ArchiveError(.crcMismatch, "bzip2 stream CRC") }
                br.alignToByte()
                // concatenated stream?
                if try br.atEnd() { return false }
                let peek = try? br.peek(8)
                if peek != 0x42 { return false }
                _ = try readStreamHeader()
                continue
            }
            throw ArchiveError.corrupt("bad bzip2 block magic")
        }
    }

    private func decodeBlock() throws {
        if variant == .standard {
            expectedBlockCRC = try br.bits(32)
            if try br.bit() { throw ArchiveError(.unsupportedMethod, "randomised bzip2 blocks") }
        }
        let origPtr = Int(try br.bits(24))

        // symbol map
        let used16 = try br.bits(16)
        var seqToUnseq = [UInt8]()
        for i in 0..<16 where (used16 & (0x8000 >> UInt32(i))) != 0 {
            let bits16 = try br.bits(16)
            for j in 0..<16 where (bits16 & (0x8000 >> UInt32(j))) != 0 {
                seqToUnseq.append(UInt8(i * 16 + j))
            }
        }
        if seqToUnseq.isEmpty { throw ArchiveError.corrupt("bzip2 empty symbol map") }
        let alphaSize = seqToUnseq.count + 2

        let nGroups = Int(try br.bits(3))
        guard (2...6).contains(nGroups) else { throw ArchiveError.corrupt("bzip2 group count") }
        let nSelectors = Int(try br.bits(15))
        guard nSelectors >= 1 else { throw ArchiveError.corrupt("bzip2 selectors") }
        var mtfGroups = Array(0..<UInt8(nGroups))
        var selectors = [UInt8](repeating: 0, count: nSelectors)
        for i in 0..<nSelectors {
            var j = 0
            while try br.bit() {
                j += 1
                if j >= nGroups { throw ArchiveError.corrupt("bzip2 selector") }
            }
            let v = mtfGroups[j]
            mtfGroups.remove(at: j)
            mtfGroups.insert(v, at: 0)
            selectors[i] = v
        }

        // code lengths and decoding tables per group
        var limits = [[Int32]](), bases = [[Int32]](), perms = [[Int]](), minLens = [Int]()
        for _ in 0..<nGroups {
            var lens = [Int](repeating: 0, count: alphaSize)
            var curr = Int(try br.bits(5))
            for s in 0..<alphaSize {
                while true {
                    guard (1...20).contains(curr) else { throw ArchiveError.corrupt("bzip2 code length") }
                    if !(try br.bit()) { break }
                    curr += (try br.bit()) ? -1 : 1
                }
                lens[s] = curr
            }
            let minLen = lens.min()!, maxLen = lens.max()!
            var perm = [Int]()
            for l in minLen...maxLen { for s in 0..<alphaSize where lens[s] == l { perm.append(s) } }
            var limit = [Int32](repeating: -1, count: 22)
            var base = [Int32](repeating: 0, count: 22)
            var count = [Int](repeating: 0, count: 22)
            for l in lens { count[l] += 1 }
            var code: Int32 = 0, idx: Int32 = 0
            for l in minLen...maxLen {
                base[l] = idx - code     // perm index = code + base[l]
                code += Int32(count[l])
                idx += Int32(count[l])
                limit[l] = code - 1
                code <<= 1
            }
            limits.append(limit); bases.append(base); perms.append(perm); minLens.append(minLen)
        }

        // MTF / RLE2 decoding
        var mtf = (0..<seqToUnseq.count).map { UInt8($0) }
        var unzftab = [Int](repeating: 0, count: 256)
        let limitTT = blockSize100k * 100_000
        var count = 0
        var groupPos = 0
        var selIdx = -1
        var g = 0
        var runLength = 0
        var runBit = 1
        let eob = alphaSize - 1

        func decodeSymbol() throws -> Int {
            if groupPos == 0 {
                selIdx += 1
                guard selIdx < nSelectors else { throw ArchiveError.corrupt("bzip2 selector overflow") }
                g = Int(selectors[selIdx])
                groupPos = 50
            }
            groupPos -= 1
            var len = minLens[g]
            var code = Int32(try br.peek(len))
            let lim = limits[g]
            while len <= 20 && code > lim[len] {
                len += 1
                code = Int32(try br.peek(len))
            }
            guard len <= 20 else { throw ArchiveError.corrupt("bzip2 Huffman code") }
            try br.consume(len)
            let idx = Int(code + bases[g][len])
            guard idx >= 0 && idx < perms[g].count else { throw ArchiveError.corrupt("bzip2 Huffman index") }
            return perms[g][idx]
        }

        func flushRun() throws {
            if runLength > 0 {
                let b = seqToUnseq[Int(mtf[0])]
                guard count + runLength <= limitTT else { throw ArchiveError.corrupt("bzip2 block overflow") }
                unzftab[Int(b)] += runLength
                for _ in 0..<runLength { tt[count] = UInt32(b); count += 1 }
                runLength = 0
                runBit = 1
            }
        }

        while true {
            let sym = try decodeSymbol()
            if sym <= 1 { // RUNA / RUNB
                runLength += (sym + 1) * runBit
                runBit <<= 1
                if runLength > limitTT { throw ArchiveError.corrupt("bzip2 run too long") }
                continue
            }
            try flushRun()
            if sym == eob { break }
            let k = sym - 1
            guard k < mtf.count else { throw ArchiveError.corrupt("bzip2 MTF index") }
            let v = mtf[k]
            mtf.remove(at: k)
            mtf.insert(v, at: 0)
            let b = seqToUnseq[Int(v)]
            guard count < limitTT else { throw ArchiveError.corrupt("bzip2 block overflow") }
            unzftab[Int(b)] += 1
            tt[count] = UInt32(b)
            count += 1
        }
        guard origPtr < count else { throw ArchiveError.corrupt("bzip2 origPtr") }

        // inverse BWT
        var cftab = [Int](repeating: 0, count: 257)
        for i in 0..<256 { cftab[i + 1] = cftab[i] + unzftab[i] }
        tt.withUnsafeMutableBufferPointer { t in
            for i in 0..<count {
                let b = Int(t[i] & 0xFF)
                t[cftab[b]] |= UInt32(i) << 8
                cftab[b] += 1
            }
        }
        blockLength = count
        tPos = tt[origPtr] >> 8
        produced = 0
        lastByte = -1
        runCount = 0
        pendingRun = 0
        blockCRC = CRC32BZip2()
        inBlock = true
    }

    private func endBlock() throws {
        if variant == .alz {
            inBlock = false
            return
        }
        if blockCRC.value != expectedBlockCRC { throw ArchiveError(.crcMismatch, "bzip2 block CRC") }
        streamCRC = ((streamCRC << 1) | (streamCRC >> 31)) ^ expectedBlockCRC
        inBlock = false
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let out = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        var n = 0
        while n < buffer.count {
            if pendingRun > 0 {
                out[n] = pendingByte
                blockCRC.update(byte: pendingByte)
                n += 1
                pendingRun -= 1
                continue
            }
            if !inBlock {
                if finished { break }
                if try !nextBlock() {
                    finished = true
                    break
                }
                continue
            }
            if produced >= blockLength {
                try endBlock()
                continue
            }
            // next byte from the BWT
            let entry = tt[Int(tPos)]
            let b = UInt8(entry & 0xFF)
            tPos = entry >> 8
            produced += 1
            // RLE1: four equal bytes are followed by a repeat count
            if runCount == 4 {
                pendingRun = Int(b)
                pendingByte = UInt8(lastByte)
                runCount = 0
                lastByte = -1
                continue
            }
            if Int(b) == lastByte {
                runCount += 1
            } else {
                runCount = 1
                lastByte = Int(b)
            }
            out[n] = b
            blockCRC.update(byte: b)
            n += 1
        }
        return n
    }
}
