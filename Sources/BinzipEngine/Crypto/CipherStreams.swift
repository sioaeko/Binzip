// SPDX-License-Identifier: MIT
// BinzipEngine - archive encryption schemes as streams:
//  * PKWARE traditional encryption ("ZipCrypto"), used by ZIP and ALZ
//  * WinZip AES (AE-1/AE-2): PBKDF2-HMAC-SHA1 + AES-CTR + HMAC-SHA1-80, used by ZIP and EGG
//  * AES-CBC, used by 7z

import Foundation

// MARK: - ZipCrypto

struct ZipCryptoKeys {
    var k0: UInt32 = 0x1234_5678
    var k1: UInt32 = 0x2345_6789
    var k2: UInt32 = 0x3456_7890

    init(password: [UInt8]) {
        for b in password { update(b) }
    }

    @inline(__always)
    mutating func update(_ b: UInt8) {
        k0 = CRC32.step(k0, b)
        k1 = (k1 &+ (k0 & 0xFF)) &* 134_775_813 &+ 1
        k2 = CRC32.step(k2, UInt8(k1 >> 24))
    }

    @inline(__always)
    var streamByte: UInt8 {
        let t = UInt16(truncatingIfNeeded: k2 | 2)
        return UInt8(truncatingIfNeeded: (UInt32(t) &* UInt32(t ^ 1)) >> 8)
    }

    @inline(__always)
    mutating func decrypt(_ c: UInt8) -> UInt8 {
        let p = c ^ streamByte
        update(p)
        return p
    }

    @inline(__always)
    mutating func encrypt(_ p: UInt8) -> UInt8 {
        let c = p ^ streamByte
        update(p)
        return c
    }
}

/// Decrypts ZipCrypto data. `check` holds the expected last header byte(s): the high byte of
/// the CRC (or of the DOS time when the size is in a data descriptor).
public final class ZipCryptoDecryptStream: ReadStream {
    private let base: ReadStream
    private var keys: ZipCryptoKeys

    /// Throws `.wrongPassword` if the header check fails.
    public init(_ base: ReadStream, password: [UInt8], check: [UInt8]) throws {
        self.base = base
        keys = ZipCryptoKeys(password: password)
        let header = try base.readExactly(12)
        var plain: [UInt8] = []
        for b in header { plain.append(keys.decrypt(b)) }
        if !check.isEmpty {
            let tail = Array(plain.suffix(check.count))
            if tail != check {
                // Many tools only guarantee the last byte; accept a single byte match.
                if !(check.count == 2 && plain[11] == check[1]) {
                    throw ArchiveError(.wrongPassword)
                }
            }
        }
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = try base.read(into: buffer)
        if n > 0 {
            let p = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<n { p[i] = keys.decrypt(p[i]) }
        }
        return n
    }
}

/// Encrypts with ZipCrypto. Writes the 12 byte header on creation.
public final class ZipCryptoEncryptStream: WriteStream {
    private let base: WriteStream
    private var keys: ZipCryptoKeys
    private var scratch = [UInt8](repeating: 0, count: 64 * 1024)

    public init(_ base: WriteStream, password: [UInt8], checkByte: UInt8) throws {
        self.base = base
        keys = ZipCryptoKeys(password: password)
        var header = (0..<11).map { _ in UInt8.random(in: 0...255) }
        header.append(checkByte)
        var enc: [UInt8] = []
        for b in header { enc.append(keys.encrypt(b)) }
        try base.write(enc)
    }

    public func write(_ buffer: UnsafeRawBufferPointer) throws {
        var off = 0
        while off < buffer.count {
            let n = min(scratch.count, buffer.count - off)
            for i in 0..<n { scratch[i] = keys.encrypt(buffer[off + i]) }
            try scratch.withUnsafeBytes { try base.write(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            off += n
        }
    }
}

// MARK: - WinZip AES (AE-x)

public enum WinZipAES {
    public static func saltLength(strength: Int) -> Int { [0, 8, 12, 16][strength] }
    public static func keyLength(strength: Int) -> Int { [0, 16, 24, 32][strength] }

    /// Returns (encryption key, mac key, 2-byte verifier).
    static func deriveKeys(password: [UInt8], salt: [UInt8], keyLength: Int) -> ([UInt8], [UInt8], [UInt8]) {
        let material = PBKDF2.deriveSHA1(password: password, salt: salt, iterations: 1000, length: keyLength * 2 + 2)
        return (Array(material[0..<keyLength]), Array(material[keyLength..<keyLength * 2]),
                Array(material[(keyLength * 2)...]))
    }
}

/// AES in counter mode with a little-endian block counter starting at 1 (WinZip style).
struct AESCTRLittleEndian {
    private let aes: AES
    private var counter = [UInt8](repeating: 0, count: 16)
    private var keystream = [UInt8](repeating: 0, count: 16)
    private var used = 16

    init(key: [UInt8]) { aes = AES(key: key) }

    mutating func apply(_ p: UnsafeMutablePointer<UInt8>, _ n: Int) {
        // Pin both arrays once per call and consume each keystream block as a chunk.
        // This also preserves unused bytes when callers split a block across writes.
        let encryptBlock = aes.encryptBlock
        var position = used
        counter.withUnsafeMutableBufferPointer { c in
            keystream.withUnsafeMutableBufferPointer { stream in
                var offset = 0
                while offset < n {
                    if position == 16 {
                        for k in 0..<16 {
                            c[k] &+= 1
                            if c[k] != 0 { break }
                        }
                        encryptBlock(c.baseAddress!, stream.baseAddress!)
                        position = 0
                    }
                    let count = min(16 - position, n - offset)
                    for i in 0..<count { p[offset + i] ^= stream[position + i] }
                    offset += count
                    position += count
                }
            }
        }
        used = position
    }
}

/// Counter mode with a little-endian counter starting at 1, for any 128-bit block cipher (EGG LEA).
struct BlockCTRLittleEndian {
    private let encrypt: (UnsafePointer<UInt8>, UnsafeMutablePointer<UInt8>) -> Void
    private var counter = [UInt8](repeating: 0, count: 16)
    private var keystream = [UInt8](repeating: 0, count: 16)
    private var used = 16

    init(_ encrypt: @escaping (UnsafePointer<UInt8>, UnsafeMutablePointer<UInt8>) -> Void) { self.encrypt = encrypt }

    mutating func apply(_ p: UnsafeMutablePointer<UInt8>, _ n: Int) {
        // Pin both arrays once per call and consume each keystream block as a chunk.
        // This also preserves unused bytes when callers split a block across writes.
        let encryptBlock = encrypt
        var position = used
        counter.withUnsafeMutableBufferPointer { c in
            keystream.withUnsafeMutableBufferPointer { stream in
                var offset = 0
                while offset < n {
                    if position == 16 {
                        for k in 0..<16 {
                            c[k] &+= 1
                            if c[k] != 0 { break }
                        }
                        encryptBlock(c.baseAddress!, stream.baseAddress!)
                        position = 0
                    }
                    let count = min(16 - position, n - offset)
                    for i in 0..<count { p[offset + i] ^= stream[position + i] }
                    offset += count
                    position += count
                }
            }
        }
        used = position
    }
}

/// Reads a WinZip AES encrypted entry: salt, verifier, ciphertext, 10 byte auth code.
/// `base` must be limited to the entry's compressed size.
public final class WinZipAESDecryptStream: ReadStream {
    private let base: ReadStream
    private var ctr: AESCTRLittleEndian
    private var mac: HMAC<SHA1>
    private var remaining: Int64
    private let verifyMAC: Bool

    public init(_ base: ReadStream, password: [UInt8], strength: Int, totalSize: Int64, verifyMAC: Bool = true) throws {
        guard (1...3).contains(strength) else { throw ArchiveError(.unsupportedEncryption, "AES strength \(strength)") }
        self.base = base
        let saltLen = WinZipAES.saltLength(strength: strength)
        let salt = try base.readExactly(saltLen)
        let verifier = try base.readExactly(2)
        let (key, macKey, check) = WinZipAES.deriveKeys(password: password, salt: salt, keyLength: WinZipAES.keyLength(strength: strength))
        if check != verifier { throw ArchiveError(.wrongPassword) }
        ctr = AESCTRLittleEndian(key: key)
        mac = HMAC<SHA1>(key: macKey)
        remaining = totalSize - Int64(saltLen) - 2 - 10
        self.verifyMAC = verifyMAC
        if remaining < 0 { throw ArchiveError.corrupt("AES entry too small") }
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if remaining <= 0 {
            if remaining == 0 {
                remaining = -1
                let code = try base.readExactly(10)
                if verifyMAC {
                    let expected = Array(mac.finalize().prefix(10))
                    if code != expected { throw ArchiveError(.crcMismatch, "AES authentication failed") }
                }
            }
            return 0
        }
        let want = Int(min(Int64(buffer.count), remaining))
        let n = try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<want]))
        if n == 0 { throw ArchiveError(.truncated) }
        mac.update(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
        ctr.apply(buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), n)
        remaining -= Int64(n)
        if remaining == 0 { _ = try read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[n..<n])) }
        return n
    }
}

/// Writes a WinZip AES encrypted entry. Call `finish()` to append the auth code.
public final class WinZipAESEncryptStream: WriteStream {
    private let base: WriteStream
    private var ctr: AESCTRLittleEndian
    private var mac: HMAC<SHA1>
    private var scratch = [UInt8](repeating: 0, count: 64 * 1024)

    public init(_ base: WriteStream, password: [UInt8], strength: Int = 3) throws {
        self.base = base
        let salt = (0..<WinZipAES.saltLength(strength: strength)).map { _ in UInt8.random(in: 0...255) }
        let (key, macKey, check) = WinZipAES.deriveKeys(password: password, salt: salt, keyLength: WinZipAES.keyLength(strength: strength))
        ctr = AESCTRLittleEndian(key: key)
        mac = HMAC<SHA1>(key: macKey)
        try base.write(salt)
        try base.write(check)
    }

    public func write(_ buffer: UnsafeRawBufferPointer) throws {
        var off = 0
        while off < buffer.count {
            let n = min(scratch.count, buffer.count - off)
            try scratch.withUnsafeMutableBytes { s in
                s.baseAddress!.copyMemory(from: buffer.baseAddress! + off, byteCount: n)
                ctr.apply(s.baseAddress!.assumingMemoryBound(to: UInt8.self), n)
                let chunk = UnsafeRawBufferPointer(rebasing: s[0..<n])
                mac.update(chunk)
                try base.write(chunk)
            }
            off += n
        }
    }

    public func finish() throws {
        try base.write(Array(mac.finalize().prefix(10)))
    }
}

// MARK: - AES-CBC (7z)

public final class AESCBCDecryptStream: ReadStream {
    private let base: ReadStream
    private let aes: AES
    private var iv: [UInt8]
    private var out: [UInt8] = []
    private var outPos = 0
    private var inBuf = [UInt8](repeating: 0, count: 64 * 1024)
    private var eof = false

    public init(_ base: ReadStream, key: [UInt8], iv: [UInt8]) {
        self.base = base
        aes = AES(key: key)
        self.iv = iv + [UInt8](repeating: 0, count: max(0, 16 - iv.count))
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while outPos >= out.count {
            if eof { return 0 }
            // read a multiple of 16 bytes
            var got = 0
            while got < inBuf.count {
                let n = try inBuf.withUnsafeMutableBytes { try base.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[got...])) }
                if n == 0 { eof = true; break }
                got += n
                if got % 16 == 0 && got >= 4096 { break }
            }
            let usable = got - got % 16
            out = [UInt8](repeating: 0, count: usable)
            outPos = 0
            var block = [UInt8](repeating: 0, count: 16)
            for off in stride(from: 0, to: usable, by: 16) {
                inBuf.withUnsafeBufferPointer { src in
                    block.withUnsafeMutableBufferPointer { aes.decryptBlock(src.baseAddress! + off, $0.baseAddress!) }
                }
                for k in 0..<16 {
                    out[off + k] = block[k] ^ iv[k]
                    iv[k] = inBuf[off + k]
                }
            }
            if usable == 0 && eof { return 0 }
        }
        let n = min(buffer.count, out.count - outPos)
        out.withUnsafeBytes { buffer.baseAddress!.copyMemory(from: $0.baseAddress! + outPos, byteCount: n) }
        outPos += n
        return n
    }
}
