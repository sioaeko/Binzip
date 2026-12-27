// SPDX-License-Identifier: MIT
import XCTest
@testable import BinzipEngine

final class BlockEngineTests: XCTestCase {
    private func encode(_ input: [UInt8], lzma: Bool, threads: Int, step: Int, level: Int) throws -> [UInt8] {
        let saved = EngineThreads.count
        EngineThreads.count = threads
        defer { EngineThreads.count = saved }
        let output = MemoryWriteStream()
        var options = LZMAEncoderOptions(level: level)
        options.lc = 2
        options.lp = 2
        options.pb = 4
        let stream: WriteStream
        let finish: () throws -> Void
        if lzma {
            let encoder = LZMA2EncodeStream(output, options: options)
            stream = encoder
            finish = encoder.finish
        } else {
            let encoder = DeflateWriteStream(level: level, output: output)
            stream = encoder
            finish = encoder.finish
        }
        try input.withUnsafeBytes { raw in
            for p in stride(from: 0, to: input.count, by: step) {
                try stream.write(UnsafeRawBufferPointer(rebasing: raw[p..<min(p + step, input.count)]))
            }
        }
        try finish()
        try finish()
        XCTAssertThrowsError(try stream.write([9]))
        return output.data
    }

    func testStableBlocksAcrossWritesAndWorkers() throws {
        for (lzma, levels) in [(false, [1, 6, 9]), (true, [1, 6])] {
            let n = lzma ? (4 << 20) : DeflateEncoder.unit
            let period = TestData.random(32501)
            var input = TestData.random(2 * n + 33, seed: 21)
            for i in (n - 1024)..<input.count { input[i] = period[i % period.count] }
            for i in 65536..<131072 { input[i] = 23 }
            for level in levels {
                let packed = try encode(input, lzma: lzma, threads: 1, step: 65537, level: level)
                let other = try encode(input, lzma: lzma, threads: 5, step: input.count, level: level)
                XCTAssertTrue(packed == other)
                XCTAssertLessThan(packed.count, n + n / 2)
                let decoder: ReadStream
                if lzma {
                    decoder = LZMA2DecodeStream(MemoryReadStream(packed), dictionarySize: LZMAEncoderOptions(level: level).dictionarySize)
                } else {
                    decoder = InflateStream(MemoryReadStream(packed))
                }
                let output = MemoryWriteStream()
                try decoder.copy(to: output, bufferSize: 509)
                XCTAssertTrue(input == output.data)
            }
        }
    }

    func testLZMAOutputCrossesDictionaryAndReadBoundaries() throws {
        var options = LZMAEncoderOptions(level: 6)
        options.dictionarySize = 4096
        let period = TestData.random(4081)
        var input = TestData.random(65536, seed: 71)
        for i in 0..<196721 {
            input.append(i % 18047 < 3141 ? UInt8(i % 7) : period[i % period.count])
        }
        let encoded = MemoryWriteStream()
        let encoder = LZMA2EncodeStream(encoded, options: options)
        try encoder.write(input)
        try encoder.finish()
        for chunk in [1, 2, 17, 273, 4095, 4096, 4097, 65539, 262144] {
            let decoder = LZMA2DecodeStream(MemoryReadStream(encoded.data), dictionarySize: options.dictionarySize)
            let output = MemoryWriteStream()
            try decoder.copy(to: output, bufferSize: chunk)
            XCTAssertTrue(input == output.data, "chunk \(chunk)")
        }
    }

    func testProbeDetectsShiftedDuplicatesAndBytePairs() {
        var noise = TestData.random(4 << 20)
        XCTAssertEqual(BlockProbe.storedMask(noise, history: []), UInt64.max)
        XCTAssertFalse(BlockProbe.preferStored(Array(noise.dropFirst(123)), history: [noise]))
        for i in stride(from: 1, to: noise.count, by: 2) { noise[i] = noise[i - 1] }
        XCTAssertEqual(BlockProbe.storedMask(noise, history: []), 0)
    }

    func testFullDeflateWindowSurvivesBlockBoundary() throws {
        let period = TestData.random(32768, seed: 101)
        let input = Array(repeating: period, count: 32).flatMap { $0 }
        let compressed = try Deflate.compress(input)
        XCTAssertLessThan(compressed.count, 60000)
        let trailer: [UInt8] = [7, 8, 9, 10, 11, 12, 13]
        for n in [3, 257, 258, 259, 4096, 65537, 131072] {
            let source = MemoryReadStream(compressed + trailer)
            let decoder = InflateStream(source)
            let output = MemoryWriteStream()
            try decoder.copy(to: output, bufferSize: n)
            XCTAssertTrue(output.data == input)
            XCTAssertEqual(try decoder.takeUnusedInput() + source.readAll(), trailer)
        }
        XCTAssertThrowsError(try Inflate.decompress(Array(compressed.dropLast())))
    }

    func testBufferedInflateWithReadAheadAndOverlaps() throws {
        let input = TestData.random(80000) + TestData.text(320000)
            + [UInt8](repeating: 23, count: 200000) + TestData.random(90000)
        let packed = try Deflate.compress(input)
        let tail = TestData.random(49)
        for n in [258, 512, 8191, 32768, 262144] {
            let src = MemoryReadStream(packed + tail)
            let inf = InflateStream(src)
            let out = MemoryWriteStream()
            try inf.copy(to: out, bufferSize: n)
            XCTAssertTrue(input == out.data)
            XCTAssertEqual(try inf.takeUnusedInput() + src.readAll(), tail)
        }
    }

    func testOutputCreationDoesNotTruncateAnExistingFile() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("already-here.bin")
        let original = Data([19, 23, 31, 37])
        try original.write(to: target)
        XCTAssertThrowsError(try FileWriteStream(url: target))
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testBatchedZIPOutputIsOrderedAndCancellable() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = EngineThreads.count
        defer { EngineThreads.count = old }
        var files: [URL] = []
        var total: Int64 = 0
        for i in 0..<48 {
            let url = dir.appendingPathComponent("값-\(i).bin")
            let n: Int
            switch i {
            case 20: n = DeflateEncoder.unit * 2
            case 21: n = DeflateEncoder.unit + 1
            case 22: n = DeflateEncoder.unit * 3 + 17
            case 23: n = DeflateEncoder.unit + 123
            default: n = i * 991
            }
            try Data(i % 2 == 0 ? TestData.text(n) : TestData.random(n)).write(to: url)
            files.append(url)
            total += Int64(n)
        }
        var reference: Data?
        for threads in [1, 6] {
            EngineThreads.count = threads
            let zip = dir.appendingPathComponent("run\(threads).zip")
            let owner = Thread.current
            var last: Int64 = 0
            var cb = JobCallbacks()
            cb.progress = { done, size, _ in
                XCTAssertTrue(Thread.current === owner)
                XCTAssertEqual(size, total)
                XCTAssertGreaterThanOrEqual(done, last)
                last = done
            }
            let report = Compressor.create(at: zip, from: files, options: CompressOptions(), callbacks: cb)
            XCTAssertTrue(report.ok, "\(report.errors)")
            XCTAssertEqual(last, total)
            let actual = try Data(contentsOf: zip)
            if let reference { XCTAssertTrue(actual == reference) }
            reference = actual
            let a = try Archive.open(zip)
            XCTAssertEqual(a.entries.map(\.path), files.map(\.lastPathComponent))
            for (e, url) in Swift.zip(a.entries, files) {
                XCTAssertTrue(try Data(a.reader.openEntry(e, password: nil).readAll()) == Data(contentsOf: url))
            }
        }
        let dest = dir.appendingPathComponent("cancel.zip")
        var cancel = false
        var cb = JobCallbacks()
        cb.progress = { done, _, _ in if done > 5000 { cancel = true } }
        cb.isCancelled = { cancel }
        XCTAssertTrue(Compressor.create(at: dest, from: files, options: CompressOptions(), callbacks: cb).cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }

    func testDirectorySelectionOnlyMatchesWholeComponents() {
        let set = ArchivePathSet(["a/b/c", "a/b", "a/b/d", "한글", "A/x", "한글"])
        XCTAssertTrue(set.contains("a/b", includeExact: true))
        XCTAssertFalse(set.contains("a/b", includeExact: false))
        XCTAssertTrue(set.contains("a/b/c", includeExact: false))
        XCTAssertTrue(set.contains("한글/자료".decomposedStringWithCanonicalMapping, includeExact: false))
        XCTAssertFalse(set.contains("a/bc", includeExact: true))
        XCTAssertFalse(set.contains("a/x", includeExact: true))
        XCTAssertFalse(set.contains("a", includeExact: true))
        XCTAssertFalse(ArchivePathSet([String]()).contains("a", includeExact: true))
    }

    func testPathFastPathAndDeepSelections() {
        for (path, expected) in [("", ""), ("file", "file"), ("x/y.txt", "x/y.txt"),
                                 ("//x/././y/", "x/y"), ("x/..", "x/.."), ("x/../a", "x/../a"),
                                 ("x/.", "x"), ("./hidden", "hidden"), (".a/b", ".a/b"),
                                 ("C:\\x\\y", "x/y"), ("한글".decomposedStringWithCanonicalMapping, "한글")] {
            XCTAssertEqual(Array(normalizeArchivePath(path).utf8), Array(expected.utf8))
        }
        let name = String(repeating: "p/", count: 12000) + "leaf"
        let paths = ArchivePathSet([name])
        XCTAssertTrue(paths.contains(name, includeExact: true))
        XCTAssertFalse(paths.contains(name + "x", includeExact: true))
    }

    #if os(Windows)
    func testWindowsDOSLocalTimeAndListing() throws {
        for month in [1, 7, 12] {
            let date = UInt16((2021 - 1980) << 9 | month << 5 | 1)
            let time = UInt16(1 << 11 | 2 << 5 | 2)
            let instant = try XCTUnwrap(DOSDateTime.date(time: time, date: date))
            XCTAssertEqual(WindowsArchiveTime.listing(instant), String(format: "2021-%02d-01 01:02:04", month))
            XCTAssertEqual(DOSDateTime.encode(instant).date, date)
            XCTAssertEqual(DOSDateTime.encode(instant).time, time)
        }
    }
    #endif

    func testUTF8ZipHostForMacUnzip() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("utf8-host.zip")
        let name = "한글/日本語 😀.txt"
        let writer = try ZipWriter(url: url)
        try writer.addDirectory(path: "한글")
        try writer.addStream(path: name, size: 1, modified: Date(), open: { MemoryReadStream([42]) })
        try writer.addStream(path: "plain.txt", size: 1, modified: Date(), open: { MemoryReadStream([43]) })
        try writer.finish()
        let bytes = try Array(Data(contentsOf: url))
        var pos = Int(le32(bytes, bytes.count - 6))
        #if os(Windows)
        let hosts: [UInt8] = [10, 10, 0]
        #else
        let hosts: [UInt8] = [3, 3, 3]
        #endif
        for (i, host) in hosts.enumerated() {
            XCTAssertEqual(le32(bytes, pos), 0x02014B50)
            XCTAssertEqual(bytes[pos + 5], host)
            XCTAssertEqual(bytes[pos + 9] & 8 != 0, i < 2)
            pos += 46 + Int(le16(bytes, pos + 28)) + Int(le16(bytes, pos + 30)) + Int(le16(bytes, pos + 32))
        }
        let a = try Archive.open(url)
        XCTAssertTrue(a.entries[0].isDirectory)
        XCTAssertEqual(a.entries[1].path, name)
    }

    func testUnflaggedAppleZipName() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("unflagged.zip")
        let name = "한글/Café 日本語 😀.txt"
        let writer = try ZipWriter(url: url, options: ZipWriteOptions())
        try writer.addStream(path: name, size: 1, modified: Date(), open: { MemoryReadStream([42]) })
        try writer.finish()
        var bytes = try Array(Data(contentsOf: url))
        let central = Int(le32(bytes, bytes.count - 6))
        XCTAssertEqual(le32(bytes, central), 0x02014B50)
        bytes[7] &= 0xF7
        bytes[central + 9] &= 0xF7
        try Data(bytes).write(to: url)
        let a = try Archive.open(url)
        XCTAssertEqual(a.entries.first?.path, name)
        try a.setCodePage(437)
        XCTAssertNotEqual(a.entries.first?.path, name)
        try a.setCodePage(0)
        XCTAssertEqual(a.entries.first?.path, name)
        XCTAssertFalse(TextDecoding.isValidUTF8([65, 0, 0xFF]))
    }

    func testZipMetadataWhenEditing() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("apple.zip")
        var options = ZipWriteOptions()
        options.comment = "archive"
        let writer = try ZipWriter(url: url, options: options)
        let bytes = TestData.text(60000)
        try writer.addStream(path: "launch.command", size: Int64(bytes.count), modified: Date(),
                             permissions: 0o755, open: { MemoryReadStream(bytes) })
        try writer.addDirectory(path: "remove")
        try writer.finish()
        let edited = ArchiveEditor.modify(try Archive.open(url), adding: [], removing: ["remove"], callbacks: JobCallbacks())
        XCTAssertTrue(edited.ok, "\(edited.errors)")
        let archive = try Archive.open(url)
        XCTAssertEqual(archive.comment, "archive")
        let entry = try XCTUnwrap(archive.entries.first)
        #if !os(Windows)
        XCTAssertEqual(entry.posixPermissions, 0o755)
        #endif
        XCTAssertTrue(try archive.reader.openEntry(entry, password: nil).readAll() == bytes)
    }

    func testZipReadsSmallIncompressibleSourceOnce() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("small.zip")
        let data = TestData.random(192000)
        var opens = 0, progress = 0
        let writer = try ZipWriter(url: url)
        try writer.addStream(path: "a.bin", size: Int64(data.count), modified: Date(), open: {
            opens += 1
            return MemoryReadStream(data)
        }, progress: { progress += $0 })
        try writer.finish()
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(progress, data.count)
        let a = try Archive.open(url)
        let item = try XCTUnwrap(a.entries.first)
        XCTAssertEqual(item.size, item.compressedSize)
        XCTAssertTrue(try a.reader.openEntry(item, password: nil).readAll() == data)
    }

    func testZIPReadAheadRespectsSkipsCRCTimeAndCancellation() throws {
        let dir = TestData.tempDir()
        let fm = FileManager.default
        let old = EngineThreads.count
        defer { EngineThreads.count = old; try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("batch.zip")
        let stamp = Date(timeIntervalSince1970: 1600000000)
        let writer = try ZipWriter(url: url)
        for i in 0..<20 {
            let raw = TestData.text(i == 5 ? 123 : 700000 + i)
            try writer.addStream(path: "m\(i).txt", size: Int64(raw.count), modified: stamp, open: { MemoryReadStream(raw) })
        }
        try writer.finish()
        // Only the second central CRC is wrong. Check at EOF, even in a worker.
        var bytes = try Array(Data(contentsOf: url))
        let first = Int(le32(bytes, bytes.count - 6))
        let second = first + 46 + Int(le16(bytes, first + 28)) + Int(le16(bytes, first + 30)) + Int(le16(bytes, first + 32))
        XCTAssertEqual(le32(bytes, second), 0x02014b50)
        bytes[second + 16] ^= 1
        try Data(bytes).write(to: url)
        let a = try Archive.open(url)
        EngineThreads.count = 4
        do {
            let ahead = try XCTUnwrap(ZipReadAhead(a.reader, entries: a.entries))
            XCTAssertNotNil(try ahead.open(at: 0))
            XCTAssertThrowsError(try ahead.open(at: 1)) { XCTAssertEqual(($0 as? ArchiveError)?.code, .crcMismatch) }
            XCTAssertNotNil(try ahead.open(at: 2))
            XCTAssertNil(try ahead.open(at: 5))
        }
        let check = Extractor.test(a, callbacks: JobCallbacks())
        XCTAssertEqual(check.errors.count, 1)
        XCTAssertTrue(check.errors.first?.hasPrefix("m1.txt:") == true)
        XCTAssertEqual(check.processedFiles, 19)
        for threads in [1, 4] {
            EngineThreads.count = threads
            let dest = dir.appendingPathComponent("out\(threads)")
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            let preserved = dest.appendingPathComponent("m1.txt")
            try Data("existing".utf8).write(to: preserved)
            let owner = Thread.current
            var order: [String] = []
            var last: Int64 = 0
            var cb = JobCallbacks()
            cb.askOverwrite = { entry, _ in
                XCTAssertTrue(Thread.current === owner)
                XCTAssertEqual(entry.path, "m1.txt")
                return .skip
            }
            cb.progress = { done, _, name in
                XCTAssertTrue(Thread.current === owner)
                XCTAssertGreaterThanOrEqual(done, last)
                if !name.isEmpty && order.last != name { order.append(name) }
                last = done
            }
            let report = Extractor.extract(a, options: ExtractOptions(destination: dest), callbacks: cb)
            XCTAssertTrue(report.ok, "\(report.errors)")
            XCTAssertEqual(report.processedFiles, 19)
            XCTAssertEqual(order, a.entries.map(\.path))
            XCTAssertEqual(try Data(contentsOf: preserved), Data("existing".utf8))
            for i in 0..<20 where i != 1 {
                let output = dest.appendingPathComponent("m\(i).txt")
                XCTAssertTrue(try Data(contentsOf: output) == Data(TestData.text(i == 5 ? 123 : 700000 + i)))
                let attrs = try fm.attributesOfItem(atPath: output.path)
                let modified = try XCTUnwrap(attrs[.modificationDate] as? Date)
                XCTAssertEqual(modified.timeIntervalSince1970, stamp.timeIntervalSince1970, accuracy: 1)
            }
        }
        let cancel = dir.appendingPathComponent("cancel")
        var hooks = JobCallbacks()
        var stop = false
        hooks.progress = { n, _, _ in stop = n > 0 }
        hooks.isCancelled = { stop }
        XCTAssertTrue(Extractor.extract(a, options: ExtractOptions(destination: cancel), callbacks: hooks).cancelled)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: cancel.path).isEmpty)
        stop = false
        let stopped = Extractor.test(a, callbacks: hooks)
        XCTAssertTrue(stopped.cancelled)
        XCTAssertTrue(stopped.errors.isEmpty)
        XCTAssertEqual(stopped.processedFiles, 0)
        for threads in [1, 4] {
            EngineThreads.count = threads
            let dest = dir.appendingPathComponent("replace\(threads)")
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            let first = dest.appendingPathComponent("m0.txt")
            let bad = dest.appendingPathComponent("m1.txt")
            let saved = Data("must survive".utf8)
            try saved.write(to: first)
            try saved.write(to: bad)
            var opts = ExtractOptions(destination: dest)
            opts.overwrite = .overwrite
            opts.entries = Array(a.entries.prefix(2))
            stop = false
            XCTAssertTrue(Extractor.extract(a, options: opts, callbacks: hooks).cancelled)
            XCTAssertEqual(try Data(contentsOf: first), saved)
            let report = Extractor.extract(a, options: opts, callbacks: JobCallbacks())
            XCTAssertEqual(report.errors.count, 1)
            XCTAssertTrue(try Data(contentsOf: first) == Data(TestData.text(700000)))
            XCTAssertEqual(try Data(contentsOf: bad), saved)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path).sorted(), ["m0.txt", "m1.txt"])
        }
    }

    func testZIPReadAheadChunkBoundariesAndVerificationProgress() throws {
        let dir = TestData.tempDir()
        let old = EngineThreads.count
        defer { EngineThreads.count = old; try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chunks.zip")
        let writer = try ZipWriter(url: url)
        let block = 256 << 10
        let sizes = [block - 1, block, block + 1, 3 * block, 2 * block + 19, 4096]
        for (i, size) in sizes.enumerated() {
            let data = [UInt8](repeating: UInt8(i + 1), count: size)
            try writer.addStream(path: "\(i).bin", size: Int64(size), modified: Date(), open: { MemoryReadStream(data) })
        }
        try writer.finish()
        let a = try Archive.open(url)
        EngineThreads.count = 2
        let ahead = try XCTUnwrap(ZipReadAhead(a.reader, entries: a.entries))
        for i in [0, 1, 3, 4, 5] {
            let result = try XCTUnwrap(ahead.open(at: i))
            let sink = MemoryWriteStream()
            var count = 0
            try result.copy(to: sink) { count += $0 }
            XCTAssertEqual(count, sizes[i])
            XCTAssertTrue(sink.data == [UInt8](repeating: UInt8(i + 1), count: sizes[i]))
        }
        let owner = Thread.current
        var callbacks = JobCallbacks()
        var chunks: [Int] = []
        var last: Int64 = 0
        callbacks.progress = { done, total, _ in
            XCTAssertTrue(Thread.current === owner)
            XCTAssertEqual(total, Int64(sizes.reduce(0, +)))
            chunks.append(Int(done - last))
            last = done
        }
        let checked = Extractor.test(a, callbacks: callbacks)
        XCTAssertTrue(checked.ok)
        XCTAssertEqual(checked.processedFiles, sizes.count)
        XCTAssertEqual(chunks, [block - 1, block, block, 1, block, block, block, block, block, 19, 4096])
    }

    func testEditRetainsCheckedDeflateAndPreservesOriginalOnFailure() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("edit.zip")
        let raw = TestData.text(750000)
        var o = ZipWriteOptions()
        o.level = 1
        let writer = try ZipWriter(url: url, options: o)
        try writer.addStream(path: "keep.txt", size: Int64(raw.count), modified: Date(), open: { MemoryReadStream(raw) })
        try writer.addDirectory(path: "drop")
        try writer.finish()

        func start(_ a: [UInt8]) -> Int { 30 + Int(le16(a, 26)) + Int(le16(a, 28)) }
        var original = try Array(Data(contentsOf: url))
        let p = start(original), n = Int(le32(original, 18))
        XCTAssertTrue(n > 0 && n < raw.count)
        var cancel = JobCallbacks()
        cancel.isCancelled = { true }
        let aborted = ArchiveEditor.modify(try Archive.open(url), adding: [], removing: ["drop"], callbacks: cancel)
        XCTAssertTrue(aborted.cancelled)
        XCTAssertTrue(try Array(Data(contentsOf: url)) == original)
        let edited = ArchiveEditor.modify(try Archive.open(url), adding: [], removing: ["drop"], callbacks: JobCallbacks())
        XCTAssertTrue(edited.ok, "\(edited.errors)")
        let changed = try Array(Data(contentsOf: url))
        let q = start(changed)
        XCTAssertTrue(changed[q..<(q + n)].elementsEqual(original[p..<(p + n)]))
        XCTAssertEqual(try Archive.open(url).entries.map(\.path), ["keep.txt"])
        original[p] |= 6 // Reserved block type.
        try Data(original).write(to: url)
        let failed = ArchiveEditor.modify(try Archive.open(url), adding: [], removing: ["drop"], callbacks: JobCallbacks())
        XCTAssertFalse(failed.ok)
        XCTAssertTrue(try Array(Data(contentsOf: url)) == original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["edit.zip"])
    }

    func testVolumePatchAndTruncateAcrossFlush() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("volume")
        let w = try VolumeWriter(url: url)
        try w.write([UInt8](repeating: 0, count: (1 << 20) + 33))
        try w.patch(disk: 0, offset: 1 << 20, bytes: [99, 88])
        try w.truncate(toOffset: (1 << 20) + 2)
        try w.patch(disk: 0, offset: 15, bytes: [31, 32])
        try w.truncate(toOffset: 25)
        try w.write([1, 2])
        try w.finish()
        var expected = [UInt8](repeating: 0, count: 27)
        expected[15] = 31
        expected[16] = 32
        expected[25] = 1
        expected[26] = 2
        XCTAssertEqual(try Array(Data(contentsOf: url)), expected)
        XCTAssertEqual(w.totalWritten, Int64(expected.count))
    }
}
