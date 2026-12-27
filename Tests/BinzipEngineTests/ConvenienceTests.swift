import XCTest
@testable import BinzipEngine

/// NFC archive names, saved passwords and skipping system files.
final class ConvenienceTests: XCTestCase {
    var dir: URL!

    override func setUp() { dir = TestData.tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func write(_ relative: String, _ text: String = "x") throws -> URL {
        let url = dir.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testArchiveNamesAreNFC() throws {
        // macOS keeps Hangul file names decomposed (NFD); other systems expect NFC.
        let nfd = "한글 문서.txt".decomposedStringWithCanonicalMapping
        let nfc = "한글 문서.txt".precomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(nfd.utf8), Array(nfc.utf8))
        let file = try write("in/" + nfd, "hello")
        XCTAssertEqual(Compressor.expand([file]).map(\.archivePath), [nfc])

        let out = dir.appendingPathComponent("names.zip")
        XCTAssertTrue(Compressor.create(at: out, from: [file], options: CompressOptions(), callbacks: JobCallbacks()).ok)
        let bytes = try Data(contentsOf: out)
        XCTAssertNotNil(bytes.range(of: Data(nfc.utf8)), "the ZIP stores the composed name")
        XCTAssertNil(bytes.range(of: Data(nfd.utf8)), "no decomposed name in the ZIP")
    }

    func testSystemFileNames() {
        for path in ["a/.DS_Store", "__MACOSX/b.txt", "a/__macosx/c", "a/._b.txt", "Thumbs.db", "x/desktop.ini", ".Spotlight-V100/x"] {
            XCTAssertTrue(SystemFiles.isSystemPath(path), path)
        }
        for path in ["a/b.txt", ".gitignore", "a._b.txt", "MACOSX/b", "thumbs.dbx"] {
            XCTAssertFalse(SystemFiles.isSystemPath(path), path)
        }
    }

    func testSystemFilesAreSkipped() throws {
        // ("._" files are left out of the sample folder: on some volumes macOS treats them as
        // metadata of their twin and hides them; testSystemFileNames covers the name rule.)
        let root = dir.appendingPathComponent("folder")
        for name in ["a.txt", ".DS_Store", "Thumbs.db", "__MACOSX/b.txt", "sub/desktop.ini", "sub/b.txt"] {
            _ = try write("folder/" + name)
        }
        var o = CompressOptions()
        o.skipSystemFiles = true
        let clean = dir.appendingPathComponent("clean.zip")
        XCTAssertTrue(Compressor.create(at: clean, from: [root], options: o, callbacks: JobCallbacks()).ok)
        let kept = try Archive.open(clean).entries.filter { !$0.isDirectory }.map(\.path).sorted()
        XCTAssertEqual(kept, ["folder/a.txt", "folder/sub/b.txt"])

        // An archive that has them (e.g. made by Finder) extracts without them on request.
        let full = dir.appendingPathComponent("full.zip")
        XCTAssertTrue(Compressor.create(at: full, from: [root], options: CompressOptions(), callbacks: JobCallbacks()).ok)
        let archive = try Archive.open(full)
        XCTAssertTrue(archive.entries.contains { $0.path == "folder/__MACOSX/b.txt" }, "\(archive.entries.map(\.path))")
        var x = ExtractOptions(destination: dir.appendingPathComponent("out"))
        x.skipSystemFiles = true
        XCTAssertTrue(Extractor.extract(archive, options: x, callbacks: JobCallbacks()).ok)
        let fm = FileManager.default
        let out = dir.appendingPathComponent("out/folder")
        XCTAssertTrue(fm.fileExists(atPath: out.appendingPathComponent("a.txt").path))
        XCTAssertTrue(fm.fileExists(atPath: out.appendingPathComponent("sub/b.txt").path))
        for junk in [".DS_Store", "Thumbs.db", "__MACOSX", "sub/desktop.ini"] {
            XCTAssertFalse(fm.fileExists(atPath: out.appendingPathComponent(junk).path), junk)
        }
    }

    func testChosenItemsAreKeptAndSmartFolderIgnoresLeftovers() throws {
        // Something the user picked is compressed even when it looks like system metadata.
        let picked = try write("pick/.DS_Store")
        XCTAssertEqual(Compressor.expand([picked], skipSystemFiles: true).map(\.archivePath), [".DS_Store"])

        // "a.txt" plus Finder's "._a.txt" and "__MACOSX" is still one item: no extra folder.
        let base = dir.appendingPathComponent("dest")
        let entries = ["a.txt", "._a.txt", "__MACOSX/._a.txt"].enumerated().map {
            ArchiveEntry(index: $0.offset, path: $0.element, isDirectory: false, size: 1, compressedSize: 1)
        }
        XCTAssertEqual(PathSafety.smartDestination(archive: dir.appendingPathComponent("x.zip"), entries: entries, base: base), base)
    }

    #if !os(Windows)
    func testModifyKeepsPermissions() throws {
        let file = try write("p/a.txt")
        let zip = dir.appendingPathComponent("private.zip")
        XCTAssertTrue(Compressor.create(at: zip, from: [file], options: CompressOptions(), callbacks: JobCallbacks()).ok)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
        XCTAssertTrue(ArchiveEditor.modify(try Archive.open(zip), adding: [try write("p/b.txt")], callbacks: JobCallbacks()).ok)
        let mode = try FileManager.default.attributesOfItem(atPath: zip.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(try Archive.open(zip).entries.count, 2)
    }
    #endif

    func testSavedPasswordsAreTriedBeforeAsking() throws {
        let file = try write("secret.txt", String(repeating: "secret ", count: 1000))
        var o = CompressOptions()
        o.password = "right"
        let zip = dir.appendingPathComponent("aes.zip")
        XCTAssertTrue(Compressor.create(at: zip, from: [file], options: o, callbacks: JobCallbacks()).ok)

        // A saved password opens it without asking.
        var asked: [Int] = []
        var cb = JobCallbacks()
        cb.savedPasswords = ["wrong", "right"]
        cb.askPassword = { _, attempt in asked.append(attempt); return nil }
        XCTAssertTrue(Extractor.test(try Archive.open(zip), callbacks: cb).ok)
        XCTAssertEqual(asked, [])

        // When none fits, the user is asked, and the saved ones did not count as attempts.
        cb.savedPasswords = ["no", "nope", "neither"]
        cb.askPassword = { _, attempt in asked.append(attempt); return "right" }
        XCTAssertTrue(Extractor.extract(try Archive.open(zip), options: ExtractOptions(destination: dir.appendingPathComponent("x")),
                                        callbacks: cb).ok)
        XCTAssertEqual(asked, [0])

        // Encrypted 7z headers open with a saved password, and modifying uses them too.
        o.format = .sevenZip
        o.encryptHeaders = true
        let sevenZip = dir.appendingPathComponent("names.7z")
        XCTAssertTrue(Compressor.create(at: sevenZip, from: [file], options: o, callbacks: JobCallbacks()).ok)
        XCTAssertThrowsError(try Archive.open(sevenZip))
        XCTAssertEqual(try Archive.open(sevenZip, savedPasswords: ["x", "right"]).entries.count, 1)

        let extra = try write("extra.txt")
        cb.savedPasswords = ["right"]
        cb.askPassword = { _, _ in XCTFail("should not ask"); return nil }
        XCTAssertTrue(ArchiveEditor.modify(try Archive.open(zip), adding: [extra], callbacks: cb).ok)
        XCTAssertEqual(try Archive.open(zip).entries.count, 2)
    }
}
