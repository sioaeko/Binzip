import XCTest
@testable import BinzipEngine

private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
private func unhex(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}

final class CryptoTests: XCTestCase {
    func testSHA1() {
        XCTAssertEqual(hex(SHA1.hash(Array("abc".utf8))), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(hex(SHA1.hash([])), "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        XCTAssertEqual(hex(SHA1.hash(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))),
                       "84983e441c3bd26ebaae4aa1f95129e5e54670f1")
        XCTAssertEqual(hex(SHA1.hash([UInt8](repeating: 0x61, count: 1_000_000))), "34aa973cd4c4daa4f61eeb2bdbad27316534016f")
    }

    func testSHA256() {
        XCTAssertEqual(hex(SHA256.hash(Array("abc".utf8))), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(hex(SHA256.hash([])), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testHMACAndPBKDF2() {
        // RFC 2202 test case 2
        XCTAssertEqual(hex(HMAC<SHA1>.mac(key: Array("Jefe".utf8), data: Array("what do ya want for nothing?".utf8))),
                       "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79")
        // RFC 6070
        XCTAssertEqual(hex(PBKDF2.deriveSHA1(password: Array("password".utf8), salt: Array("salt".utf8), iterations: 2, length: 20)),
                       "ea6c014dc72d6f8ccd1ed92ace1d41f0d8de8957")
        XCTAssertEqual(hex(PBKDF2.deriveSHA1(password: Array("password".utf8), salt: Array("salt".utf8), iterations: 4096, length: 20)),
                       "4b007901b765489abead49d926f721d065a429c1")
    }

    func testAES() {
        // FIPS-197 appendix C
        let pt = unhex("00112233445566778899aabbccddeeff")
        let k128 = AES(key: unhex("000102030405060708090a0b0c0d0e0f"))
        XCTAssertEqual(hex(k128.encrypt(pt)), "69c4e0d86a7b0430d8cdb78070b4c55a")
        XCTAssertEqual(k128.decrypt(k128.encrypt(pt)), pt)
        let k192 = AES(key: unhex("000102030405060708090a0b0c0d0e0f1011121314151617"))
        XCTAssertEqual(hex(k192.encrypt(pt)), "dda97ca4864cdfe06eaf70a0ec0d7191")
        XCTAssertEqual(k192.decrypt(k192.encrypt(pt)), pt)
        let k256 = AES(key: unhex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"))
        XCTAssertEqual(hex(k256.encrypt(pt)), "8ea2b7ca516745bfeafc49904b496089")
        XCTAssertEqual(k256.decrypt(k256.encrypt(pt)), pt)
    }

    func testZipCryptoRoundTrip() throws {
        let data = TestData.text(50_000)
        let sink = MemoryWriteStream()
        let enc = try ZipCryptoEncryptStream(sink, password: Array("pw".utf8), checkByte: 0xAB)
        try enc.write(data)
        let dec = try ZipCryptoDecryptStream(MemoryReadStream(sink.data), password: Array("pw".utf8), check: [0xAB])
        XCTAssertEqual(try dec.readAll(), data)
        XCTAssertThrowsError(try ZipCryptoDecryptStream(MemoryReadStream(sink.data), password: Array("nope".utf8), check: [0xAB]))
    }

    func testWinZipAESRoundTrip() throws {
        let data = TestData.random(70_001)
        for strength in 1...3 {
            let sink = MemoryWriteStream()
            let enc = try WinZipAESEncryptStream(sink, password: Array("비밀".utf8), strength: strength)
            try enc.write(data)
            try enc.finish()
            let total = Int64(sink.data.count)
            let dec = try WinZipAESDecryptStream(MemoryReadStream(sink.data), password: Array("비밀".utf8), strength: strength, totalSize: total)
            XCTAssertEqual(try dec.readAll(), data)
            var tampered = sink.data
            tampered[30] ^= 1
            let bad = try WinZipAESDecryptStream(MemoryReadStream(tampered), password: Array("비밀".utf8), strength: strength, totalSize: total)
            XCTAssertThrowsError(try bad.readAll())
        }
    }
}

final class LEATests: XCTestCase {
    private func unhex(_ s: String) -> [UInt8] {
        stride(from: 0, to: s.count, by: 2).map { UInt8(s.dropFirst($0).prefix(2), radix: 16)! }
    }

    /// Test vectors from the LEA specification (KS X 3246).
    func testVectors() {
        let pt = unhex("101112131415161718191a1b1c1d1e1f")
        XCTAssertEqual(LEA(key: unhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0")).encrypt(pt), unhex("9fc84e3528c6c6185532c7a704648bfd"))
        XCTAssertEqual(LEA(key: unhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0f0e1d2c3b4a59687")).encrypt(unhex("202122232425262728292a2b2c2d2e2f")),
                       unhex("6fb95e325aad1b878cdcf5357674c6f2"))
        XCTAssertEqual(LEA(key: unhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0f0e1d2c3b4a5968778695a4b3c2d1e0f")).encrypt(unhex("303132333435363738393a3b3c3d3e3f")),
                       unhex("d651aff647b189c13a8900ca27f9e197"))
    }
}
