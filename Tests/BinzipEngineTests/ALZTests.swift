import XCTest
@testable import BinzipEngine

final class ALZTests: XCTestCase {
    private func open(_ name: String) throws -> ALZReader {
        try ALZReader(source: ALZReader.volumeSource(for: TestData.fixture("alz/\(name)")))
    }

    /// Reads every entry; CRC32 and size are verified by the entry stream itself.
    private func readAll(_ r: ALZReader, password: String? = nil) throws -> [String: Int] {
        var out: [String: Int] = [:]
        for e in r.entries where !e.isDirectory {
            out[e.path] = try r.openEntry(e, password: password).readAll().count
        }
        return out
    }

    func testDeflate() throws {
        XCTAssertEqual(try readAll(open("deflate_pure.alz")), ["text.txt": 9000])
        let r = try open("deflate_empty.alz")
        XCTAssertEqual(try readAll(r), ["empty.txt": 0, "precompressed.gz": 95, "prog.sys": 2060, "random.bin": 4096, "text.txt": 3150])
    }

    func testBZip2Variant() throws {
        XCTAssertEqual(try readAll(open("bzip2.alz")), ["a.txt": 2340, "b.txt": 2160])
        XCTAssertEqual(try readAll(open("bzip2_dlz.alz")), ["text.txt": 3600])
    }

    func testDirectoriesAndKoreanNames() throws {
        let tree = try open("dir_tree.alz")
        XCTAssertTrue(tree.entries.contains { $0.path == "work/tree/empty_folder" && $0.isDirectory })
        _ = try readAll(tree)
        let r = try open("normal.alz")
        XCTAssertEqual(r.codePage, 949)
        XCTAssertTrue(r.entries.contains { $0.path == "한글파일.txt" }, "\(r.entries.map(\.path))")
        let sizes = try readAll(r)
        XCTAssertEqual(sizes["large.txt"], 131_364)
        _ = try readAll(open("low.alz"))
    }

    func testEncrypted() throws {
        let r = try open("enc_deflate.alz")
        XCTAssertTrue(r.isEncrypted)
        XCTAssertThrowsError(try readAll(r)) { XCTAssertEqual(($0 as? ArchiveError)?.code, .passwordRequired) }
        XCTAssertThrowsError(try readAll(r, password: "wrong")) { XCTAssertEqual(($0 as? ArchiveError)?.code, .wrongPassword) }
        XCTAssertEqual(try readAll(r, password: "test1234"), ["a.txt": 3150, "b.bin": 512])
        XCTAssertEqual(try readAll(open("enc_store.alz"), password: "test1234"), ["text.txt": 3600])
    }

    func testSplitVolumes() throws {
        let r = try open("split_store.alz")
        let sizes = try readAll(r)
        XCTAssertEqual(sizes.count, r.entries.filter { !$0.isDirectory }.count)
        XCTAssertEqual(sizes["part0.bin"], 40000)
        XCTAssertEqual(sizes["part3.bin"], 40000)
    }
}
