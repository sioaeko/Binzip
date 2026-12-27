import XCTest
@testable import BinzipEngine

/// Creating 7z, tar.xz and .xz archives: round trips through our readers and checks with 7-Zip.
final class SevenZipWriterTests: XCTestCase {
    var dir: URL!
    var src: URL { dir.appendingPathComponent("src") }
    let mtime = Date(timeIntervalSince1970: 1_600_000_000)

    override func setUp() {
        dir = TestData.tempDir()
        let fm = FileManager.default
        try! fm.createDirectory(at: src.appendingPathComponent("한글 폴더/깊은"), withIntermediateDirectories: true)
        try! fm.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try! Data(TestData.text(300_000)).write(to: src.appendingPathComponent("text.txt"))
        try! Data(TestData.random(100_000)).write(to: src.appendingPathComponent("한글 폴더/문서.bin"))
        try! Data(TestData.text(5000) + TestData.random(3000)).write(to: src.appendingPathComponent("한글 폴더/깊은/mixed.dat"))
        try! Data().write(to: src.appendingPathComponent("zero.txt"))
        try! Data("#!/bin/sh\necho hi\n".utf8).write(to: src.appendingPathComponent("run.sh"))
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: src.appendingPathComponent("run.sh").path)
        try! fm.setAttributes([.modificationDate: mtime], ofItemAtPath: src.appendingPathComponent("text.txt").path)
        try? fm.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "text.txt")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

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

    @discardableResult
    func roundTrip(_ name: String, configure: (inout CompressOptions) -> Void) throws -> (URL, Archive) {
        var o = CompressOptions()
        configure(&o)
        let out = dir.appendingPathComponent(name)
        let r = Compressor.create(at: out, from: [src], options: o, callbacks: JobCallbacks())
        XCTAssertTrue(r.ok, "\(name): \(r.errors)")
        var cb = JobCallbacks()
        let pw = o.password
        cb.askPassword = { _, attempt in attempt == 0 ? pw : nil }
        let first = r.outputURLs.first ?? out
        let archive = try Archive.open(first, passwordProvider: cb.askPassword)
        let dest = dir.appendingPathComponent("x-" + name)
        let e = Extractor.extract(archive, options: ExtractOptions(destination: dest), callbacks: cb)
        XCTAssertTrue(e.ok, "\(name): \(e.errors)")
        XCTAssertEqual(snapshot(dest.appendingPathComponent("src")), snapshot(src), name)
        XCTAssertTrue(Extractor.test(archive, callbacks: cb).ok, name)
        return (first, archive)
    }

    func testSevenZipSolid() throws {
        let (url, a) = try roundTrip("solid.7z") { $0.format = .sevenZip }
        XCTAssertEqual(a.formatName, "7Z")
        XCTAssertTrue(a.isSolid)
        let entries = Dictionary(uniqueKeysWithValues: a.entries.map { ($0.path, $0) })
        #if !os(Windows)
        XCTAssertEqual(entries["src/run.sh"]?.posixPermissions, 0o755)
        #endif
        XCTAssertEqual(entries["src/text.txt"]?.modified?.timeIntervalSince1970 ?? 0, mtime.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(entries["src/text.txt"]?.method, "LZMA2")
        XCTAssertEqual(entries["src/empty"]?.isDirectory, true)
        XCTAssertEqual(entries["src/zero.txt"]?.size, 0)
        #if os(Windows)
        // Creating symlinks requires an OS privilege; the fixture uses try?.
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: src.appendingPathComponent("link").path)) != nil {
            XCTAssertEqual(entries["src/link"]?.isSymlink, true)
        } else {
            XCTAssertNil(entries["src/link"])
        }
        #else
        XCTAssertEqual(entries["src/link"]?.isSymlink, true)
        #endif
        XCTAssertNotNil(entries["src/한글 폴더/깊은/mixed.dat"])
        try sevenZipCheck(url)
    }

    func testSevenZipNonSolidAndStore() throws {
        let (url, a) = try roundTrip("nonsolid.7z") { $0.format = .sevenZip; $0.solid = false; $0.level = 9 }
        XCTAssertFalse(a.isSolid)
        try sevenZipCheck(url)
        let (stored, s) = try roundTrip("store.7z") { $0.format = .sevenZip; $0.level = 0 }
        XCTAssertEqual(s.entries.first { $0.path == "src/text.txt" }?.method, "Copy")
        try sevenZipCheck(stored)
    }

    func testSevenZipEncrypted() throws {
        let (url, a) = try roundTrip("aes.7z") { $0.format = .sevenZip; $0.password = "비밀 pw" }
        XCTAssertTrue(a.isEncrypted)
        XCTAssertTrue(a.entries.first { $0.path == "src/text.txt" }?.isEncrypted ?? false)
        try sevenZipCheck(url, password: "비밀 pw")
        XCTAssertThrowsError(try SevenZipReader(source: FileSource(url: url)).openEntry(a.entries.first { $0.size > 0 }!, password: nil))
    }

    func testSevenZipEncryptedHeader() throws {
        let (url, _) = try roundTrip("aes-header.7z") {
            $0.format = .sevenZip; $0.password = "secret"; $0.encryptHeaders = true; $0.solid = false
        }
        let r = try SevenZipReader(source: FileSource(url: url), password: "secret")
        XCTAssertTrue(r.headerEncrypted)
        XCTAssertThrowsError(try SevenZipReader(source: FileSource(url: url))) { e in
            XCTAssertEqual((e as? ArchiveError)?.code, .passwordRequired)
        }
        XCTAssertThrowsError(try SevenZipReader(source: FileSource(url: url), password: "wrong"))
        // the file list must not be readable without the password
        let raw = try Data(contentsOf: url)
        XCTAssertNil(raw.range(of: Data("text.txt".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })))
        try sevenZipCheck(url, password: "secret")
    }

    func testSevenZipSplit() throws {
        let (url, a) = try roundTrip("split.7z") { $0.format = .sevenZip; $0.level = 0; $0.splitSize = 128 * 1024 }
        XCTAssertEqual(url.lastPathComponent, "split.7z.001")
        XCTAssertGreaterThan(a.volumes.count, 1)
        try sevenZipCheck(url)
    }

    func testTarXZAndXZ() throws {
        let (txz, a) = try roundTrip("out.tar.xz") { $0.format = .txz }
        XCTAssertEqual(a.formatName, "TAR.xz")
        try sevenZipCheck(txz)
        try pythonLZMACheck(txz)

        var o = CompressOptions()
        o.format = .xz
        let out = dir.appendingPathComponent("text.txt.xz")
        let file = src.appendingPathComponent("text.txt")
        XCTAssertTrue(Compressor.create(at: out, from: [file], options: o, callbacks: JobCallbacks()).ok)
        let x = try Archive.open(out)
        XCTAssertEqual(x.entries.map(\.path), ["text.txt"])
        XCTAssertEqual(try x.reader.openEntry(x.entries[0], password: nil).readAll(), try Array(Data(contentsOf: file)))
        XCTAssertFalse(Compressor.create(at: dir.appendingPathComponent("bad.xz"), from: [src], options: o, callbacks: JobCallbacks()).ok)
        try pythonLZMACheck(out, expected: try Array(Data(contentsOf: file)))
    }

    func testFormatNames() {
        XCTAssertEqual(OutputFormat(name: "7z"), .sevenZip)
        XCTAssertEqual(OutputFormat(name: "tar.xz"), .txz)
        XCTAssertEqual(OutputFormat(name: "XZ"), .xz)
        XCTAssertEqual(OutputFormat.forURL(URL(fileURLWithPath: "/a/b.tar.xz")), .txz)
        XCTAssertEqual(OutputFormat.forURL(URL(fileURLWithPath: "/a/b.txz")), .txz)
        XCTAssertEqual(OutputFormat.forURL(URL(fileURLWithPath: "/a/b.xz")), .xz)
        XCTAssertEqual(OutputFormat.forURL(URL(fileURLWithPath: "/a/b.7z")), .sevenZip)
        XCTAssertTrue(OutputFormat.sevenZip.supportsPassword)
        XCTAssertTrue(OutputFormat.xz.holdsSingleFile)
    }

    // MARK: external tools

    private func sevenZipCheck(_ url: URL, password: String? = nil) throws {
        guard let tool = LZMAEncoderTests.tool(["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz", "/usr/bin/7zz", "/usr/bin/7z"]) else {
            throw XCTSkip("7-Zip (7zz or 7z) not installed")
        }
        #if os(Windows)
        // Windows uses Unicode arguments; 7-Zip's console password prompt does not use stdin.
        let passwordArgs = password.map { ["-p" + $0] } ?? []
        let passwordInput: String? = nil
        #else
        // Darwin Foundation decomposes arguments (NFD), so preserve passwords through stdin.
        let passwordArgs: [String] = []
        let passwordInput = password
        #endif
        XCTAssertEqual(try LZMAEncoderTests.run(tool, ["t", url.path] + passwordArgs, input: passwordInput), 0, "7-Zip t rejected \(url.lastPathComponent)")
        // and its extraction must match the source tree
        let dest = dir.appendingPathComponent("7zz-" + url.lastPathComponent)
        XCTAssertEqual(try LZMAEncoderTests.run(tool, ["x", "-y", "-o" + dest.path, url.path] + passwordArgs, input: passwordInput), 0)
        if url.pathExtension == "xz" {
            let tar = dest.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            XCTAssertEqual(try LZMAEncoderTests.run(tool, ["x", "-y", "-o" + dest.path, tar.path]), 0)
            try FileManager.default.removeItem(at: tar)
        }
        XCTAssertEqual(snapshot(dest.appendingPathComponent("src")), snapshot(src), "7-Zip x \(url.lastPathComponent)")
    }

    private func pythonLZMACheck(_ url: URL, expected: [UInt8]? = nil) throws {
        guard let python = LZMAEncoderTests.tool(["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]) else {
            throw XCTSkip("python3 not installed")
        }
        let out = dir.appendingPathComponent(url.lastPathComponent + ".py")
        let script = "import lzma,sys; open(sys.argv[2],'wb').write(lzma.open(sys.argv[1]).read())"
        XCTAssertEqual(try LZMAEncoderTests.run(python, ["-I", "-c", script, url.path, out.path]), 0)
        if let e = expected { XCTAssertEqual(try Array(Data(contentsOf: out)), e) }
    }
}
