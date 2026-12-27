import XCTest
@testable import BinzipEngine

final class JobTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = TestData.tempDir()
        let src = dir.appendingPathComponent("src")
        let fm = FileManager.default
        try! fm.createDirectory(at: src.appendingPathComponent("한글 폴더"), withIntermediateDirectories: true)
        try! fm.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try! Data(TestData.text(300_000)).write(to: src.appendingPathComponent("text.txt"))
        try! Data(TestData.random(100_000)).write(to: src.appendingPathComponent("한글 폴더/문서.bin"))
        try! Data().write(to: src.appendingPathComponent("zero.txt"))
        try? fm.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "text.txt")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    var src: URL { dir.appendingPathComponent("src") }

    func snapshot(_ root: URL) -> [String: String] {
        var m: [String: String] = [:]
        let fm = FileManager.default
        for case let u as URL in fm.enumerator(at: root, includingPropertiesForKeys: nil)! {
            let rel = String(u.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1)).precomposedStringWithCanonicalMapping
            if let t = try? fm.destinationOfSymbolicLink(atPath: u.path) { m[rel] = "-> " + t; continue }
            var isDir: ObjCBool = false
            fm.fileExists(atPath: u.path, isDirectory: &isDir)
            m[rel] = isDir.boolValue ? "dir" : String(CRC32.checksum(Array(try! Data(contentsOf: u))), radix: 16)
        }
        return m
    }

    func roundTrip(_ format: OutputFormat, password: String? = nil, split: Int64 = 0) throws -> URL {
        var o = CompressOptions()
        o.format = format
        o.password = password
        o.splitSize = split
        let out = dir.appendingPathComponent("out." + format.fileExtension)
        let r = Compressor.create(at: out, from: [src], options: o, callbacks: JobCallbacks())
        XCTAssertTrue(r.ok, "\(r.errors)")
        var cb = JobCallbacks()
        cb.askPassword = { _, attempt in attempt == 0 ? password : nil }
        let archive = try Archive.open(out, passwordProvider: cb.askPassword)
        let dest = dir.appendingPathComponent("x-\(format.rawValue)")
        let e = Extractor.extract(archive, options: ExtractOptions(destination: dest), callbacks: cb)
        XCTAssertTrue(e.ok, "\(e.errors)")
        XCTAssertEqual(snapshot(dest.appendingPathComponent("src")), snapshot(src))
        XCTAssertTrue(Extractor.test(archive, callbacks: cb).ok)
        return out
    }

    func testRoundTrips() throws {
        _ = try roundTrip(.zip)
        _ = try roundTrip(.tar)
        _ = try roundTrip(.tgz)
        _ = try roundTrip(.tbz)
    }

    func testEncryptedZipIsReadableBy7Zip() throws {
        // UTF-8 password round trip (WinZip / Bandizip convention)
        _ = try roundTrip(.zip, password: "비밀 pw")
        // 7-Zip rejects non-ASCII ZIP passwords, so check interop with an ASCII one
        try FileManager.default.removeItem(at: dir.appendingPathComponent("x-zip"))
        let out = try roundTrip(.zip, password: "secret pw")
        try sevenZipTest(out, password: "secret pw")
    }

    func testZipCryptoAndSplit() throws {
        var o = CompressOptions()
        o.password = "secret"
        o.encryption = .zipCrypto
        o.splitSize = 128 * 1024
        let out = dir.appendingPathComponent("split.zip")
        let r = Compressor.create(at: out, from: [src], options: o, callbacks: JobCallbacks())
        XCTAssertTrue(r.ok, "\(r.errors)")
        XCTAssertGreaterThan(r.outputURLs.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("split.z01").path))
        let archive = try Archive.open(dir.appendingPathComponent("split.z01"))
        XCTAssertEqual(archive.volumes.count, r.outputURLs.count)
        var cb = JobCallbacks()
        cb.askPassword = { _, _ in "secret" }
        let dest = dir.appendingPathComponent("xs")
        XCTAssertTrue(Extractor.extract(archive, options: ExtractOptions(destination: dest), callbacks: cb).ok)
        XCTAssertEqual(snapshot(dest.appendingPathComponent("src")), snapshot(src))
        try sevenZipTest(out, password: "secret")
    }

    func testGzipSingleFile() throws {
        var o = CompressOptions()
        o.format = .gz
        let out = dir.appendingPathComponent("text.txt.gz")
        XCTAssertTrue(Compressor.create(at: out, from: [src.appendingPathComponent("text.txt")], options: o, callbacks: JobCallbacks()).ok)
        let a = try Archive.open(out)
        XCTAssertEqual(a.entries.map(\.path), ["text.txt"])
        XCTAssertFalse(Compressor.create(at: dir.appendingPathComponent("bad.gz"), from: [src], options: o, callbacks: JobCallbacks()).ok)
    }

    func testModify() throws {
        let out = try roundTrip(.zip)
        let extra = dir.appendingPathComponent("added.txt")
        try Data("new".utf8).write(to: extra)
        var archive = try Archive.open(out)
        let r = ArchiveEditor.modify(archive, adding: [extra], intoFolder: "src", removing: ["src/한글 폴더"], callbacks: JobCallbacks())
        XCTAssertTrue(r.ok, "\(r.errors)")
        archive = try Archive.open(out)
        let paths = Set(archive.entries.map(\.path))
        XCTAssertTrue(paths.contains("src/added.txt"))
        XCTAssertTrue(paths.contains("src/text.txt"))
        XCTAssertFalse(paths.contains { $0.hasPrefix("src/한글 폴더") })
        XCTAssertTrue(Extractor.test(archive, callbacks: JobCallbacks()).ok)
    }

    func testOverwritePoliciesAndSelection() throws {
        let out = try roundTrip(.zip)
        let archive = try Archive.open(out)
        let dest = dir.appendingPathComponent("ow")
        _ = Extractor.extract(archive, options: ExtractOptions(destination: dest), callbacks: JobCallbacks())
        let txt = dest.appendingPathComponent("src/text.txt")
        try Data("local".utf8).write(to: txt)

        var asks = 0
        var cb = JobCallbacks()
        cb.askOverwrite = { _, _ in asks += 1; return .skipAll }
        XCTAssertTrue(Extractor.extract(archive, options: ExtractOptions(destination: dest), callbacks: cb).ok)
        XCTAssertEqual(asks, 1)
        XCTAssertEqual(try Data(contentsOf: txt), Data("local".utf8))

        var o = ExtractOptions(destination: dest)
        o.overwrite = .rename
        XCTAssertTrue(Extractor.extract(archive, options: o, callbacks: JobCallbacks()).ok)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("src/text (2).txt").path))

        // extract one folder with its prefix stripped
        let folder = archive.entries.first { $0.path == "src/한글 폴더" }!
        var sel = ExtractOptions(destination: dir.appendingPathComponent("sel"))
        sel.entries = [folder]
        sel.stripPrefix = "src"
        XCTAssertTrue(Extractor.extract(archive, options: sel, callbacks: JobCallbacks()).ok)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("sel/한글 폴더/문서.bin").path))
    }

    func testZipSlipIsBlocked() throws {
        // Build a zip with hostile names using the raw writer.
        let out = dir.appendingPathComponent("evil.zip")
        let w = try ZipWriter(url: out)
        for name in ["../escape.txt", "ok.txt", "a/../../escape2.txt"] {
            // bypass normalisation on purpose by writing through addStream with a crafted path
            try w.addStream(path: name, size: 4, modified: Date(), open: { MemoryReadStream(Array("evil".utf8)) })
        }
        try w.finish()
        let archive = try Archive.open(out)
        let dest = dir.appendingPathComponent("inner/out")
        let r = Extractor.extract(archive, options: ExtractOptions(destination: dest), callbacks: JobCallbacks())
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("ok.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("inner/escape.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escape2.txt").path))
        XCTAssertEqual(r.warnings.count, 2)
    }

    func testSmartDestination() {
        var a = ArchiveEntry(index: 0, path: "top", isDirectory: true, size: 0, compressedSize: 0)
        var b = ArchiveEntry(index: 1, path: "top/f.txt", isDirectory: false, size: 1, compressedSize: 1)
        let base = URL(fileURLWithPath: "/out")
        XCTAssertEqual(PathSafety.smartDestination(archive: URL(fileURLWithPath: "/x/arc.zip"), entries: [a, b], base: base), base)
        a.path = "a.txt"; b.path = "b.txt"
        XCTAssertEqual(PathSafety.smartDestination(archive: URL(fileURLWithPath: "/x/arc.tar.gz"), entries: [a, b], base: base).path, "/out/arc")
    }

    func testOpenAllFixtures() throws {
        // every fixture archive opens through format detection
        let names = ["py_deflate.zip", "7z_lzma2.7z", "tree.tar.xz", "tree.tar.bz2", "gnu.tar", "text.txt.xz", "text.txt.bz2",
                     "text.txt.gz", "text.txt.lzma", "split.7z.003", "alz/normal.alz", "alz/split_store.a01", "egg/lzma_simple.egg"]
        for n in names {
            let a = try Archive.open(TestData.fixture(n))
            XCTAssertFalse(a.entries.isEmpty, n)
            XCTAssertTrue(Extractor.test(a, callbacks: JobCallbacks()).ok, n)
        }
    }

    private func sevenZipTest(_ url: URL, password: String) throws {
        let candidates = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz", "/usr/bin/7z"]
        guard let tool = LZMAEncoderTests.tool(candidates) else {
            throw XCTSkip("7-Zip not installed")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["t", "-p\(password)", url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "7-Zip rejected \(url.lastPathComponent)")
    }
}
