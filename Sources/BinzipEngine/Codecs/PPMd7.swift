// SPDX-License-Identifier: MIT
// BinzipEngine - PPMd variant H model and decoder (Dmitry Shkarin's public-domain algorithm), as
// used by 7z (method 03 04 01) and RAR 3.x text blocks. The model lives in one arena of
// 12-byte units, exactly like the reference design, because the encoder and decoder must make
// identical allocation-driven decisions (model restarts when memory runs out).

import Foundation

/// Range decoder interface shared by the 7z and RAR flavours.
protocol PPMdRangeDecoder {
    mutating func threshold(_ total: UInt32) -> UInt32
    mutating func decode(_ start: UInt32, _ size: UInt32)
    mutating func decodeBit(_ size0: UInt32, _ total: UInt32) -> UInt32
}

/// 7z flavour.
struct PPMd7zRangeDecoder: PPMdRangeDecoder {
    var range: UInt32 = 0xFFFF_FFFF
    var code: UInt32 = 0
    let input: () -> UInt8

    init(input: @escaping () -> UInt8) throws {
        self.input = input
        if input() != 0 { throw ArchiveError.corrupt("PPMd range coder init") }
        for _ in 0..<4 { code = (code << 8) | UInt32(input()) }
        if code == 0xFFFF_FFFF { throw ArchiveError.corrupt("PPMd range coder init") }
    }

    @inline(__always) private mutating func normalize() {
        if range < 1 << 24 {
            code = (code << 8) | UInt32(input())
            range <<= 8
            if range < 1 << 24 {
                code = (code << 8) | UInt32(input())
                range <<= 8
            }
        }
    }

    mutating func threshold(_ total: UInt32) -> UInt32 {
        range /= total
        return code / range
    }

    mutating func decode(_ start: UInt32, _ size: UInt32) {
        code &-= start &* range
        range &*= size
        normalize()
    }

    mutating func decodeBit(_ size0: UInt32, _ total: UInt32) -> UInt32 {
        let bound = (range / total) &* size0
        let bit: UInt32
        if code < bound {
            range = bound
            bit = 0
        } else {
            code &-= bound
            range &-= bound
            bit = 1
        }
        normalize()
        return bit
    }
}

/// RAR 3.x flavour (carry-less range coder with low/code/range).
struct PPMdRarRangeDecoder: PPMdRangeDecoder {
    var range: UInt32 = 0xFFFF_FFFF
    var code: UInt32 = 0
    var low: UInt32 = 0
    let input: () -> UInt8

    init(input: @escaping () -> UInt8) {
        self.input = input
        for _ in 0..<4 { code = (code << 8) | UInt32(input()) }
    }

    @inline(__always) private mutating func normalize() {
        while true {
            if (low ^ (low &+ range)) >= 1 << 24 {
                if range >= 1 << 15 { break }
                range = (0 &- low) & ((1 << 15) - 1)
            }
            code = (code << 8) | UInt32(input())
            range <<= 8
            low <<= 8
        }
    }

    mutating func threshold(_ total: UInt32) -> UInt32 {
        range /= total
        return (code &- low) / range
    }

    mutating func decode(_ start: UInt32, _ size: UInt32) {
        low &+= start &* range
        range &*= size
        normalize()
    }

    mutating func decodeBit(_ size0: UInt32, _ total: UInt32) -> UInt32 {
        // RAR scales the range first and keeps the rounding loss (unlike the 7z coder).
        range /= total
        let bound = range &* size0
        let bit: UInt32
        if code &- low < bound {
            range = bound
            bit = 0
        } else {
            low &+= bound
            range &*= total - size0
            bit = 1
        }
        normalize()
        return bit
    }
}

final class PPMd7Model {
    // constants
    private static let maxO = 64
    private static let unitSize = 12
    private static let intBits: UInt32 = 7
    private static let periodBits: UInt32 = 7
    private static let binScale: UInt32 = 1 << (intBits + periodBits)
    private static let maxFreq: UInt32 = 124
    private static let numIndexes = 4 + 4 + 4 + 26
    private static let initBinEsc: [UInt32] = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051]
    private static let expEscape: [UInt8] = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2]

    // tables
    private var indx2Units = [UInt8](repeating: 0, count: numIndexes)
    private var units2Indx = [UInt8](repeating: 0, count: 128)
    private var ns2Indx = [UInt8](repeating: 0, count: 256)
    private var ns2BSIndx = [UInt8](repeating: 0, count: 256)
    private var hb2Flag = [UInt8](repeating: 0, count: 256)

    // SEE contexts: 25 x 16 plus a dummy (index 400)
    private var seeSumm = [UInt16](repeating: 0, count: 25 * 16 + 1)
    private var seeShift = [UInt8](repeating: 0, count: 25 * 16 + 1)
    private var seeCount = [UInt8](repeating: 0, count: 25 * 16 + 1)
    private static let dummySee = 25 * 16
    private var binSumm = [UInt16](repeating: 0, count: 128 * 64)

    // arena (offsets are "refs"; 0 means null)
    private let base: UnsafeMutableRawPointer
    private let size: Int
    private let alignOffset: Int
    private var freeList = [UInt32](repeating: 0, count: numIndexes)
    private var loUnit = 0, hiUnit = 0, text = 0, unitsStart = 0
    private var glueCount: UInt32 = 0

    // state
    private var minContext = 0, maxContext = 0, foundState = 0
    private var orderFall = 0, initEsc: UInt32 = 0, prevSuccess = 0, maxOrder = 0, hiBitsFlag = 0
    private var runLength: Int32 = 0, initRL: Int32 = 0

    init(memorySize: Int) {
        size = memorySize
        alignOffset = 4 - (memorySize & 3)
        let total = alignOffset + memorySize + PPMd7Model.unitSize * 2
        base = .allocate(byteCount: total, alignment: 16)
        base.initializeMemory(as: UInt8.self, repeating: 0, count: total)

        var k = 0
        for i in 0..<PPMd7Model.numIndexes {
            var step = i >= 12 ? 4 : (i >> 2) + 1
            repeat { units2Indx[k] = UInt8(i); k += 1; step -= 1 } while step > 0
            indx2Units[i] = UInt8(k)
        }
        ns2BSIndx[0] = 0 << 1
        ns2BSIndx[1] = 1 << 1
        for i in 2..<11 { ns2BSIndx[i] = 2 << 1 }
        for i in 11..<256 { ns2BSIndx[i] = 3 << 1 }
        for i in 0..<3 { ns2Indx[i] = UInt8(i) }
        var m = 3, kk = 1
        for i in 3..<256 {
            ns2Indx[i] = UInt8(m)
            kk -= 1
            if kk == 0 { m += 1; kk = m - 2 }
        }
        for i in 0x40..<0x100 { hb2Flag[i] = 8 }
    }

    deinit { base.deallocate() }

    // MARK: raw memory access

    @inline(__always) private func u8(_ o: Int) -> UInt8 { base.load(fromByteOffset: o, as: UInt8.self) }
    @inline(__always) private func setU8(_ o: Int, _ v: UInt8) { base.storeBytes(of: v, toByteOffset: o, as: UInt8.self) }
    @inline(__always) private func u16(_ o: Int) -> UInt16 { base.loadUnaligned(fromByteOffset: o, as: UInt16.self) }
    @inline(__always) private func setU16(_ o: Int, _ v: UInt16) { base.storeBytes(of: v, toByteOffset: o, as: UInt16.self) }
    @inline(__always) private func u32(_ o: Int) -> UInt32 { base.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
    @inline(__always) private func setU32(_ o: Int, _ v: UInt32) { base.storeBytes(of: v, toByteOffset: o, as: UInt32.self) }

    // context: NumStats(2) SummFreq(2) Stats(4) Suffix(4); OneState overlays SummFreq+Stats
    @inline(__always) private func numStats(_ c: Int) -> Int { Int(u16(c)) }
    @inline(__always) private func setNumStats(_ c: Int, _ v: Int) { setU16(c, UInt16(v)) }
    @inline(__always) private func summFreq(_ c: Int) -> UInt32 { UInt32(u16(c + 2)) }
    @inline(__always) private func setSummFreq(_ c: Int, _ v: UInt32) { setU16(c + 2, UInt16(truncatingIfNeeded: v)) }
    @inline(__always) private func stats(_ c: Int) -> Int { Int(u32(c + 4)) }
    @inline(__always) private func setStats(_ c: Int, _ v: Int) { setU32(c + 4, UInt32(v)) }
    @inline(__always) private func suffix(_ c: Int) -> Int { Int(u32(c + 8)) }
    @inline(__always) private func setSuffix(_ c: Int, _ v: Int) { setU32(c + 8, UInt32(v)) }
    @inline(__always) private func oneState(_ c: Int) -> Int { c + 2 }

    // state: Symbol(1) Freq(1) SuccessorLow(2) SuccessorHigh(2)
    @inline(__always) private func sym(_ s: Int) -> UInt8 { u8(s) }
    @inline(__always) private func freq(_ s: Int) -> UInt32 { UInt32(u8(s + 1)) }
    @inline(__always) private func setFreq(_ s: Int, _ v: UInt32) { setU8(s + 1, UInt8(truncatingIfNeeded: v)) }
    @inline(__always) private func successor(_ s: Int) -> Int { Int(UInt32(u16(s + 2)) | UInt32(u16(s + 4)) << 16) }
    @inline(__always) private func setSuccessor(_ s: Int, _ v: Int) {
        setU16(s + 2, UInt16(truncatingIfNeeded: v))
        setU16(s + 4, UInt16(truncatingIfNeeded: v >> 16))
    }

    private struct StateValue { var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) }
    @inline(__always) private func readState(_ s: Int) -> StateValue {
        StateValue(bytes: (u8(s), u8(s + 1), u8(s + 2), u8(s + 3), u8(s + 4), u8(s + 5)))
    }
    @inline(__always) private func writeState(_ s: Int, _ v: StateValue) {
        setU8(s, v.bytes.0); setU8(s + 1, v.bytes.1); setU8(s + 2, v.bytes.2)
        setU8(s + 3, v.bytes.3); setU8(s + 4, v.bytes.4); setU8(s + 5, v.bytes.5)
    }
    @inline(__always) private func copyState(_ dst: Int, _ src: Int) { (base + dst).copyMemory(from: base + src, byteCount: 6) }
    @inline(__always) private func swapStates(_ a: Int, _ b: Int) {
        let t = readState(a)
        copyState(a, b)
        writeState(b, t)
    }

    // MARK: allocator

    @inline(__always) private func i2u(_ i: Int) -> Int { Int(indx2Units[i]) }
    @inline(__always) private func u2i(_ nu: Int) -> Int { Int(units2Indx[nu - 1]) }
    @inline(__always) private func u2b(_ nu: Int) -> Int { nu * PPMd7Model.unitSize }

    private func insertNode(_ node: Int, _ indx: Int) {
        setU32(node, freeList[indx])
        freeList[indx] = UInt32(node)
    }

    private func removeNode(_ indx: Int) -> Int {
        let node = Int(freeList[indx])
        freeList[indx] = u32(node)
        return node
    }

    private func splitBlock(_ ptr: Int, _ oldIndx: Int, _ newIndx: Int) {
        let nu = i2u(oldIndx) - i2u(newIndx)
        let p = ptr + u2b(i2u(newIndx))
        var i = u2i(nu)
        if i2u(i) != nu {
            i -= 1
            let k = i2u(i)
            insertNode(p + u2b(k), nu - k - 1)
        }
        insertNode(p, i)
    }

    // node: Stamp(2) NU(2) Next(4) Prev(4)
    private func glueFreeBlocks() {
        let head = alignOffset + size
        var n = head
        glueCount = 255

        for i in 0..<PPMd7Model.numIndexes {
            let nu = UInt16(i2u(i))
            var next = Int(freeList[i])
            freeList[i] = 0
            while next != 0 {
                let node = next
                setU32(node + 4, UInt32(n))   // node.Next = n
                setU32(n + 8, UInt32(next))   // NODE(n).Prev = next
                n = next
                next = Int(u32(node))
                setU16(node, 0)               // Stamp
                setU16(node + 2, nu)          // NU
            }
        }
        setU16(head, 1)
        setU32(head + 4, UInt32(n))
        setU32(n + 8, UInt32(head))
        if loUnit != hiUnit { setU16(loUnit, 1) }

        // glue adjacent free blocks
        while n != head {
            let node = n
            var nu = UInt32(u16(node + 2))
            while true {
                let node2 = node + Int(nu) * PPMd7Model.unitSize
                nu += UInt32(u16(node2 + 2))
                if u16(node2) != 0 || nu >= 0x10000 { break }
                let prev2 = Int(u32(node2 + 8)), next2 = Int(u32(node2 + 4))
                setU32(prev2 + 4, UInt32(next2))
                setU32(next2 + 8, UInt32(prev2))
                setU16(node + 2, UInt16(nu))
            }
            n = Int(u32(node + 4))
        }

        // refill the free lists
        n = Int(u32(head + 4))
        while n != head {
            var node = n
            let next = Int(u32(node + 4))
            var nu = Int(u16(node + 2))
            while nu > 128 {
                insertNode(node, PPMd7Model.numIndexes - 1)
                nu -= 128
                node += 128 * PPMd7Model.unitSize
            }
            var i = u2i(nu)
            if i2u(i) != nu {
                i -= 1
                let k = i2u(i)
                insertNode(node + k * PPMd7Model.unitSize, nu - k - 1)
            }
            insertNode(node, i)
            n = next
        }
    }

    private func allocUnitsRare(_ indx: Int) -> Int {
        if glueCount == 0 {
            glueFreeBlocks()
            if freeList[indx] != 0 { return removeNode(indx) }
        }
        var i = indx
        repeat {
            i += 1
            if i == PPMd7Model.numIndexes {
                let numBytes = u2b(i2u(indx))
                glueCount -= 1
                if unitsStart - text > numBytes {
                    unitsStart -= numBytes
                    return unitsStart
                }
                return 0
            }
        } while freeList[i] == 0
        let r = removeNode(i)
        splitBlock(r, i, indx)
        return r
    }

    private func allocUnits(_ indx: Int) -> Int {
        if freeList[indx] != 0 { return removeNode(indx) }
        let numBytes = u2b(i2u(indx))
        if numBytes <= hiUnit - loUnit {
            let r = loUnit
            loUnit += numBytes
            return r
        }
        return allocUnitsRare(indx)
    }

    private func shrinkUnits(_ oldPtr: Int, _ oldNU: Int, _ newNU: Int) -> Int {
        let i0 = u2i(oldNU), i1 = u2i(newNU)
        if i0 == i1 { return oldPtr }
        if freeList[i1] != 0 {
            let ptr = removeNode(i1)
            (base + ptr).copyMemory(from: base + oldPtr, byteCount: u2b(newNU))
            insertNode(oldPtr, i0)
            return ptr
        }
        splitBlock(oldPtr, i0, i1)
        return oldPtr
    }

    // MARK: model

    func initialize(maxOrder: Int) {
        self.maxOrder = maxOrder
        restartModel()
        seeShift[PPMd7Model.dummySee] = UInt8(PPMd7Model.periodBits)
        seeSumm[PPMd7Model.dummySee] = 0
        seeCount[PPMd7Model.dummySee] = 64
    }

    private func restartModel() {
        for i in 0..<freeList.count { freeList[i] = 0 }
        text = alignOffset
        hiUnit = text + size
        loUnit = hiUnit - size / 8 / PPMd7Model.unitSize * 7 * PPMd7Model.unitSize
        unitsStart = loUnit
        glueCount = 0

        orderFall = maxOrder
        initRL = -Int32(maxOrder < 12 ? maxOrder : 12) - 1
        runLength = initRL
        prevSuccess = 0

        hiUnit -= PPMd7Model.unitSize
        minContext = hiUnit
        maxContext = hiUnit
        setSuffix(minContext, 0)
        setNumStats(minContext, 256)
        setSummFreq(minContext, 256 + 1)
        foundState = loUnit
        setStats(minContext, loUnit)
        for i in 0..<256 {
            let s = loUnit + i * 6
            setU8(s, UInt8(i))
            setU8(s + 1, 1)
            setSuccessor(s, 0)
        }
        loUnit += u2b(256 / 2)

        for i in 0..<128 {
            for k in 0..<8 {
                let val = UInt16(PPMd7Model.binScale - PPMd7Model.initBinEsc[k] / UInt32(i + 2))
                var m = 0
                while m < 64 {
                    binSumm[i * 64 + k + m] = val
                    m += 8
                }
            }
        }
        for i in 0..<25 {
            for k in 0..<16 {
                let idx = i * 16 + k
                seeShift[idx] = UInt8(PPMd7Model.periodBits - 4)
                seeSumm[idx] = UInt16((5 * i + 10) << Int(seeShift[idx]))
                seeCount[idx] = 4
            }
        }
    }

    private func createSuccessors(skip: Bool) -> Int {
        var c = minContext
        let upBranch = successor(foundState)
        var ps: [Int] = []
        ps.reserveCapacity(PPMd7Model.maxO)
        if !skip { ps.append(foundState) }
        let fsSymbol = sym(foundState)

        while suffix(c) != 0 {
            c = suffix(c)
            var s: Int
            if numStats(c) != 1 {
                s = stats(c)
                while sym(s) != fsSymbol { s += 6 }
            } else {
                s = oneState(c)
            }
            let succ = successor(s)
            if succ != upBranch {
                c = succ
                if ps.isEmpty { return c }
                break
            }
            ps.append(s)
        }

        let upSymbol = u8(upBranch)
        let upSuccessor = upBranch + 1
        var upFreq: UInt32
        if numStats(c) == 1 {
            upFreq = freq(oneState(c))
        } else {
            var s = stats(c)
            while sym(s) != upSymbol { s += 6 }
            let cf = freq(s) - 1
            let s0 = summFreq(c) - UInt32(numStats(c)) - cf
            upFreq = 1 + ((2 * cf <= s0) ? (5 * cf > s0 ? 1 : 0) : ((2 * cf + 3 * s0 - 1) / (2 * s0)))
        }

        repeat {
            let c1: Int
            if hiUnit != loUnit {
                hiUnit -= PPMd7Model.unitSize
                c1 = hiUnit
            } else if freeList[0] != 0 {
                c1 = removeNode(0)
            } else {
                c1 = allocUnitsRare(0)
                if c1 == 0 { return 0 }
            }
            setNumStats(c1, 1)
            let os = oneState(c1)
            setU8(os, upSymbol)
            setU8(os + 1, UInt8(truncatingIfNeeded: upFreq))
            setSuccessor(os, upSuccessor)
            setSuffix(c1, c)
            setSuccessor(ps.removeLast(), c1)
            c = c1
        } while !ps.isEmpty
        return c
    }

    private func updateModel() {
        var fSuccessor = successor(foundState)
        let fsSymbol = sym(foundState)
        let fsFreq = freq(foundState)

        if fsFreq < PPMd7Model.maxFreq / 4 && suffix(minContext) != 0 {
            let c = suffix(minContext)
            if numStats(c) == 1 {
                let s = oneState(c)
                if freq(s) < 32 { setFreq(s, freq(s) + 1) }
            } else {
                var s = stats(c)
                if sym(s) != fsSymbol {
                    repeat { s += 6 } while sym(s) != fsSymbol
                    if freq(s) >= freq(s - 6) {
                        swapStates(s, s - 6)
                        s -= 6
                    }
                }
                if freq(s) < PPMd7Model.maxFreq - 9 {
                    setFreq(s, freq(s) + 2)
                    setSummFreq(c, summFreq(c) + 2)
                }
            }
        }

        if orderFall == 0 {
            minContext = createSuccessors(skip: true)
            maxContext = minContext
            if minContext == 0 {
                restartModel()
                return
            }
            setSuccessor(foundState, minContext)
            return
        }

        setU8(text, fsSymbol)
        text += 1
        var succ = text
        if text >= unitsStart {
            restartModel()
            return
        }

        if fSuccessor != 0 {
            if fSuccessor <= succ {
                let cs = createSuccessors(skip: false)
                if cs == 0 {
                    restartModel()
                    return
                }
                fSuccessor = cs
            }
            orderFall -= 1
            if orderFall == 0 {
                succ = fSuccessor
                if maxContext != minContext { text -= 1 }
            }
        } else {
            setSuccessor(foundState, succ)
            fSuccessor = minContext
        }

        let ns = numStats(minContext)
        let s0 = summFreq(minContext) - UInt32(ns) - (freq(foundState) - 1)
        let foundFreq = freq(foundState)

        var c = maxContext
        while c != minContext {
            let ns1 = numStats(c)
            if ns1 != 1 {
                if ns1 & 1 == 0 {
                    let oldNU = ns1 >> 1
                    let i = u2i(oldNU)
                    if i != u2i(oldNU + 1) {
                        let ptr = allocUnits(i + 1)
                        if ptr == 0 {
                            restartModel()
                            return
                        }
                        let oldPtr = stats(c)
                        (base + ptr).copyMemory(from: base + oldPtr, byteCount: u2b(oldNU))
                        insertNode(oldPtr, i)
                        setStats(c, ptr)
                    }
                }
                var sf = summFreq(c)
                sf += (2 * ns1 < ns ? 1 : 0) + 2 * ((4 * ns1 <= ns ? 1 : 0) & (sf <= UInt32(8 * ns1) ? 1 : 0))
                setSummFreq(c, sf)
            } else {
                let s = allocUnits(0)
                if s == 0 {
                    restartModel()
                    return
                }
                copyState(s, oneState(c))
                setStats(c, s)
                if freq(s) < PPMd7Model.maxFreq / 4 - 1 {
                    setFreq(s, freq(s) << 1)
                } else {
                    setFreq(s, PPMd7Model.maxFreq - 4)
                }
                setSummFreq(c, freq(s) + initEsc + (ns > 3 ? 1 : 0))
            }
            var cf = 2 * foundFreq * (summFreq(c) + 6)
            let sf = s0 + summFreq(c)
            if cf < 6 * sf {
                cf = 1 + (cf > sf ? 1 : 0) + (cf >= 4 * sf ? 1 : 0)
                setSummFreq(c, summFreq(c) + 3)
            } else {
                cf = 4 + (cf >= 9 * sf ? 1 : 0) + (cf >= 12 * sf ? 1 : 0) + (cf >= 15 * sf ? 1 : 0)
                setSummFreq(c, summFreq(c) + cf)
            }
            let s = stats(c) + ns1 * 6
            setSuccessor(s, succ)
            setU8(s, fsSymbol)
            setU8(s + 1, UInt8(truncatingIfNeeded: cf))
            setNumStats(c, ns1 + 1)
            c = suffix(c)
        }
        maxContext = fSuccessor
        minContext = fSuccessor
    }

    private func rescale() {
        let st = stats(minContext)
        var s = foundState
        // move the found state to the front
        let tmp = readState(s)
        while s != st {
            copyState(s, s - 6)
            s -= 6
        }
        writeState(s, tmp)

        var escFreq = summFreq(minContext) - freq(s)
        setFreq(s, freq(s) + 4)
        let adder: UInt32 = orderFall != 0 ? 1 : 0
        setFreq(s, (freq(s) + adder) >> 1)
        var sumFreq = freq(s)

        var i = numStats(minContext) - 1
        repeat {
            s += 6
            escFreq -= freq(s)
            setFreq(s, (freq(s) + adder) >> 1)
            sumFreq += freq(s)
            if freq(s) > freq(s - 6) {
                var s1 = s
                let t = readState(s1)
                repeat {
                    copyState(s1, s1 - 6)
                    s1 -= 6
                } while s1 != st && UInt32(t.bytes.1) > freq(s1 - 6)
                writeState(s1, t)
            }
            i -= 1
        } while i > 0

        if freq(s) == 0 {
            let ns = numStats(minContext)
            i = 0
            repeat {
                i += 1
                s -= 6
            } while freq(s) == 0
            escFreq += UInt32(i)
            setNumStats(minContext, ns - i)
            if numStats(minContext) == 1 {
                var t = readState(st)
                repeat {
                    t.bytes.1 = t.bytes.1 - (t.bytes.1 >> 1)
                    escFreq >>= 1
                } while escFreq > 1
                insertNode(st, u2i((ns + 1) >> 1))
                foundState = oneState(minContext)
                writeState(foundState, t)
                return
            }
            let n0 = (ns + 1) >> 1, n1 = (numStats(minContext) + 1) >> 1
            if n0 != n1 { setStats(minContext, shrinkUnits(st, n0, n1)) }
        }
        setSummFreq(minContext, sumFreq + escFreq - (escFreq >> 1))
        foundState = stats(minContext)
    }

    private func makeEscFreq(_ numMasked: Int) -> (see: Int, escFreq: UInt32) {
        let ns = numStats(minContext)
        let nonMasked = ns - numMasked
        if ns != 256 {
            let see = Int(ns2Indx[nonMasked - 1]) * 16
                + (nonMasked < numStats(suffix(minContext)) - ns ? 1 : 0)
                + 2 * (summFreq(minContext) < UInt32(11 * ns) ? 1 : 0)
                + 4 * (numMasked > nonMasked ? 1 : 0)
                + hiBitsFlag
            let r = UInt32(seeSumm[see] >> UInt16(seeShift[see]))
            seeSumm[see] = seeSumm[see] &- UInt16(truncatingIfNeeded: r)
            return (see, r + (r == 0 ? 1 : 0))
        }
        return (PPMd7Model.dummySee, 1)
    }

    private func seeUpdate(_ see: Int) {
        if UInt32(seeShift[see]) < PPMd7Model.periodBits {
            seeCount[see] &-= 1
            if seeCount[see] == 0 {
                seeSumm[see] = seeSumm[see] &<< 1
                seeCount[see] = UInt8(truncatingIfNeeded: 3 << Int(seeShift[see]))
                seeShift[see] += 1
            }
        }
    }

    private func nextContext() {
        let c = successor(foundState)
        if orderFall == 0 && c > text {
            minContext = c
            maxContext = c
        } else {
            updateModel()
        }
    }

    private func update1() {
        var s = foundState
        setFreq(s, freq(s) + 4)
        setSummFreq(minContext, summFreq(minContext) + 4)
        if freq(s) > freq(s - 6) {
            swapStates(s, s - 6)
            s -= 6
            foundState = s
            if freq(s) > PPMd7Model.maxFreq { rescale() }
        }
        nextContext()
    }

    private func update1_0() {
        prevSuccess = 2 * freq(foundState) > summFreq(minContext) ? 1 : 0
        runLength += Int32(prevSuccess)
        setSummFreq(minContext, summFreq(minContext) + 4)
        setFreq(foundState, freq(foundState) + 4)
        if freq(foundState) > PPMd7Model.maxFreq { rescale() }
        nextContext()
    }

    private func updateBin() {
        let f = freq(foundState)
        setFreq(foundState, f + (f < 128 ? 1 : 0))
        prevSuccess = 1
        runLength += 1
        nextContext()
    }

    private func update2() {
        setFreq(foundState, freq(foundState) + 4)
        setSummFreq(minContext, summFreq(minContext) + 4)
        if freq(foundState) > PPMd7Model.maxFreq { rescale() }
        runLength = initRL
        updateModel()
    }

    // MARK: decoding

    private var charMask = [Int8](repeating: -1, count: 256)
    private var ps = [Int](repeating: 0, count: 256)

    /// Returns the next byte, -1 at the end marker, -2 on corrupt data.
    func decodeSymbol<R: PPMdRangeDecoder>(_ rc: inout R) -> Int {
        if numStats(minContext) != 1 {
            var s = stats(minContext)
            let count = rc.threshold(summFreq(minContext))
            var hiCnt = freq(s)
            if count < hiCnt {
                rc.decode(0, freq(s))
                foundState = s
                let symbol = Int(sym(s))
                update1_0()
                return symbol
            }
            prevSuccess = 0
            var i = numStats(minContext) - 1
            repeat {
                s += 6
                hiCnt += freq(s)
                if hiCnt > count {
                    rc.decode(hiCnt - freq(s), freq(s))
                    foundState = s
                    let symbol = Int(sym(s))
                    update1()
                    return symbol
                }
                i -= 1
            } while i > 0
            if count >= summFreq(minContext) { return -2 }
            hiBitsFlag = Int(hb2Flag[Int(sym(foundState))])
            rc.decode(hiCnt, summFreq(minContext) - hiCnt)
            for k in 0..<256 { charMask[k] = -1 }
            charMask[Int(sym(s))] = 0
            i = numStats(minContext) - 1
            repeat {
                s -= 6
                charMask[Int(sym(s))] = 0
                i -= 1
            } while i > 0
        } else {
            let os = oneState(minContext)
            hiBitsFlag = Int(hb2Flag[Int(sym(foundState))])
            let idx = (Int(freq(os)) - 1) * 64 + prevSuccess + Int(ns2BSIndx[numStats(suffix(minContext)) - 1])
                + hiBitsFlag + 2 * Int(hb2Flag[Int(sym(os))]) + Int((runLength >> 26) & 0x20)
            let prob = UInt32(binSumm[idx])
            if rc.decodeBit(prob, PPMd7Model.binScale) == 0 {
                binSumm[idx] = UInt16(prob + (1 << PPMd7Model.intBits) - ((prob + 32) >> 7))
                foundState = os
                let symbol = Int(sym(os))
                updateBin()
                return symbol
            }
            let np = prob - ((prob + 32) >> 7)
            binSumm[idx] = UInt16(np)
            initEsc = UInt32(PPMd7Model.expEscape[Int(np >> 10)])
            for k in 0..<256 { charMask[k] = -1 }
            charMask[Int(sym(os))] = 0
            prevSuccess = 0
        }

        while true {
            let numMasked = numStats(minContext)
            repeat {
                orderFall += 1
                if suffix(minContext) == 0 { return -1 }
                minContext = suffix(minContext)
            } while numStats(minContext) == numMasked

            var hiCnt: UInt32 = 0
            var s = stats(minContext)
            var i = 0
            let num = numStats(minContext) - numMasked
            repeat {
                let k = Int(charMask[Int(sym(s))])
                hiCnt += freq(s) & UInt32(bitPattern: Int32(k))
                ps[i] = s
                s += 6
                i -= k
            } while i != num

            let (see, esc) = makeEscFreq(numMasked)
            let freqSum = esc + hiCnt
            let count = rc.threshold(freqSum)
            if count < hiCnt {
                var acc: UInt32 = 0
                var j = 0
                while true {
                    acc += freq(ps[j])
                    if acc > count { break }
                    j += 1
                }
                s = ps[j]
                rc.decode(acc - freq(s), freq(s))
                seeUpdate(see)
                foundState = s
                let symbol = Int(sym(s))
                update2()
                return symbol
            }
            if count >= freqSum { return -2 }
            rc.decode(hiCnt, freqSum - hiCnt)
            seeSumm[see] = seeSumm[see] &+ UInt16(truncatingIfNeeded: freqSum)
            repeat {
                i -= 1
                charMask[Int(sym(ps[i]))] = 0
            } while i != 0
        }
    }
}

/// 7z PPMd stream: 5 property bytes (order, 32-bit memory size), output size known.
public final class PPMd7DecodeStream: ReadStream {
    private let input: ByteInput
    private let model: PPMd7Model
    private var rc: PPMd7zRangeDecoder?
    private var remaining: Int64
    private let order: Int
    private var failed = false

    public init(_ stream: ReadStream, properties: [UInt8], outputSize: Int64) throws {
        guard properties.count >= 5 else { throw ArchiveError.corrupt("PPMd properties") }
        order = Int(properties[0])
        let mem = Int(le32(properties, 1))
        guard order >= 2, order <= 64, mem >= 1 << 11, mem <= 0xFFFF_FFFF - 12 * 3 else {
            throw ArchiveError.corrupt("PPMd properties")
        }
        input = ByteInput(stream)
        model = PPMd7Model(memorySize: mem)
        remaining = outputSize
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if remaining <= 0 { return 0 }
        if rc == nil {
            let src = input
            rc = try PPMd7zRangeDecoder { (try? src.byte()) ?? 0 }
            model.initialize(maxOrder: order)
        }
        let out = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        let n = Int(min(Int64(buffer.count), remaining))
        for i in 0..<n {
            let c = model.decodeSymbol(&rc!)
            if c < 0 { throw ArchiveError.corrupt("PPMd data") }
            out[i] = UInt8(c)
        }
        remaining -= Int64(n)
        return n
    }
}
