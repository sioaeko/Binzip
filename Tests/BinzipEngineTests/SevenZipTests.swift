import XCTest
@testable import BinzipEngine

final class SevenZipTests: XCTestCase {
    #if canImport(ObjectiveC)
    private let helper = InteropTests()
    #else
    // swift-corelibs-xctest requires the designated initializer.
    private let helper = InteropTests(name: "archive fixtures", testClosure: { _ in })
    #endif

    private func reader(_ name: String, password: String? = nil) throws -> SevenZipReader {
        try SevenZipReader(source: FileSource(url: TestData.fixture(name)), password: password)
    }

    func testMethods() throws {
        for name in ["7z_lzma2.7z", "7z_lzma.7z", "7z_bzip2.7z", "7z_deflate.7z", "7z_copy.7z", "7z_nonsolid.7z", "7z_bcj.7z"] {
            let r = try reader(name)
            try helper.checkTree(r)
            XCTAssertTrue(r.entries.contains { $0.path == "tree/empty" && $0.isDirectory }, name)
        }
        XCTAssertTrue(try reader("7z_lzma2.7z").isSolid)
        XCTAssertFalse(try reader("7z_nonsolid.7z").isSolid)
    }

    func testBCJ2() throws {
        let r = try reader("7z_bcj2.7z")
        let x86 = try Array(Data(contentsOf: TestData.fixture("x86.bin")))
        XCTAssertEqual(try r.openEntry(r.entries[0], password: nil).readAll(), x86)
    }

    func testEncrypted() throws {
        let r = try reader("7z_aes.7z")
        XCTAssertTrue(r.isEncrypted)
        let e = r.entries.first { $0.path == "tree/text.txt" }!
        XCTAssertThrowsError(try r.openEntry(e, password: nil)) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try r.openEntry(e, password: "wrong").readAll()) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
        try helper.checkTree(r, password: "secret")
    }

    func testEncryptedHeader() throws {
        XCTAssertThrowsError(try reader("7z_aes_header.7z")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try reader("7z_aes_header.7z", password: "bad")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
        let r = try reader("7z_aes_header.7z", password: "secret")
        XCTAssertTrue(r.headerEncrypted)
        try helper.checkTree(r, password: "secret")
    }

    func testSplitVolumes() throws {
        let parts = try (1...6).map { try FileSource(url: TestData.fixture(String(format: "split.7z.%03d", $0))) }
        let r = try SevenZipReader(source: MultiFileSource(parts: parts))
        try helper.checkTree(r)
    }

    func testRandomAccessOrder() throws {
        // reading entries out of order in a solid archive must still work
        let r = try reader("7z_lzma2.7z")
        let files = r.entries.filter { !$0.isDirectory }
        for e in files.reversed() { _ = try r.openEntry(e, password: nil).readAll() }
    }
}

final class PPMdTests: XCTestCase {
    func testPPMd7z() throws {
        for name in ["ppmd.7z", "ppmd_small.7z", "ppmd_o2.7z"] {
            let a = try Archive.open(TestData.fixture(name))
            XCTAssertTrue(a.entries.contains { $0.method.contains("PPMd") }, name)
            let r = Extractor.test(a, callbacks: JobCallbacks())
            XCTAssertTrue(r.ok, "\(name): \(r.errors)")
            XCTAssertEqual(r.processedFiles, 4, name)
        }
    }
}
