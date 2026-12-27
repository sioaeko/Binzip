import XCTest
@testable import BinzipEngine

/// Reads files produced by independent tools (Python, bsdtar, 7-Zip).
final class InteropTests: XCTestCase {
    lazy var text = try! Array(Data(contentsOf: TestData.fixture("text.txt")))
    lazy var random = try! Array(Data(contentsOf: TestData.fixture("random.bin")))
    lazy var korean = try! Array(Data(contentsOf: TestData.fixture("korean.txt")))

    private func stream(_ name: String) throws -> ReadStream {
        try FileSource(url: TestData.fixture(name)).stream(from: 0)
    }

    func testBZip2() throws {
        XCTAssertEqual(try BZip2DecodeStream(stream("text.txt.bz2")).readAll(), text)
        XCTAssertEqual(try BZip2DecodeStream(stream("multi.txt.bz2")).readAll(), Array(text[0..<5000]))
    }

    func testGzip() throws {
        XCTAssertEqual(try GzipDecodeStream(stream("text.txt.gz")).readAll(), text)
        XCTAssertEqual(try GzipDecodeStream(stream("multi.txt.gz")).readAll(), Array(text[0..<5000]))
    }

    func testXZ() throws {
        for name in ["text.txt.xz", "crc32.txt.xz", "sha256.txt.xz"] {
            XCTAssertEqual(try XZDecodeStream(stream(name)).readAll(), text, name)
        }
        XCTAssertEqual(try XZDecodeStream(stream("multi.txt.xz")).readAll(), Array(text[0..<9000]))
        let x86 = try Array(Data(contentsOf: TestData.fixture("x86.bin")))
        XCTAssertEqual(try XZDecodeStream(stream("x86.bin.xz")).readAll(), x86)
        XCTAssertEqual(try XZDecodeStream(stream("delta.bin.xz")).readAll(), random)
    }

    func testLZMAAlone() throws {
        XCTAssertEqual(try LZMAAlone.open(stream("text.txt.lzma")).readAll(), text)
    }

    // MARK: archives

    func checkTree(_ reader: ArchiveFormatReader, password: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let paths = Set(reader.entries.map { $0.path })
        XCTAssertTrue(paths.contains("tree/text.txt"), "\(paths)", file: file, line: line)
        func content(_ p: String) throws -> [UInt8] {
            guard let e = reader.entries.first(where: { $0.path == p }) else {
                XCTFail("missing \(p) in \(paths.sorted())", file: file, line: line)
                return []
            }
            return try reader.openEntry(e, password: password).readAll()
        }
        XCTAssertEqual(try content("tree/text.txt"), text, file: file, line: line)
        XCTAssertEqual(try content("tree/sub/random.bin"), random, file: file, line: line)
        XCTAssertEqual(try content("tree/sub/깊은 폴더/한글.txt"), korean, file: file, line: line)
        XCTAssertEqual(try content("tree/zero.txt"), [], file: file, line: line)
    }

    func testZipFromPython() throws {
        for name in ["py_deflate.zip", "py_stored.zip", "py_bzip2.zip", "py_lzma.zip"] {
            let r = try ZipReader(source: FileSource(url: TestData.fixture(name)))
            try checkTree(r)
            XCTAssertTrue(r.entries.contains { $0.path == "tree/empty" && $0.isDirectory }, name)
        }
    }

    func testZipFrom7Zip() throws {
        try checkTree(ZipReader(source: FileSource(url: TestData.fixture("7z_zip_deflate64.zip"))))
        let aes = try ZipReader(source: FileSource(url: TestData.fixture("7z_zip_aes.zip")))
        try checkTree(aes, password: "secret")
    }

    func testZipEncryptedByBsdtar() throws {
        let zc = try ZipReader(source: FileSource(url: TestData.fixture("zipcrypto.zip")))
        try checkTree(zc, password: "secret")
        let e = zc.entries.first { $0.path == "tree/text.txt" }!
        XCTAssertThrowsError(try zc.openEntry(e, password: nil)) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try zc.openEntry(e, password: "wrong").readAll())

        let aes = try ZipReader(source: FileSource(url: TestData.fixture("aes256.zip")))
        try checkTree(aes, password: "비밀번호")
        XCTAssertThrowsError(try aes.openEntry(aes.entries.first { $0.path == "tree/text.txt" }!, password: "nope")) {
            XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword)
        }
    }

    func testLegacyCP949Zip() throws {
        let r = try ZipReader(source: FileSource(url: TestData.fixture("cp949.zip")))
        XCTAssertEqual(r.codePage, 949)
        try checkTree(r)
    }

    func testTar() throws {
        for name in ["ustar.tar", "gnu.tar", "pax.tar"] {
            let src = try FileSource(url: TestData.fixture(name))
            let r = try TarReader(source: src, compression: nil, opener: { src.stream(from: 0) })
            try checkTree(r)
            if name != "ustar.tar" {
                XCTAssertTrue(r.entries.contains { $0.path.hasSuffix("/file.txt") && $0.path.count > 100 }, name)
            }
        }
    }

    func testCompressedTar() throws {
        let cases: [(String, String, (ReadStream) throws -> ReadStream)] = [
            ("tree.tar.gz", "gz", { try GzipDecodeStream($0) }),
            ("tree.tar.bz2", "bz2", { BZip2DecodeStream($0) }),
            ("tree.tar.xz", "xz", { try XZDecodeStream($0) }),
        ]
        for (name, comp, make) in cases {
            let src = try FileSource(url: TestData.fixture(name))
            let r = try TarReader(source: src, compression: comp, opener: { try make(src.stream(from: 0)) })
            try checkTree(r)
        }
    }
}
