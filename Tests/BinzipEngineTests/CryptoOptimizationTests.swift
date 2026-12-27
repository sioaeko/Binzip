import XCTest
@testable import BinzipEngine

final class CryptoOptimizationTests: XCTestCase {
    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    func testSHA1PaddingBoundariesWithFragmentedUpdates() {
        // Independently generated with Python hashlib.sha1.
        let vectors: [(Int, String)] = [
            (55, "c4622048cfef59b72875839ee7ae1cbcf55e7658"),
            (56, "ddc12942656468475970fa4fa49161f52ed138e4"),
            (63, "7f8c3fa49f1297bd8b9feb964b6b419987f9f0d1"),
            (64, "a334b47180c61fd522f99905ec02c36f9e848211"),
            (65, "dd27d9eb923d39687e10872c3e8133ba2f0a68a1"),
            (119, "bea949473b1ec34747ce121c3293624b5d9d8f84"),
            (120, "bf05266acd3ec21592b4d42aaea97fa6f3e51926"),
            (127, "b2b4bfd7b2112a167b77a600cca227593523c406"),
            (128, "3b1953091899492377f686c266b81d84b5d40f70"),
            (129, "4fd6558b2a93925fb7129447e1d1fac8cff56287"),
        ]
        for (count, expected) in vectors {
            let input = (0..<count).map { UInt8(truncatingIfNeeded: $0 * 37 + 11) }
            for chunk in [1, 7, 63, 64, 65, 129] {
                var hash = SHA1()
                input.withUnsafeBytes { buffer in
                    for offset in stride(from: 0, to: count, by: chunk) {
                        hash.update(UnsafeRawBufferPointer(rebasing: buffer[offset..<min(count, offset + chunk)]))
                    }
                }
                XCTAssertEqual(hex(hash.finalize()), expected, "length \(count), chunk \(chunk)")
            }
        }
    }

    func testHMACSHA256LongKeyAndCopiedKeyedState() {
        // RFC 4231 test case 6, including independently updated copies of the key state.
        let keyed = HMAC<SHA256>(key: [UInt8](repeating: 0xaa, count: 131))
        let data = Array("Test Using Larger Than Block-Size Key - Hash Key First".utf8)
        var whole = keyed
        whole.update(data)
        var fragmented = keyed
        for byte in data { fragmented.update([byte]) }
        let expected = "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        XCTAssertEqual(hex(whole.finalize()), expected)
        XCTAssertEqual(hex(fragmented.finalize()), expected)
    }

    func testPBKDF2MultipleDigestBlocks() {
        // RFC 6070: the output spans two SHA-1 blocks and ends partway through one.
        XCTAssertEqual(hex(PBKDF2.deriveSHA1(
            password: Array("passwordPASSWORDpassword".utf8),
            salt: Array("saltSALTsaltSALTsaltSALTsaltSALTsalt".utf8),
            iterations: 4096, length: 25)),
            "3d2eec4fe41c849b80c8d83662c0e44a8b291a964cf2f07038")
    }

    func testCTRFragmentationAndCounterCarry() {
        let key = (0..<32).map { UInt8($0) }
        let aes = AES(key: key)
        let input = (0..<8_201).map { UInt8(truncatingIfNeeded: $0 * 37 + 11) }
        // Independent block-at-a-time reference, crossing the 8-bit counter carry.
        var expected = input
        for offset in stride(from: 0, to: input.count, by: 16) {
            let number = UInt64(offset / 16 + 1)
            var counter = [UInt8](repeating: 0, count: 16)
            for i in 0..<8 { counter[i] = UInt8(truncatingIfNeeded: number >> (i * 8)) }
            let stream = aes.encrypt(counter)
            for i in 0..<min(16, input.count - offset) { expected[offset + i] ^= stream[i] }
        }
        for chunk in [1, 7, 15, 16, 17, 255, 4097, input.count] {
            var specific = AESCTRLittleEndian(key: key)
            var generic = BlockCTRLittleEndian(aes.encryptBlock)
            // Begin at an unaligned address and preserve sentinels around the slice.
            var a = [UInt8(0x42)] + input + [0x84]
            var b = a
            a.withUnsafeMutableBufferPointer { buffer in
                specific.apply(buffer.baseAddress! + 1, 0)
                for offset in stride(from: 0, to: input.count, by: chunk) {
                    specific.apply(buffer.baseAddress! + 1 + offset, min(chunk, input.count - offset))
                }
            }
            b.withUnsafeMutableBufferPointer { buffer in
                generic.apply(buffer.baseAddress! + 1, 0)
                for offset in stride(from: 0, to: input.count, by: chunk) {
                    generic.apply(buffer.baseAddress! + 1 + offset, min(chunk, input.count - offset))
                }
            }
            XCTAssertEqual(a, [0x42] + expected + [0x84], "AES chunk \(chunk)")
            XCTAssertEqual(b, a, "generic chunk \(chunk)")
        }
    }
}
