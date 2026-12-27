import XCTest
@testable import BinzipEngine

/// RAR fixtures are made by RARLAB's rar 7.23 (RAR5) and 6.24 (`-ma4`, RAR 4.x) with
/// scripts/make_rar_fixtures.sh from the shared fixture files, so extracted data is compared
/// byte for byte with those files in addition to the archives' own CRC-32 / BLAKE2sp checks.
final class RARTests: XCTestCase {
    private static let password = "test1234"

    private func url(_ name: String) -> URL { TestData.fixture("rar/\(name)") }

    private func open(_ name: String, password: String? = nil) throws -> Archive {
        try Archive.open(url(name), password: password)
    }

    private func source(_ name: String) throws -> [UInt8] {
        try Array(Data(contentsOf: TestData.fixture(name)))
    }

    /// Expected content of the files the fixture script puts into the archives.
    private func expected() throws -> [String: [UInt8]] {
        let text = try source("text.txt")
        let random = try source("random.bin")
        return [
            "text.txt": text,
            "random.bin": random,
            "x86.bin": try source("x86.bin"),
            "tree/한글.txt": try source("korean.txt"),
            "tree/sub/small.txt": Array(text.prefix(3000)),
            "tree/sub/deeper/tail.bin": Array(random.prefix(777)),
            "tree/empty.txt": [],
            "links/target.txt": Array("link target\n".utf8),
        ]
    }

    /// Reads every file entry (each stream verifies its own checksum at the end).
    private func readAll(_ a: Archive, password: String? = nil, reversed: Bool = false) throws -> [String: [UInt8]] {
        var out: [String: [UInt8]] = [:]
        var files = a.entries.filter { !$0.isDirectory }
        if reversed { files.reverse() }
        for e in files {
            out[e.path] = try a.reader.openEntry(e, password: password).readAll()
        }
        return out
    }

    private func assertContent(_ name: String, password: String? = nil, files: [String],
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let a = try open(name, password: password)
        let got = try readAll(a, password: password)
        let want = try expected()
        XCTAssertEqual(Set(got.keys), Set(files), name, file: file, line: line)
        for f in files {
            if let w = want[f] { XCTAssertEqual(got[f], w, "\(name): \(f)", file: file, line: line) }
        }
        XCTAssertTrue(Extractor.test(a, callbacks: callbacks(password)).ok, name, file: file, line: line)
    }

    private func callbacks(_ password: String?) -> JobCallbacks {
        var cb = JobCallbacks()
        cb.askPassword = { _, attempt in attempt == 0 ? password : nil }
        return cb
    }

    private let treeFiles = ["tree/한글.txt", "tree/sub/small.txt", "tree/sub/deeper/tail.bin", "tree/empty.txt"]

    // MARK: RAR 5.0

    func testRAR5CompressionLevels() throws {
        try assertContent("rar5_store.rar", files: ["random.bin"] + treeFiles)
        try assertContent("rar5_fastest.rar", files: ["text.txt"])
        try assertContent("rar5_normal.rar", files: ["text.txt", "random.bin"] + treeFiles)
        try assertContent("rar5_best.rar", files: ["text.txt", "x86.bin"])
        let a = try open("rar5_normal.rar")
        XCTAssertEqual(a.formatName, "RAR5")
        XCTAssertFalse(a.isSolid)
        let dirs = Set(a.entries.filter(\.isDirectory).map(\.path))
        XCTAssertEqual(dirs, ["tree", "tree/sub", "tree/sub/deeper", "tree/empty_dir"])
        let text = try XCTUnwrap(a.entries.first { $0.path == "text.txt" })
        XCTAssertEqual(text.crc32, 0x4703_99AC)
        XCTAssertEqual(text.method, "RAR5 Normal")
        XCTAssertEqual(text.posixPermissions, 0o644)
        XCTAssertNotNil(text.modified)
    }

    func testRAR5SolidInAnyOrder() throws {
        try assertContent("rar5_solid.rar", files: ["text.txt", "random.bin"] + treeFiles)
        let a = try open("rar5_solid.rar")
        XCTAssertTrue(a.isSolid)
        let want = try expected()
        // Backwards order restarts the solid stream for every entry.
        for (k, v) in try readAll(a, reversed: true) { XCTAssertEqual(v, want[k], k) }
        // Opening a later entry while an earlier one is only partly read.
        let files = a.entries.filter { !$0.isDirectory }
        _ = try a.reader.openEntry(files[0], password: nil).readUpTo(100)
        XCTAssertEqual(try a.reader.openEntry(files[3], password: nil).readAll(), want[files[3].path])
    }

    func testRAR5BLAKE2sp() throws {
        try assertContent("rar5_blake2.rar", files: ["text.txt"] + treeFiles)
        XCTAssertEqual(BLAKE2sp.hash([]).map { String(format: "%02x", $0) }.joined(),
                       "dd0e891776933f43c7d032b08a917e25741f8aa9a12c12e1cac8801500f2ca4f")
        // Flip one byte of stored data: the BLAKE2sp check must catch it.
        var bytes = try Array(Data(contentsOf: url("rar5_blake2.rar")))
        let r = try RARReader(sources: [MemorySource(bytes)])
        let tail = try XCTUnwrap(r.entries.first { $0.path == "tree/sub/deeper/tail.bin" })
        XCTAssertNil(tail.crc32)
        let marker = Array(try source("random.bin").prefix(16))
        let at = try XCTUnwrap(find(marker, in: bytes))
        bytes[at + 5] ^= 1
        let bad = try RARReader(sources: [MemorySource(bytes)])
        XCTAssertThrowsError(try bad.openEntry(tail, password: nil).readAll()) {
            XCTAssertEqual(($0 as? ArchiveError)?.code, .crcMismatch)
        }
    }

    func testRAR5CRCDetectsCorruption() throws {
        var bytes = try Array(Data(contentsOf: url("rar5_store.rar")))
        let marker = Array(try source("random.bin")[1000..<1016])
        let at = try XCTUnwrap(find(marker, in: bytes))
        bytes[at] ^= 0x80
        let r = try RARReader(sources: [MemorySource(bytes)])
        let e = try XCTUnwrap(r.entries.first { $0.path == "random.bin" })
        XCTAssertThrowsError(try r.openEntry(e, password: nil).readAll()) {
            XCTAssertEqual(($0 as? ArchiveError)?.code, .crcMismatch)
        }
    }

    func testRAR5Filters() throws {
        try assertContent("rar5_x86.rar", files: ["x86.bin"])      // E8
        try assertContent("rar5_e8e9.rar", files: ["synth_x86.bin"]) // E8E9
        try assertContent("rar5_delta.rar", files: ["random.bin", "text.txt"])
    }

    func testARMFilterInvertsEncoder() {
        var plain = TestData.random(4096, seed: 3)
        for i in stride(from: 3, to: plain.count, by: 16) { plain[i] = 0xEB }
        // Encoder side: BL offsets become absolute (offset + position / 4).
        var encoded = plain
        let fileOffset: Int64 = 1 << 20
        for pos in stride(from: 0, to: encoded.count - 3, by: 4) where encoded[pos + 3] == 0xEB {
            var v = UInt32(encoded[pos]) | UInt32(encoded[pos + 1]) << 8 | UInt32(encoded[pos + 2]) << 16
            v = v &+ UInt32((fileOffset + Int64(pos)) / 4)
            encoded[pos] = UInt8(v & 0xFF); encoded[pos + 1] = UInt8((v >> 8) & 0xFF); encoded[pos + 2] = UInt8((v >> 16) & 0xFF)
        }
        XCTAssertEqual(RARUnpacker.apply(.arm, encoded, fileOffset: fileOffset), plain)
    }

    func testRAR5Encryption() throws {
        let a = try open("rar5_aes.rar")
        XCTAssertTrue(a.isEncrypted)
        let e = try XCTUnwrap(a.entries.first { $0.path == "text.txt" })
        XCTAssertEqual(e.method, "RAR5 Normal AES-256")
        XCTAssertNil(e.crc32, "stored CRCs are HMAC tweaked")
        XCTAssertThrowsError(try a.reader.openEntry(e, password: nil)) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try a.reader.openEntry(e, password: "wrong")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
        try assertContent("rar5_aes.rar", password: RARTests.password, files: ["text.txt", "random.bin"])
    }

    func testRAR5HeaderEncryption() throws {
        XCTAssertThrowsError(try open("rar5_aes_headers.rar")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try open("rar5_aes_headers.rar", password: "wrong")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
        try assertContent("rar5_aes_headers.rar", password: RARTests.password, files: ["text.txt"] + treeFiles)
    }

    func testRAR5Volumes() throws {
        try assertContent("rar5_split.part1.rar", files: ["text.txt", "random.bin"])
        try assertContent("rar5_solid_split.part1.rar", files: ["text.txt"] + treeFiles)
        try assertContent("rar5_aes_split.part1.rar", password: RARTests.password, files: ["text.txt"])
        // Opening a later volume opens the whole set.
        let a = try Archive.open(url("rar5_split.part3.rar"))
        XCTAssertEqual(a.volumes.map(\.lastPathComponent), ["rar5_split.part1.rar", "rar5_split.part2.rar", "rar5_split.part3.rar"])
        XCTAssertTrue(Volumes.isSecondaryVolume(url("rar5_split.part2.rar")))
        XCTAssertFalse(Volumes.isSecondaryVolume(url("rar5_split.part1.rar")))
    }

    func testMissingVolume() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent("rar5_split.part1.rar")
        try FileManager.default.copyItem(at: url("rar5_split.part1.rar"), to: copy)
        let a = try Archive.open(copy)
        let e = try XCTUnwrap(a.entries.first { $0.path == "text.txt" })
        XCTAssertThrowsError(try a.reader.openEntry(e, password: nil).readAll()) {
            XCTAssertEqual(($0 as? ArchiveError)?.code, .missingVolume)
        }
    }

    func testRAR5LinksAndComment() throws {
        let a = try open("rar5_links.rar")
        let link = try XCTUnwrap(a.entries.first { $0.path == "links/symlink.txt" })
        XCTAssertTrue(link.isSymlink)
        XCTAssertEqual(link.linkTarget, "target.txt")
        try assertContent("rar5_links.rar", files: ["links/symlink.txt", "links/target.txt"])
        XCTAssertEqual(try open("rar5_store.rar").comment, "Binzip RAR fixture comment\n")
    }

    // MARK: RAR 4.x

    func testRAR4CompressionLevels() throws {
        try assertContent("rar4_store.rar", files: ["random.bin"] + treeFiles)
        try assertContent("rar4_normal.rar", files: ["text.txt", "random.bin"] + treeFiles)
        try assertContent("rar4_best.rar", files: ["text.txt", "x86.bin"])
        let a = try open("rar4_normal.rar")
        XCTAssertEqual(a.formatName, "RAR")
        let text = try XCTUnwrap(a.entries.first { $0.path == "text.txt" })
        XCTAssertEqual(text.method, "RAR2.9 Normal")
        XCTAssertEqual(text.crc32, 0x4703_99AC)
        XCTAssertTrue(a.entries.contains { $0.path == "tree/sub/deeper" && $0.isDirectory })
    }

    func testRAR4Solid() throws {
        try assertContent("rar4_solid.rar", files: ["text.txt", "random.bin"] + treeFiles)
        let a = try open("rar4_solid.rar")
        XCTAssertTrue(a.isSolid)
        let want = try expected()
        for (k, v) in try readAll(a, reversed: true) { XCTAssertEqual(v, want[k], k) }
    }

    func testRAR4Filters() throws {
        try assertContent("rar4_x86.rar", files: ["x86.bin"])          // E8 program
        try assertContent("rar4_e8e9.rar", files: ["synth_x86.bin"])   // E8E9 program
        try assertContent("rar4_delta.rar", files: ["text.txt"])       // delta program
    }

    func testRAR4PPMd() throws {
        try assertContent("rar4_ppmd.rar", files: ["text.txt"])        // PPMd var.H text block
    }

    func testRAR4MultimediaFilters() throws {
        // audio (wave.raw) and true color (image.bmp) RarVM standard programs; CRCs are verified
        for name in ["rar4_audio.rar", "rar4_rgb.rar"] {
            let a = try open(name)
            let r = Extractor.test(a, callbacks: JobCallbacks())
            XCTAssertTrue(r.ok, "\(name): \(r.errors)")
            XCTAssertEqual(r.processedFiles, 1, name)
        }
    }

    func testRAR4Encryption() throws {
        let a = try open("rar4_aes.rar")
        let e = try XCTUnwrap(a.entries.first { $0.path == "random.bin" })
        XCTAssertEqual(e.method, "RAR2.9 Normal AES-128")
        XCTAssertThrowsError(try a.reader.openEntry(e, password: nil)) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try a.reader.openEntry(e, password: "wrong").readAll()) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
        try assertContent("rar4_aes.rar", password: RARTests.password, files: ["text.txt", "random.bin"])
    }

    func testRAR4HeaderEncryption() throws {
        XCTAssertThrowsError(try open("rar4_aes_headers.rar")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try open("rar4_aes_headers.rar", password: "wrong")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
        try assertContent("rar4_aes_headers.rar", password: RARTests.password, files: ["text.txt"] + treeFiles)
    }

    func testRAR4Volumes() throws {
        try assertContent("rar4_split.rar", files: ["text.txt", "random.bin"])
        let a = try Archive.open(url("rar4_split.r01"))
        XCTAssertEqual(a.volumes.map(\.lastPathComponent), ["rar4_split.rar", "rar4_split.r00", "rar4_split.r01"])
        XCTAssertTrue(Volumes.isSecondaryVolume(url("rar4_split.r00")))
        try assertContent("rar4_aes_solid_split.part1.rar", password: RARTests.password, files: ["text.txt"] + treeFiles)
    }

    func testRAR4LinksAndComment() throws {
        let a = try open("rar4_links.rar")
        let link = try XCTUnwrap(a.entries.first { $0.path == "links/symlink.txt" })
        XCTAssertTrue(link.isSymlink)
        XCTAssertEqual(String(decoding: try a.reader.openEntry(link, password: nil).readAll(), as: UTF8.self), "target.txt")
        XCTAssertEqual(try open("rar4_store.rar").comment, "Binzip RAR fixture comment\n")
    }

    func testRAR4UnicodeNameEncoding() {
        // "tree\한글.txt": 5 chars copied from the ASCII name, then high-byte and full 16 bit codes.
        let std = Array("tree\\".utf8) + [0xED, 0x95, 0x9C, 0xEA, 0xB8, 0x80] + Array(".txt".utf8)
        let enc: [UInt8] = [0xD5, 0xD8, 0x03, 0x5C, 0x00, 0xAE, 0x2E, 0x00, 0x74, 0x78, 0x74]
        XCTAssertEqual(RARReader.decodeUnicodeName(std, enc), "tree\\한글.txt")
    }

    func testCLITestCommandAcceptsEveryFixture() throws {
        // Mirrors `binzip t`: every supported fixture must test clean through the job layer.
        let names = try FileManager.default.contentsOfDirectory(atPath: TestData.fixture("rar").path)
        let primaries = names.filter { !Volumes.isSecondaryVolume(URL(fileURLWithPath: $0)) && $0.hasSuffix(".rar") }
        XCTAssertGreaterThan(primaries.count, 25)
        for n in primaries.sorted() {
            let a = try Archive.open(url(n), password: RARTests.password)
            let report = Extractor.test(a, callbacks: callbacks(RARTests.password))
            XCTAssertTrue(report.ok, "\(n): \(report.errors)")
        }
    }

    private func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard needle.count <= hay.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
        return nil
    }
}
