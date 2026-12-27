import XCTest
@testable import BinzipEngine

final class EGGTests: XCTestCase {
    private func open(_ name: String) throws -> EGGReader {
        try EGGReader(source: EGGReader.volumeSource(for: TestData.fixture("egg/\(name)")))
    }

    private func contents(_ r: EGGReader, password: String? = nil) throws -> [String: [UInt8]] {
        var out: [String: [UInt8]] = [:]
        for e in r.entries where !e.isDirectory { out[e.path] = try r.openEntry(e, password: password).readAll() }
        return out
    }

    func testBasic() throws {
        let posix = try contents(open("posix_small.egg"))
        XCTAssertEqual(posix.keys.sorted(), ["posix.txt"])
        XCTAssertEqual(posix["posix.txt"]?.count, 17)
        let dirs = try open("directories.egg")
        XCTAssertEqual(dirs.entries.map(\.path), ["dir1/dir2/dir3/test.txt"])
        _ = try contents(dirs)
        _ = try contents(open("extattr.egg"))
        _ = try contents(open("lorem_short_readonlyhidden.egg"))
    }

    func testLZMA() throws {
        let c = try contents(open("lzma_simple.egg"))
        XCTAssertEqual(c["test.txt"]?.count, 15)
        XCTAssertEqual(c["lorem_ipsum.txt"]?.count, 34446)
    }

    func testKoreanLocaleName() throws {
        let r = try open("small_kor.egg")
        XCTAssertEqual(r.entries.count, 1)
        XCTAssertFalse(r.entries[0].path.contains("\u{FFFD}"))
        print("small_kor name:", r.entries[0].path)
        _ = try contents(r)
    }

    func testComments() throws {
        let r = try open("globalcomment.egg")
        XCTAssertEqual(r.comment, "Global comment")
        let z = try open("lorem_long_zipEnc.egg")
        XCTAssertEqual(z.entries[0].comment, "This file is encrypted using ZIP.")
    }

    func testEncryption() throws {
        for name in ["lorem_long_zipEnc.egg", "lorem_long_aes128.egg", "lorem_long_aes256.egg", "globalencrypt.egg"] {
            let r = try open(name)
            XCTAssertTrue(r.isEncrypted, name)
            XCTAssertThrowsError(try contents(r), name) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
            XCTAssertThrowsError(try contents(r, password: "nope"), name) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
            let c = try contents(r, password: "password12345!")
            XCTAssertFalse(c.isEmpty, name)
        }
    }

    func testLEAEncryption() throws {
        for name in ["lorem_long_store_lea128.egg", "lorem_long_store_lea256.egg"] {
            let r = try open(name)
            XCTAssertTrue(r.entries[0].method.contains("LEA"), name)
            XCTAssertThrowsError(try contents(r, password: "nope"), name) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
            XCTAssertEqual(try contents(r, password: "password12345!")["lorem_ipsum_long.txt"]?.count, 15238, name)
        }
    }

    func testUnsupportedMethodsReportClearly() throws {
        let azo = try open("azoshort_txt.egg")
        XCTAssertThrowsError(try contents(azo)) { XCTAssertEqual(($0 as? ArchiveError)?.code, .unsupportedMethod) }
    }
}
