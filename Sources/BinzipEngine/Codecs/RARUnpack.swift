// SPDX-License-Identifier: MIT
// BinzipEngine - RAR LZ decoders: the RAR 5.0 algorithm and the RAR 2.9/3.x ("v29") algorithm.
// Written from public descriptions of the bitstreams and black-box analysis of archives made
// by RARLAB's own tools; no unrar code was used. Read only: RAR's license does not allow
// building a compatible compressor from this knowledge, and Binzip does not try to.
//
// Both formats are MSB-first bitstreams of canonical Huffman codes over a sliding window,
// optionally followed by post-processing filters (E8/E9 call translation, delta, ARM) applied
// to ranges of the output. RAR 3.x PPMd text blocks use the shared PPMd var.H model
// (PPMd7.swift) with RAR's range coder. Custom RarVM programs are reported as unsupported.

import Foundation

// MARK: - Bit input

/// MSB-first bit reader over a byte stream. Reading past the end yields zero bits; callers
/// check `overrun` to detect truncated input.
final class RARBitInput {
    private let src: ReadStream
    private var buf = [UInt8](repeating: 0, count: 64 * 1024)
    private var bufPos = 0
    private var bufLen = 0
    private var bits: UInt64 = 0    // next bit is bit 63
    private var count = 0           // valid bits in `bits`
    private var eof = false
    private var loadedBytes: Int64 = 0
    /// Bits consumed so far.
    private(set) var position: Int64 = 0

    init(_ src: ReadStream) { self.src = src }

    /// True once more bits were consumed than the input holds.
    var overrun: Bool { eof && position > loadedBytes * 8 }
    /// True when every real input bit has been consumed.
    var exhausted: Bool {
        if !eof && bufPos == bufLen && count == 0 { try? refill() }
        return eof && position >= loadedBytes * 8
    }

    private func refill() throws {
        bufLen = try buf.withUnsafeMutableBytes { try src.read(into: $0) }
        bufPos = 0
        if bufLen == 0 { eof = true }
    }

    @inline(__always) private func fill() throws {
        while count <= 56 {
            if bufPos == bufLen {
                if eof {
                    count = 64 // zero padding
                    return
                }
                try refill()
                if bufLen == 0 { count = 64; return }
            }
            bits |= UInt64(buf[bufPos]) << UInt64(56 - count)
            bufPos += 1
            loadedBytes += 1
            count += 8
        }
    }

    /// Next `n` bits (1...32) without consuming them.
    @inline(__always) func peek(_ n: Int) throws -> UInt32 {
        if count < n { try fill() }
        return UInt32(truncatingIfNeeded: bits >> UInt64(64 - n))
    }

    @inline(__always) func skip(_ n: Int) throws {
        if count < n { try fill() }
        bits <<= UInt64(n)
        count -= n
        position += Int64(n)
    }

    @inline(__always) func read(_ n: Int) throws -> UInt32 {
        if n == 0 { return 0 }
        let v = try peek(n)
        try skip(n)
        return v
    }

    func readWide(_ n: Int) throws -> UInt64 {
        if n <= 32 { return UInt64(try read(n)) }
        let hi = UInt64(try read(n - 32))
        return hi << 32 | UInt64(try read(32))
    }

    func alignToByte() throws {
        let r = Int(position & 7)
        if r != 0 { try skip(8 - r) }
    }

    /// Skips forward to an absolute bit position.
    func skip(toBit target: Int64) throws {
        var left = target - position
        if left < 0 { throw ArchiveError.corrupt("RAR block overlaps the next one") }
        while left > 0 {
            let n = Int(min(left, 32))
            try skip(n)
            left -= Int64(n)
        }
    }
}

// MARK: - Canonical Huffman decoder

struct RARHuffman {
    private static let quickBits = 10
    private var quick = [UInt16](repeating: 0, count: 1 << RARHuffman.quickBits) // sym << 4 | len
    private var limit = [UInt32](repeating: 0, count: 17)   // exclusive, 16 bit left justified
    private var first = [UInt32](repeating: 0, count: 17)
    private var offset = [Int](repeating: 0, count: 17)
    private var symbols: [UInt16] = []
    private(set) var isEmpty = true

    init() {}

    mutating func build(_ lengths: ArraySlice<UInt8>) throws {
        var counts = [Int](repeating: 0, count: 16)
        for l in lengths where l > 0 {
            guard l < 16 else { throw ArchiveError.corrupt("RAR Huffman length") }
            counts[Int(l)] += 1
        }
        var next = [Int](repeating: 0, count: 17)
        var total = 0
        for l in 1..<16 {
            offset[l] = total
            next[l] = total
            total += counts[l]
        }
        symbols = [UInt16](repeating: 0, count: total)
        for (i, l) in lengths.enumerated() where l > 0 {
            symbols[next[Int(l)]] = UInt16(i)
            next[Int(l)] += 1
        }
        var code: UInt32 = 0
        for l in 1..<16 {
            first[l] = code
            code += UInt32(counts[l]) << UInt32(16 - l)
            if code > 0x10000 { throw ArchiveError.corrupt("RAR Huffman table oversubscribed") }
            limit[l] = code
        }
        limit[16] = code
        isEmpty = total == 0
        for i in 0..<quick.count { quick[i] = 0 }
        let qb = RARHuffman.quickBits
        for l in 1...qb {
            for k in 0..<counts[l] {
                let sym = symbols[offset[l] + k]
                let c = (first[l] + UInt32(k) << UInt32(16 - l)) >> UInt32(16 - qb)
                let span = 1 << (qb - l)
                for j in 0..<span { quick[Int(c) + j] = sym << 4 | UInt16(l) }
            }
        }
    }

    @inline(__always) func decode(_ input: RARBitInput) throws -> Int {
        let v = try input.peek(16)
        let q = quick[Int(v >> UInt32(16 - RARHuffman.quickBits))]
        if q != 0 {
            try input.skip(Int(q & 15))
            return Int(q >> 4)
        }
        for l in (RARHuffman.quickBits + 1)..<16 where v < limit[l] {
            try input.skip(l)
            let idx = offset[l] + Int((v - first[l]) >> UInt32(16 - l))
            guard idx < symbols.count else { break }
            return Int(symbols[idx])
        }
        throw ArchiveError.corrupt("invalid RAR Huffman code")
    }
}

// MARK: - Shared window, output and filter engine

class RARUnpacker {
    enum FilterKind: Equatable {
        case delta(channels: Int)
        case e8(e9: Bool, wrap: Bool)   // wrap: RAR 5.0 reduces the offset modulo 16 MB
        case arm
        case audio(channels: Int)              // RAR 3.x adaptive linear predictor
        case rgb(width: Int, posR: Int)        // RAR 3.x true color predictor
    }

    struct Filter {
        var start: Int64
        var length: Int
        var kind: FilterKind
    }

    let windowSize: Int
    let mask: Int
    let window: UnsafeMutablePointer<UInt8>

    /// Absolute number of bytes decoded into the window.
    var unpPos: Int64 = 0
    /// Absolute number of bytes handed to the consumer.
    private(set) var wrPos: Int64 = 0
    private var fileStart: Int64 = 0
    private(set) var fileEnd: Int64 = .max
    var filters: [Filter] = []
    private var filtered: [UInt8] = []
    private var filteredPos = 0
    var input: RARBitInput!
    /// The decoder saw the end of the current file's data.
    var fileDone = false
    private var started = false

    /// `dictionarySize` is the archive's window; `totalHint` (sum of the sizes that will be
    /// decoded with this window, -1 = unknown) keeps the allocation small for small files.
    init(dictionarySize: Int64, totalHint: Int64) {
        let maxFilter: Int64 = 8 << 20
        var want = max(dictionarySize, maxFilter)
        if totalHint >= 0 { want = min(want, totalHint + 16) }
        want = max(want, 1 << 16)
        var size = 1 << 16
        while Int64(size) < want { size <<= 1 }
        windowSize = size
        mask = size - 1
        window = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        window.initialize(repeating: 0, count: size)
    }

    deinit { window.deallocate() }

    // Subclass hooks.
    func resetState() {}
    func beginFile() throws {}
    func finishPreviousFile() throws {}
    func decodeMore(until target: Int64) throws { fatalError("abstract") }

    /// Starts the next file. `solid` keeps the window and decoder state of the previous one.
    func startFile(_ packed: ReadStream, size: Int64, solid: Bool) throws {
        if started {
            if solid {
                if wrPos != unpPos || (fileEnd != .max && wrPos != fileEnd) {
                    throw ArchiveError(.corrupted, "solid RAR stream out of sync")
                }
                try finishPreviousFile()
            }
        }
        started = true
        if !solid {
            resetState()
            filters.removeAll()
        }
        unpPos = wrPos  // drop anything decoded past the previous file
        filtered = []
        filteredPos = 0
        fileStart = wrPos
        fileEnd = size >= 0 ? fileStart + size : .max
        input = RARBitInput(packed)
        fileDone = false
        try beginFile()
    }

    /// Reads decoded bytes of the current file.
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard buffer.count > 0 else { return 0 }
        while true {
            if filteredPos < filtered.count {
                let n = min(buffer.count, filtered.count - filteredPos)
                filtered.withUnsafeBytes { buffer.baseAddress!.copyMemory(from: $0.baseAddress! + filteredPos, byteCount: n) }
                filteredPos += n
                return n
            }
            if wrPos >= fileEnd { return 0 }
            // Drop filters that start inside data already written (malformed or chained).
            while let f = filters.first, f.start < wrPos { filters.removeFirst() }
            var limit = min(unpPos, fileEnd)
            if let f = filters.first {
                if f.start == wrPos {
                    if unpPos >= f.start + Int64(f.length) {
                        try runFilters()
                        continue
                    }
                    limit = wrPos
                } else {
                    limit = min(limit, f.start)
                }
            }
            if wrPos < limit {
                let idx = Int(wrPos & Int64(mask))
                let n = min(buffer.count, Int(limit - wrPos), windowSize - idx)
                buffer.baseAddress!.copyMemory(from: window + idx, byteCount: n)
                wrPos += Int64(n)
                return n
            }
            if fileDone {
                if fileEnd == .max && filters.isEmpty { fileEnd = wrPos; return 0 }
                throw ArchiveError(.truncated, "RAR data ends early")
            }
            var target = wrPos + Int64(max(buffer.count, 1 << 16))
            if let f = filters.first, f.start == wrPos { target = max(target, f.start + Int64(f.length)) }
            target = min(target, fileEnd)
            try decodeMore(until: target)
            if unpPos - wrPos > Int64(windowSize) { throw ArchiveError.corrupt("RAR filter larger than the window") }
        }
    }

    /// Applies the filter(s) starting at `wrPos` and queues their output.
    private func runFilters() throws {
        let f = filters.removeFirst()
        var data = [UInt8](repeating: 0, count: f.length)
        data.withUnsafeMutableBytes { d in
            var done = 0
            while done < f.length {
                let idx = Int((f.start + Int64(done)) & Int64(mask))
                let n = min(f.length - done, windowSize - idx)
                d.baseAddress!.advanced(by: done).copyMemory(from: window + idx, byteCount: n)
                done += n
            }
        }
        let fileOffset = f.start - fileStart
        data = RARUnpacker.apply(f.kind, data, fileOffset: fileOffset)
        // A following filter over the same block processes this one's output.
        while let g = filters.first, g.start == f.start, g.length == f.length {
            filters.removeFirst()
            data = RARUnpacker.apply(g.kind, data, fileOffset: fileOffset)
        }
        filtered = data
        filteredPos = 0
        wrPos = f.start + Int64(f.length)
    }

    static func apply(_ kind: FilterKind, _ input: [UInt8], fileOffset: Int64) -> [UInt8] {
        var data = input
        let n = data.count
        switch kind {
        case .delta(let channels):
            // Input holds the channels one after another, each as negated byte differences.
            var out = [UInt8](repeating: 0, count: n)
            var src = 0
            for ch in 0..<channels {
                var prev: UInt8 = 0
                var dst = ch
                while dst < n {
                    prev = prev &- data[src]
                    out[dst] = prev
                    src += 1
                    dst += channels
                }
            }
            return out
        case .e8(let e9, let wrap):
            guard n > 4 else { return data }
            let fileSize: Int64 = 0x100_0000
            var pos = 0
            while pos < n - 4 {
                let b = data[pos]
                pos += 1
                guard b == 0xE8 || (e9 && b == 0xE9) else { continue }
                var offset = Int64(pos) + fileOffset
                if wrap { offset %= fileSize } else { offset = Int64(Int32(truncatingIfNeeded: offset)) }
                let addr = Int64(Int32(bitPattern: le32(data, pos)))
                var newAddr: Int64?
                if addr < 0 {
                    if addr + offset >= 0 { newAddr = addr + fileSize }
                } else if addr < fileSize {
                    newAddr = addr - offset
                }
                if let v = newAddr {
                    let u = UInt32(truncatingIfNeeded: v)
                    data[pos] = UInt8(u & 0xFF); data[pos + 1] = UInt8((u >> 8) & 0xFF)
                    data[pos + 2] = UInt8((u >> 16) & 0xFF); data[pos + 3] = UInt8(u >> 24)
                }
                pos += 4
            }
            return data
        case .audio(let channels):
            return RARUnpacker.audioFilter(data, channels: channels)
        case .rgb(let width, let posR):
            return RARUnpacker.rgbFilter(data, width: width, posR: posR)
        case .arm:
            var pos = 0
            while pos + 3 < n {
                if data[pos + 3] == 0xEB {
                    var v = UInt32(data[pos]) | UInt32(data[pos + 1]) << 8 | UInt32(data[pos + 2]) << 16
                    v = v &- UInt32(truncatingIfNeeded: (fileOffset + Int64(pos)) / 4)
                    data[pos] = UInt8(v & 0xFF); data[pos + 1] = UInt8((v >> 8) & 0xFF); data[pos + 2] = UInt8((v >> 16) & 0xFF)
                }
                pos += 4
            }
            return data
        }
    }

    /// Audio: per channel, predicts each byte from the previous one and three past deltas with
    /// weights that are retuned every 32 samples towards the smallest accumulated error.
    static func audioFilter(_ src: [UInt8], channels: Int) -> [UInt8] {
        let n = src.count
        var out = [UInt8](repeating: 0, count: n)
        guard channels > 0 else { return src }
        var sp = 0
        for ch in 0..<channels {
            var prevByte = 0, prevDelta = 0
            var d1 = 0, d2 = 0, d3 = 0
            var k1 = 0, k2 = 0, k3 = 0
            var dif = [Int](repeating: 0, count: 7)
            var i = ch
            var byteCount = 0
            while i < n && sp < n {
                d3 = d2
                d2 = prevDelta - d1
                d1 = prevDelta
                var predicted = 8 * prevByte + k1 * d1 + k2 * d2 + k3 * d3
                predicted = (predicted >> 3) & 0xFF
                let cur = Int(src[sp])
                sp += 1
                predicted = (predicted - cur) & 0xFF
                out[i] = UInt8(predicted)
                prevDelta = Int(Int8(truncatingIfNeeded: predicted - prevByte))
                prevByte = predicted
                let d = Int(Int8(bitPattern: UInt8(cur))) << 3
                dif[0] += abs(d)
                dif[1] += abs(d - d1); dif[2] += abs(d + d1)
                dif[3] += abs(d - d2); dif[4] += abs(d + d2)
                dif[5] += abs(d - d3); dif[6] += abs(d + d3)
                if byteCount & 0x1F == 0 {
                    var minDif = dif[0], numMin = 0
                    dif[0] = 0
                    for j in 1..<7 {
                        if dif[j] < minDif { minDif = dif[j]; numMin = j }
                        dif[j] = 0
                    }
                    switch numMin {
                    case 1: if k1 >= -16 { k1 -= 1 }
                    case 2: if k1 < 16 { k1 += 1 }
                    case 3: if k2 >= -16 { k2 -= 1 }
                    case 4: if k2 < 16 { k2 += 1 }
                    case 5: if k3 >= -16 { k3 -= 1 }
                    case 6: if k3 < 16 { k3 += 1 }
                    default: break
                    }
                }
                i += channels
                byteCount += 1
            }
        }
        return out
    }

    /// True color: per channel of 3, a Paeth-style prediction from the left, upper and
    /// upper-left pixels (`width` bytes per row), then green is added back to red and blue.
    static func rgbFilter(_ src: [UInt8], width: Int, posR: Int) -> [UInt8] {
        let n = src.count
        guard width >= 3, posR >= 0, posR <= 2 else { return src }
        var out = [UInt8](repeating: 0, count: n)
        var sp = 0
        for ch in 0..<3 {
            var prev = 0
            var i = ch
            while i < n && sp < n {
                var predicted: Int
                if i >= width + 3 {
                    let upper = Int(out[i - width])
                    let upperLeft = Int(out[i - width - 3])
                    predicted = prev + upper - upperLeft
                    let pa = abs(predicted - prev), pb = abs(predicted - upper), pc = abs(predicted - upperLeft)
                    if pa <= pb && pa <= pc { predicted = prev } else if pb <= pc { predicted = upper } else { predicted = upperLeft }
                } else {
                    predicted = prev
                }
                prev = (predicted - Int(src[sp])) & 0xFF
                sp += 1
                out[i] = UInt8(prev)
                i += 3
            }
        }
        var i = posR
        while i + 2 < n {
            let g = out[i + 1]
            out[i] = out[i] &+ g
            out[i + 2] = out[i + 2] &+ g
            i += 3
        }
        return out
    }

    @inline(__always) final func putByte(_ b: UInt8) {
        window[Int(unpPos & Int64(mask))] = b
        unpPos += 1
    }

    @inline(__always) final func copyMatch(length: Int, distance: Int64) {
        var src = Int((unpPos - distance) & Int64(mask))
        var dst = Int(unpPos & Int64(mask))
        unpPos += Int64(length)
        if distance >= Int64(length) && src + length <= windowSize && dst + length <= windowSize {
            (window + dst).update(from: window + src, count: length)
            return
        }
        for _ in 0..<length {
            window[dst] = window[src]
            src = (src + 1) & mask
            dst = (dst + 1) & mask
        }
    }
}

// MARK: - RAR 5.0

final class RAR5Unpacker: RARUnpacker {
    private let distanceCodes: Int
    private var mainTable = RARHuffman()
    private var distTable = RARHuffman()
    private var lowTable = RARHuffman()
    private var repTable = RARHuffman()
    private var tablesRead = false
    private var oldDist: [Int64] = [0, 0, 0, 0]
    private var lastLength = 0
    private var inBlock = false
    private var lastBlock = false
    private var blockEnd: Int64 = 0      // bit position where the block's symbols end
    private var blockByteEnd: Int64 = 0  // bit position of the next block header

    /// `version` is the algorithm version from the file header (0 = RAR 5.0, 1 = RAR 7.0,
    /// which adds distance codes for windows above 4 GB).
    init(dictionarySize: Int64, totalHint: Int64, version: Int) {
        distanceCodes = version == 0 ? 64 : 80
        super.init(dictionarySize: dictionarySize, totalHint: totalHint)
    }

    override func resetState() {
        tablesRead = false
        oldDist = [0, 0, 0, 0]
        lastLength = 0
    }

    override func beginFile() throws {
        inBlock = false
        lastBlock = false
    }

    private func readBlockHeader() throws {
        try input.alignToByte()
        let flags = try input.read(8)
        let check = try input.read(8)
        let byteCount = Int((flags >> 3) & 3) + 1
        guard byteCount < 4 else { throw ArchiveError.corrupt("RAR5 block header") }
        var size: UInt32 = 0
        var sum: UInt32 = 0x5A ^ flags
        for i in 0..<byteCount {
            let b = try input.read(8)
            size |= b << UInt32(8 * i)
            sum ^= b
        }
        guard sum & 0xFF == check, !input.overrun else { throw ArchiveError.corrupt("RAR5 block header checksum") }
        let start = input.position
        blockByteEnd = start + Int64(size) * 8
        blockEnd = size == 0 ? start : start + Int64(size - 1) * 8 + Int64(flags & 7) + 1
        lastBlock = (flags & 0x40) != 0
        inBlock = true
        if (flags & 0x80) != 0 {
            try readTables()
        } else if !tablesRead {
            throw ArchiveError.corrupt("RAR5 block without Huffman tables")
        }
    }

    private func readTables() throws {
        var bitLengths = [UInt8](repeating: 0, count: 20)
        var i = 0
        while i < 20 {
            let l = UInt8(try input.read(4))
            if l == 15 {
                let zeros = Int(try input.read(4))
                if zeros == 0 {
                    bitLengths[i] = 15
                    i += 1
                } else {
                    for _ in 0..<(zeros + 2) where i < 20 { bitLengths[i] = 0; i += 1 }
                }
            } else {
                bitLengths[i] = l
                i += 1
            }
        }
        var bc = RARHuffman()
        try bc.build(bitLengths[...])
        let total = 306 + distanceCodes + 16 + 44
        var table = [UInt8](repeating: 0, count: total)
        i = 0
        while i < total {
            let n = try bc.decode(input)
            if n < 16 {
                table[i] = UInt8(n)
                i += 1
            } else if n < 18 {
                let count = n == 16 ? Int(try input.read(3)) + 3 : Int(try input.read(7)) + 11
                guard i > 0 else { throw ArchiveError.corrupt("RAR5 table repeat at start") }
                let prev = table[i - 1]
                for _ in 0..<count where i < total { table[i] = prev; i += 1 }
            } else {
                let count = n == 18 ? Int(try input.read(3)) + 3 : Int(try input.read(7)) + 11
                for _ in 0..<count where i < total { table[i] = 0; i += 1 }
            }
        }
        if input.overrun { throw ArchiveError(.truncated) }
        try mainTable.build(table[0..<306])
        try distTable.build(table[306..<(306 + distanceCodes)])
        try lowTable.build(table[(306 + distanceCodes)..<(322 + distanceCodes)])
        try repTable.build(table[(322 + distanceCodes)..<total])
        tablesRead = true
    }

    @inline(__always) private func slotToLength(_ slot: Int) throws -> Int {
        if slot < 8 { return slot + 2 }
        let bits = slot / 4 - 1
        return 2 + ((4 | (slot & 3)) << bits) + Int(try input.read(bits))
    }

    private func readFilterData() throws -> Int64 {
        let bytes = Int(try input.read(2)) + 1
        var v: Int64 = 0
        for i in 0..<bytes { v |= Int64(try input.read(8)) << Int64(8 * i) }
        return v
    }

    private func readFilter() throws {
        let blockStart = try readFilterData()
        let blockLength = try readFilterData()
        let type = try input.read(3)
        let kind: FilterKind
        switch type {
        case 0: kind = .delta(channels: Int(try input.read(5)) + 1)
        case 1: kind = .e8(e9: false, wrap: true)
        case 2: kind = .e8(e9: true, wrap: true)
        case 3: kind = .arm
        default: throw ArchiveError(.unsupportedMethod, "RAR5 filter type \(type)")
        }
        guard blockLength > 0 else { return }
        guard blockLength <= 0x40_0000 else { throw ArchiveError.corrupt("RAR5 filter block too large") }
        guard filters.count < 8192 else { throw ArchiveError.corrupt("too many RAR5 filters") }
        filters.append(Filter(start: unpPos + blockStart, length: Int(blockLength), kind: kind))
    }

    override func decodeMore(until target: Int64) throws {
        while unpPos < target {
            if !inBlock || input.position >= blockEnd {
                if inBlock && lastBlock { fileDone = true; return }
                if inBlock { try input.skip(toBit: blockByteEnd) }
                if input.exhausted { fileDone = true; return }
                try readBlockHeader()
                continue
            }
            if input.overrun { throw ArchiveError(.truncated) }
            let sym = try mainTable.decode(input)
            if sym < 256 {
                putByte(UInt8(sym))
            } else if sym >= 262 {
                var length = try slotToLength(sym - 262)
                let slot = try distTable.decode(input)
                var distance: Int64
                if slot < 4 {
                    distance = Int64(slot) + 1
                } else {
                    let bits = slot / 2 - 1
                    distance = 1 + (Int64(2 | (slot & 1)) << Int64(bits))
                    if bits >= 4 {
                        if bits > 4 { distance += Int64(try input.readWide(bits - 4)) << 4 }
                        distance += Int64(try lowTable.decode(input))
                    } else {
                        distance += Int64(try input.read(bits))
                    }
                }
                if distance > 0x100 {
                    length += 1
                    if distance > 0x2000 {
                        length += 1
                        if distance > 0x40000 { length += 1 }
                    }
                }
                oldDist[3] = oldDist[2]; oldDist[2] = oldDist[1]; oldDist[1] = oldDist[0]; oldDist[0] = distance
                lastLength = length
                try copy(length, distance)
            } else if sym == 256 {
                try readFilter()
            } else if sym == 257 {
                if lastLength != 0 { try copy(lastLength, oldDist[0]) }
            } else {
                let idx = sym - 258
                let distance = oldDist[idx]
                for k in stride(from: idx, to: 0, by: -1) { oldDist[k] = oldDist[k - 1] }
                oldDist[0] = distance
                let length = try slotToLength(try repTable.decode(input))
                lastLength = length
                try copy(length, distance)
            }
        }
    }

    @inline(__always) private func copy(_ length: Int, _ distance: Int64) throws {
        guard distance > 0, distance <= Int64(windowSize) else { throw ArchiveError.corrupt("RAR5 match distance") }
        copyMatch(length: length, distance: distance)
    }
}

// MARK: - RAR 2.9 / 3.x

final class RAR3Unpacker: RARUnpacker {
    private static let lengthBase: [Int] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224]
    private static let lengthBits: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5]
    private static let shortBase: [Int64] = [0, 4, 8, 16, 32, 64, 128, 192]
    private static let shortBits: [Int] = [2, 2, 3, 4, 5, 6, 6, 6]
    /// 60 distance slots: 4 without extra bits, two each for 1...15 extra bits, 14 with 16 and 12 with 18.
    private static let (distBase, distBits): ([Int64], [Int]) = {
        var bits: [Int] = [0, 0, 0, 0]
        for b in 1...15 { bits += [b, b] }
        bits += [Int](repeating: 16, count: 14) + [Int](repeating: 18, count: 12)
        var base: [Int64] = []
        var d: Int64 = 0
        for b in bits { base.append(d); d += 1 << Int64(b) }
        return (base, bits)
    }()

    private static let tableSize = 299 + 60 + 17 + 28

    private var mainTable = RARHuffman()
    private var distTable = RARHuffman()
    private var lowTable = RARHuffman()
    private var repTable = RARHuffman()
    private var oldTable = [UInt8](repeating: 0, count: RAR3Unpacker.tableSize)
    private var tablesRead = false
    private var oldDist: [Int64] = [0, 0, 0, 0]
    private var lastLength = 0
    private var prevLowDist = 0
    private var lowDistRepeat = 0
    // RarVM filter bookkeeping
    private var filterKinds: [FilterKind] = []
    private var filterLengths: [Int] = []
    private var lastFilter = 0
    // PPMd blocks
    private var ppmBlock = false
    private var ppmModel: PPMd7Model?
    private var ppmCoder: PPMdRarRangeDecoder?
    private var escChar: UInt8 = 2

    override func resetState() {
        ppmBlock = false
        ppmModel = nil
        ppmCoder = nil
        escChar = 2
        tablesRead = false
        oldTable = [UInt8](repeating: 0, count: RAR3Unpacker.tableSize)
        oldDist = [0, 0, 0, 0]
        lastLength = 0
        prevLowDist = 0
        lowDistRepeat = 0
        filterKinds = []
        filterLengths = []
        lastFilter = 0
    }

    override func beginFile() throws {
        if !tablesRead { try readTables() }
    }

    /// Consumes the end-of-file marker that follows the last byte of a solid member, which
    /// tells whether the next member starts with new tables.
    override func finishPreviousFile() throws {
        guard !fileDone, unpPos == fileEnd, !input.exhausted else { return }
        let end = fileEnd
        try decodeMore(until: end + 1)
        if unpPos != end { throw ArchiveError.corrupt("RAR solid member is longer than recorded") }
    }

    private func readTables() throws {
        try input.alignToByte()
        let head = try input.peek(16)
        if (head & 0x8000) != 0 {
            // A PPMd block starts with a flags byte; a fresh model (the only way to start one
            // here) needs the reset flag and an order above 1. Anything else is garbage, for
            // example data decrypted with a wrong password.
            let flags = head >> 8
            if ppmModel == nil && ((flags & 0x20) == 0 || (flags & 0x1F) == 0) { throw ArchiveError.corrupt("RAR PPMd block header") }
            try startPPM()
            return
        }
        ppmBlock = false
        if (head & 0x4000) == 0 { oldTable = [UInt8](repeating: 0, count: RAR3Unpacker.tableSize) }
        try input.skip(2)
        prevLowDist = 0
        lowDistRepeat = 0

        var bitLengths = [UInt8](repeating: 0, count: 20)
        var i = 0
        while i < 20 {
            let l = UInt8(try input.read(4))
            if l == 15 {
                let zeros = Int(try input.read(4))
                if zeros == 0 {
                    bitLengths[i] = 15
                    i += 1
                } else {
                    for _ in 0..<(zeros + 2) where i < 20 { bitLengths[i] = 0; i += 1 }
                }
            } else {
                bitLengths[i] = l
                i += 1
            }
        }
        var bc = RARHuffman()
        try bc.build(bitLengths[...])
        let total = RAR3Unpacker.tableSize
        var table = [UInt8](repeating: 0, count: total)
        i = 0
        while i < total {
            let n = try bc.decode(input)
            if n < 16 {
                table[i] = UInt8((n + Int(oldTable[i])) & 0xF)
                i += 1
            } else if n < 18 {
                let count = n == 16 ? Int(try input.read(3)) + 3 : Int(try input.read(7)) + 11
                guard i > 0 else { throw ArchiveError.corrupt("RAR table repeat at start") }
                for _ in 0..<count where i < total { table[i] = table[i - 1]; i += 1 }
            } else {
                let count = n == 18 ? Int(try input.read(3)) + 3 : Int(try input.read(7)) + 11
                for _ in 0..<count where i < total { table[i] = 0; i += 1 }
            }
        }
        if input.overrun { throw ArchiveError(.truncated) }
        try mainTable.build(table[0..<299])
        try distTable.build(table[299..<359])
        try lowTable.build(table[359..<376])
        try repTable.build(table[376..<404])
        oldTable = table
        tablesRead = true
    }

    /// PPMd block header: flags (0x40 new escape byte, 0x20 reset with memory size, low 5 bits
    /// order - 1), then the range coder's first bytes.
    private func startPPM() throws {
        let flags = Int(try input.read(8))
        let reset = (flags & 0x20) != 0
        var maxMB = 0
        if reset {
            maxMB = Int(try input.read(8))
        } else if ppmModel == nil {
            throw ArchiveError.corrupt("RAR PPMd block without a model")
        }
        if (flags & 0x40) != 0 { escChar = UInt8(try input.read(8)) }
        let inp: RARBitInput = input
        ppmCoder = PPMdRarRangeDecoder { UInt8(truncatingIfNeeded: (try? inp.read(8)) ?? 0) }
        if reset {
            var order = (flags & 0x1F) + 1
            if order > 16 { order = 16 + (order - 16) * 3 }
            if order == 1 { throw ArchiveError.corrupt("RAR PPMd order") }
            let model = PPMd7Model(memorySize: (maxMB + 1) << 20)
            model.initialize(maxOrder: order)
            ppmModel = model
        }
        if input.overrun { throw ArchiveError(.truncated) }
        ppmBlock = true
        tablesRead = true
    }

    @inline(__always) private func ppmChar() throws -> Int {
        guard let model = ppmModel else { throw ArchiveError.corrupt("RAR PPMd state") }
        let c = model.decodeSymbol(&ppmCoder!)
        if c < 0 || input.overrun { throw ArchiveError.corrupt("RAR PPMd data") }
        return c
    }

    /// One PPMd step: a literal, or an escape sequence (new tables, end of file, filter, match).
    private func decodePPMStep() throws {
        let ch = try ppmChar()
        if ch != Int(escChar) {
            putByte(UInt8(ch))
            return
        }
        let next = try ppmChar()
        switch next {
        case 0:
            try readTables()
        case 2:
            fileDone = true
        case 3:
            let first = try ppmChar()
            var length = (first & 7) + 1
            if length == 7 {
                length = try ppmChar() + 7
            } else if length == 8 {
                length = try ppmChar() << 8
                length += try ppmChar()
            }
            var code = [UInt8](repeating: 0, count: length)
            for i in 0..<length { code[i] = UInt8(try ppmChar()) }
            try parseFilter(first, code)
        case 4:
            var distance: Int64 = 0
            for _ in 0..<3 { distance = (distance << 8) + Int64(try ppmChar()) }
            let length = try ppmChar()
            try copy(length + 32, distance + 2)
        case 5:
            let length = try ppmChar()
            try copy(length + 4, 1)
        default:
            putByte(UInt8(ch))
        }
    }

    /// Symbol 256: end of a block. Returns after reading new tables, or marks the file done.
    private func readEndOfBlock() throws {
        let bits = try input.peek(16)
        var newFile = false
        let newTable: Bool
        if (bits & 0x8000) != 0 {
            newTable = true
            try input.skip(1)
        } else {
            newFile = true
            newTable = (bits & 0x4000) != 0
            try input.skip(2)
        }
        tablesRead = !newTable
        if newFile {
            fileDone = true
        } else if newTable {
            try readTables()
        }
    }

    override func decodeMore(until target: Int64) throws {
        while unpPos < target && !fileDone {
            if input.overrun { throw ArchiveError(.truncated) }
            if ppmBlock {
                try decodePPMStep()
                continue
            }
            let sym = try mainTable.decode(input)
            if sym < 256 {
                putByte(UInt8(sym))
            } else if sym >= 271 {
                let ls = sym - 271
                var length = RAR3Unpacker.lengthBase[ls] + 3 + Int(try input.read(RAR3Unpacker.lengthBits[ls]))
                let ds = try distTable.decode(input)
                var distance = RAR3Unpacker.distBase[ds] + 1
                let bits = RAR3Unpacker.distBits[ds]
                if ds > 9 {
                    if bits > 4 { distance += Int64(try input.read(bits - 4)) << 4 }
                    if lowDistRepeat > 0 {
                        lowDistRepeat -= 1
                        distance += Int64(prevLowDist)
                    } else {
                        let low = try lowTable.decode(input)
                        if low == 16 {
                            lowDistRepeat = 15
                            distance += Int64(prevLowDist)
                        } else {
                            distance += Int64(low)
                            prevLowDist = low
                        }
                    }
                } else {
                    distance += Int64(try input.read(bits))
                }
                if distance >= 0x2000 {
                    length += 1
                    if distance >= 0x40000 { length += 1 }
                }
                insertOld(distance)
                lastLength = length
                try copy(length, distance)
            } else if sym == 256 {
                try readEndOfBlock()
            } else if sym == 257 {
                try readFilter()
            } else if sym == 258 {
                if lastLength != 0 { try copy(lastLength, oldDist[0]) }
            } else if sym < 263 {
                let idx = sym - 259
                let distance = oldDist[idx]
                for k in stride(from: idx, to: 0, by: -1) { oldDist[k] = oldDist[k - 1] }
                oldDist[0] = distance
                let ls = try repTable.decode(input)
                let length = RAR3Unpacker.lengthBase[ls] + 2 + Int(try input.read(RAR3Unpacker.lengthBits[ls]))
                lastLength = length
                try copy(length, distance)
            } else {
                let k = sym - 263
                let distance = RAR3Unpacker.shortBase[k] + 1 + Int64(try input.read(RAR3Unpacker.shortBits[k]))
                insertOld(distance)
                lastLength = 2
                try copy(2, distance)
            }
        }
    }

    @inline(__always) private func insertOld(_ d: Int64) {
        oldDist[3] = oldDist[2]; oldDist[2] = oldDist[1]; oldDist[1] = oldDist[0]; oldDist[0] = d
    }

    @inline(__always) private func copy(_ length: Int, _ distance: Int64) throws {
        guard distance > 0, distance <= Int64(windowSize) else { throw ArchiveError.corrupt("RAR match distance") }
        copyMatch(length: length, distance: distance)
    }

    // MARK: RarVM filters

    /// Variable length number used inside filter records.
    private static func vmNumber(_ inp: RARBitInput) throws -> Int64 {
        let v = try inp.peek(16)
        switch v & 0xC000 {
        case 0:
            try inp.skip(6)
            return Int64((v >> 10) & 0xF)
        case 0x4000:
            if (v & 0x3C00) == 0 {
                try inp.skip(14)
                return Int64(Int32(bitPattern: 0xFFFF_FF00 | ((v >> 2) & 0xFF)))
            }
            try inp.skip(10)
            return Int64((v >> 6) & 0xFF)
        case 0x8000:
            try inp.skip(2)
            return Int64(try inp.read(16))
        default:
            try inp.skip(2)
            return Int64(try inp.read(32))
        }
    }

    private func readFilter() throws {
        let firstByte = Int(try input.read(8))
        var length = (firstByte & 7) + 1
        if length == 7 {
            length = Int(try input.read(8)) + 7
        } else if length == 8 {
            length = Int(try input.read(16))
        }
        var code = [UInt8](repeating: 0, count: length)
        for i in 0..<length { code[i] = UInt8(try input.read(8)) }
        if input.overrun { throw ArchiveError(.truncated) }
        try parseFilter(firstByte, code)
    }

    private func parseFilter(_ firstByte: Int, _ record: [UInt8]) throws {
        let inp = RARBitInput(MemoryReadStream(record))
        var pos: Int
        if (firstByte & 0x80) != 0 {
            pos = Int(try RAR3Unpacker.vmNumber(inp))
            if pos == 0 {
                filterKinds = []
                filterLengths = []
            } else {
                pos -= 1
            }
        } else {
            pos = lastFilter
        }
        guard pos >= 0, pos <= filterKinds.count, filterKinds.count < 1024 else { throw ArchiveError.corrupt("RAR filter index") }
        lastFilter = pos
        let isNew = pos == filterKinds.count
        var blockStart = try RAR3Unpacker.vmNumber(inp)
        if (firstByte & 0x40) != 0 { blockStart += 258 }
        var blockLength: Int
        if (firstByte & 0x20) != 0 {
            blockLength = Int(truncatingIfNeeded: try RAR3Unpacker.vmNumber(inp))
        } else {
            blockLength = pos < filterLengths.count ? filterLengths[pos] : 0
        }
        var registers = [Int64](repeating: 0, count: 7)
        if (firstByte & 0x10) != 0 {
            let initMask = try inp.read(7)
            for i in 0..<7 where (initMask & (1 << UInt32(i))) != 0 {
                registers[i] = try RAR3Unpacker.vmNumber(inp)
            }
        }
        if isNew {
            let codeSize = Int(try RAR3Unpacker.vmNumber(inp))
            guard codeSize > 0, codeSize < 0x10000 else { throw ArchiveError.corrupt("RAR filter code size") }
            var bytecode = [UInt8](repeating: 0, count: codeSize)
            for i in 0..<codeSize { bytecode[i] = UInt8(try inp.read(8)) }
            filterKinds.append(try RAR3Unpacker.identify(bytecode))
            filterLengths.append(blockLength)
        } else if (firstByte & 0x20) != 0 {
            filterLengths[pos] = blockLength
        }
        // Global data (0x08) is only used by custom programs; standard filters ignore it.
        var kind = filterKinds[pos]
        if case .delta = kind { kind = .delta(channels: Int(registers[0])) }
        if case .audio = kind {
            kind = .audio(channels: Int(registers[0]))
            if case .audio(let ch) = kind, ch <= 0 || ch > 32 { throw ArchiveError.corrupt("RAR audio filter channels") }
        }
        if case .rgb = kind {
            kind = .rgb(width: Int(registers[0]) - 3, posR: Int(registers[1]))
            if case .rgb(let w, let p) = kind, w < 3 || w > 0x8000 || p < 0 || p > 2 { throw ArchiveError.corrupt("RAR RGB filter parameters") }
        }
        if case .delta(let ch) = kind, ch <= 0 || ch > 32 { throw ArchiveError.corrupt("RAR delta filter channels") }
        guard blockLength > 0, blockLength <= 0x40_0000, blockStart >= 0 else { return }
        guard filters.count < 8192 else { throw ArchiveError.corrupt("too many RAR filters") }
        filters.append(Filter(start: unpPos + blockStart, length: blockLength, kind: kind))
    }

    /// RAR 3.x stores filters as RarVM bytecode. RAR itself only emits a few standard programs,
    /// recognised here by length and CRC-32 of the bytecode. The signatures were measured on
    /// archives made by RAR 6.24 (`-ma4` with `-mce+`, automatic x86 detection and `-mcd+`) and
    /// each mapping was confirmed by the CRC of the extracted data. The audio (216 bytes,
    /// BC85E701), true color (149 bytes, 1C2C5DC8) and Itanium programs, and custom programs,
    /// would need their own transforms or a RarVM interpreter and are reported as unsupported.
    static func identify(_ bytecode: [UInt8]) throws -> FilterKind {
        let crc = CRC32.checksum(bytecode)
        switch (bytecode.count, crc) {
        case (53, 0xAD57_6887): return .e8(e9: false, wrap: false)
        case (57, 0x3CD7_E57E): return .e8(e9: true, wrap: false)
        case (29, 0x0E06_077D): return .delta(channels: 0)
        case (216, 0xBC85_E701): return .audio(channels: 0)
        case (149, 0x1C2C_5DC8): return .rgb(width: 0, posR: 0)
        default:
            throw ArchiveError(.unsupportedMethod, String(format: "RAR 3.x VM filter (%d bytes, CRC %08X)", bytecode.count, crc))
        }
    }
}
