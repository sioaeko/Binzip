// SPDX-License-Identifier: MIT
// BinzipEngine - archive encryption schemes as streams:
//  * PKWARE traditional encryption ("ZipCrypto"), used by ZIP and ALZ
//  * WinZip AES (AE-1/AE-2): PBKDF2-HMAC-SHA1 + AES-CTR + HMAC-SHA1-80, used by ZIP and EGG
//  * AES-CBC, used by 7z and RAR
// AES, SHA and PBKDF2 come from the platform (CNG, hardware accelerated).

using System.Security.Cryptography;

namespace Binzip.Engine;

// MARK: - ZipCrypto

internal struct ZipCryptoKeys
{
    uint _k0, _k1, _k2;

    public ZipCryptoKeys(ReadOnlySpan<byte> password)
    {
        _k0 = 0x12345678;
        _k1 = 0x23456789;
        _k2 = 0x34567890;
        foreach (var b in password) Update(b);
    }

    public void Update(byte b)
    {
        unchecked
        {
            _k0 = Crc32.Step(_k0, b);
            _k1 = (_k1 + (_k0 & 0xFF)) * 134_775_813 + 1;
            _k2 = Crc32.Step(_k2, (byte)(_k1 >> 24));
        }
    }

    public readonly byte StreamByte
    {
        get
        {
            uint t = (ushort)(_k2 | 2);
            return (byte)((t * (t ^ 1)) >> 8);
        }
    }

    public byte Decrypt(byte c)
    {
        byte p = (byte)(c ^ StreamByte);
        Update(p);
        return p;
    }

    public byte Encrypt(byte p)
    {
        byte c = (byte)(p ^ StreamByte);
        Update(p);
        return c;
    }
}

/// <summary>
/// Decrypts ZipCrypto data. <c>check</c> holds the expected last header byte(s): the high byte of
/// the CRC (or of the DOS time when the size is in a data descriptor).
/// </summary>
public sealed class ZipCryptoDecryptStream : IReadStream
{
    readonly IReadStream _base;
    ZipCryptoKeys _keys;

    /// <summary>Throws WrongPassword if the header check fails.</summary>
    public ZipCryptoDecryptStream(IReadStream b, byte[] password, byte[] check)
    {
        _base = b;
        _keys = new ZipCryptoKeys(password);
        var header = b.ReadExactly(12);
        var plain = new byte[12];
        for (int i = 0; i < 12; i++) plain[i] = _keys.Decrypt(header[i]);
        if (check.Length > 0)
        {
            var tail = plain.AsSpan(12 - check.Length);
            if (!tail.SequenceEqual(check))
            {
                // Many tools only guarantee the last byte; accept a single byte match.
                if (!(check.Length == 2 && plain[11] == check[1])) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
            }
        }
    }

    public int Read(Span<byte> buffer)
    {
        int n = _base.Read(buffer);
        for (int i = 0; i < n; i++) buffer[i] = _keys.Decrypt(buffer[i]);
        return n;
    }
}

/// <summary>Encrypts with ZipCrypto. Writes the 12 byte header on creation.</summary>
public sealed class ZipCryptoEncryptStream : IWriteStream
{
    readonly IWriteStream _base;
    ZipCryptoKeys _keys;
    readonly byte[] _scratch = new byte[64 * 1024];

    public ZipCryptoEncryptStream(IWriteStream b, byte[] password, byte checkByte)
    {
        _base = b;
        _keys = new ZipCryptoKeys(password);
        var header = RandomNumberGenerator.GetBytes(12);
        header[11] = checkByte;
        for (int i = 0; i < 12; i++) header[i] = _keys.Encrypt(header[i]);
        b.Write(header);
    }

    public void Write(ReadOnlySpan<byte> buffer)
    {
        int off = 0;
        while (off < buffer.Length)
        {
            int n = Math.Min(_scratch.Length, buffer.Length - off);
            for (int i = 0; i < n; i++) _scratch[i] = _keys.Encrypt(buffer[off + i]);
            _base.Write(_scratch.AsSpan(0, n));
            off += n;
        }
    }
}

// MARK: - Block ciphers

/// <summary>A 128-bit block cipher used in counter mode; encrypts whole blocks in place-order.</summary>
internal interface IBlockCipher128
{
    /// <summary>Encrypts <paramref name="input"/> (a multiple of 16 bytes) block by block into <paramref name="output"/>.</summary>
    void EncryptBlocks(ReadOnlySpan<byte> input, Span<byte> output);
}

internal sealed class AesBlockCipher : IBlockCipher128, IDisposable
{
    readonly Aes _aes;

    public AesBlockCipher(byte[] key)
    {
        _aes = Aes.Create();
        _aes.Key = key;
    }

    public void EncryptBlocks(ReadOnlySpan<byte> input, Span<byte> output)
        => _aes.EncryptEcb(input, output, PaddingMode.None);

    public void Dispose() => _aes.Dispose();
}

/// <summary>
/// Counter mode with a little-endian block counter starting at 1 (WinZip AES, EGG LEA).
/// Keystream is generated for many blocks at once so the platform AES runs in bulk.
/// </summary>
internal sealed class CtrLittleEndian
{
    readonly IBlockCipher128 _cipher;
    readonly byte[] _counter = new byte[16];
    readonly byte[] _counters = new byte[4096];
    readonly byte[] _keystream = new byte[4096];
    int _used = 4096;

    public CtrLittleEndian(IBlockCipher128 cipher) => _cipher = cipher;

    void Refill()
    {
        for (int off = 0; off < _counters.Length; off += 16)
        {
            for (int k = 0; k < 16; k++)
            {
                _counter[k]++;
                if (_counter[k] != 0) break;
            }
            Buffer.BlockCopy(_counter, 0, _counters, off, 16);
        }
        _cipher.EncryptBlocks(_counters, _keystream);
        _used = 0;
    }

    public void Apply(Span<byte> data)
    {
        int offset = 0;
        while (offset < data.Length)
        {
            if (_used == _keystream.Length) Refill();
            int count = Math.Min(_keystream.Length - _used, data.Length - offset);
            var d = data.Slice(offset, count);
            var k = _keystream.AsSpan(_used, count);
            for (int i = 0; i < count; i++) d[i] ^= k[i];
            offset += count;
            _used += count;
        }
    }
}

// MARK: - WinZip AES (AE-x)

public static class WinZipAes
{
    public static int SaltLength(int strength) => strength switch { 1 => 8, 2 => 12, 3 => 16, _ => 0 };
    public static int KeyLength(int strength) => strength switch { 1 => 16, 2 => 24, 3 => 32, _ => 0 };

    /// <summary>Returns (encryption key, mac key, 2-byte verifier).</summary>
    internal static (byte[] Key, byte[] MacKey, byte[] Check) DeriveKeys(byte[] password, byte[] salt, int keyLength)
    {
        var material = Rfc2898DeriveBytes.Pbkdf2(password, salt, 1000, HashAlgorithmName.SHA1, keyLength * 2 + 2);
        return (material[..keyLength], material[keyLength..(keyLength * 2)], material[(keyLength * 2)..]);
    }
}

/// <summary>
/// Reads a WinZip AES encrypted entry: salt, verifier, ciphertext, 10 byte auth code.
/// <c>base</c> must be limited to the entry's compressed size.
/// </summary>
public sealed class WinZipAesDecryptStream : IReadStream
{
    readonly IReadStream _base;
    readonly CtrLittleEndian _ctr;
    readonly IncrementalHash _mac;
    long _remaining;
    readonly bool _verifyMac;

    public WinZipAesDecryptStream(IReadStream b, byte[] password, int strength, long totalSize, bool verifyMac = true)
    {
        if (strength is < 1 or > 3) throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, $"AES strength {strength}");
        _base = b;
        int saltLen = WinZipAes.SaltLength(strength);
        var salt = b.ReadExactly(saltLen);
        var verifier = b.ReadExactly(2);
        var (key, macKey, check) = WinZipAes.DeriveKeys(password, salt, WinZipAes.KeyLength(strength));
        if (!check.AsSpan().SequenceEqual(verifier)) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
        _ctr = new CtrLittleEndian(new AesBlockCipher(key));
        _mac = IncrementalHash.CreateHMAC(HashAlgorithmName.SHA1, macKey);
        _remaining = totalSize - saltLen - 2 - 10;
        _verifyMac = verifyMac;
        if (_remaining < 0) throw ArchiveException.Corrupt("AES entry too small");
    }

    void FinishMac()
    {
        _remaining = -1;
        var code = _base.ReadExactly(10);
        if (_verifyMac)
        {
            var expected = _mac.GetHashAndReset().AsSpan(0, 10);
            if (!code.AsSpan().SequenceEqual(expected)) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "AES authentication failed");
        }
    }

    public int Read(Span<byte> buffer)
    {
        if (_remaining <= 0)
        {
            if (_remaining == 0) FinishMac();
            return 0;
        }
        if (buffer.Length == 0) return 0;
        int want = (int)Math.Min(buffer.Length, _remaining);
        int n = _base.Read(buffer[..want]);
        if (n == 0) throw new ArchiveException(ArchiveErrorCode.Truncated);
        _mac.AppendData(buffer[..n]);
        _ctr.Apply(buffer[..n]);
        _remaining -= n;
        if (_remaining == 0) FinishMac();
        return n;
    }
}

/// <summary>Writes a WinZip AES encrypted entry. Call <c>Finish()</c> to append the auth code.</summary>
public sealed class WinZipAesEncryptStream : IWriteStream
{
    readonly IWriteStream _base;
    readonly CtrLittleEndian _ctr;
    readonly IncrementalHash _mac;
    readonly byte[] _scratch = new byte[64 * 1024];

    public WinZipAesEncryptStream(IWriteStream b, byte[] password, int strength = 3)
    {
        _base = b;
        var salt = RandomNumberGenerator.GetBytes(WinZipAes.SaltLength(strength));
        var (key, macKey, check) = WinZipAes.DeriveKeys(password, salt, WinZipAes.KeyLength(strength));
        _ctr = new CtrLittleEndian(new AesBlockCipher(key));
        _mac = IncrementalHash.CreateHMAC(HashAlgorithmName.SHA1, macKey);
        b.Write(salt);
        b.Write(check);
    }

    public void Write(ReadOnlySpan<byte> buffer)
    {
        int off = 0;
        while (off < buffer.Length)
        {
            int n = Math.Min(_scratch.Length, buffer.Length - off);
            var s = _scratch.AsSpan(0, n);
            buffer.Slice(off, n).CopyTo(s);
            _ctr.Apply(s);
            _mac.AppendData(s);
            _base.Write(s);
            off += n;
        }
    }

    public void Finish() => _base.Write(_mac.GetHashAndReset().AsSpan(0, 10));
}

// MARK: - AES-CBC (7z, RAR)

public sealed class AesCbcDecryptStream : IReadStream
{
    readonly IReadStream _base;
    readonly Aes _aes;
    readonly byte[] _iv = new byte[16];
    byte[] _out = [];
    int _outCount, _outPos;
    readonly byte[] _inBuf = new byte[64 * 1024];
    bool _eof;

    public AesCbcDecryptStream(IReadStream b, byte[] key, byte[] iv)
    {
        _base = b;
        _aes = Aes.Create();
        _aes.Key = key;
        iv.AsSpan(0, Math.Min(16, iv.Length)).CopyTo(_iv);
    }

    public int Read(Span<byte> buffer)
    {
        if (buffer.Length == 0) return 0;
        while (_outPos >= _outCount)
        {
            if (_eof) return 0;
            // read a multiple of 16 bytes
            int got = 0;
            while (got < _inBuf.Length)
            {
                int n = _base.Read(_inBuf.AsSpan(got));
                if (n == 0) { _eof = true; break; }
                got += n;
                if (got % 16 == 0 && got >= 4096) break;
            }
            int usable = got - got % 16;
            if (_out.Length < usable) _out = new byte[_inBuf.Length];
            if (usable > 0)
            {
                _aes.DecryptCbc(_inBuf.AsSpan(0, usable), _iv, _out.AsSpan(0, usable), PaddingMode.None);
                _inBuf.AsSpan(usable - 16, 16).CopyTo(_iv);
            }
            _outCount = usable;
            _outPos = 0;
            if (usable == 0 && _eof) return 0;
        }
        int k = Math.Min(buffer.Length, _outCount - _outPos);
        _out.AsSpan(_outPos, k).CopyTo(buffer);
        _outPos += k;
        return k;
    }
}

/// <summary>AES-CBC encryption with zero padding to a whole block at the end (7z).</summary>
public sealed class AesCbcEncryptStream : IWriteStream
{
    readonly IWriteStream _base;
    readonly Aes _aes;
    readonly byte[] _iv = new byte[16];
    readonly byte[] _pending = new byte[64 * 1024];
    int _pendingCount;
    readonly byte[] _out = new byte[64 * 1024];
    public long Written { get; private set; }

    public AesCbcEncryptStream(IWriteStream b, byte[] key, byte[] iv)
    {
        _base = b;
        _aes = Aes.Create();
        _aes.Key = key;
        iv.AsSpan(0, Math.Min(16, iv.Length)).CopyTo(_iv);
    }

    void Flush(int count)
    {
        if (count == 0) return;
        _aes.EncryptCbc(_pending.AsSpan(0, count), _iv, _out.AsSpan(0, count), PaddingMode.None);
        _out.AsSpan(count - 16, 16).CopyTo(_iv);
        _base.Write(_out.AsSpan(0, count));
        Written += count;
        int rest = _pendingCount - count;
        if (rest > 0) Array.Copy(_pending, count, _pending, 0, rest);
        _pendingCount = rest;
    }

    public void Write(ReadOnlySpan<byte> buffer)
    {
        while (buffer.Length > 0)
        {
            int n = Math.Min(buffer.Length, _pending.Length - _pendingCount);
            buffer[..n].CopyTo(_pending.AsSpan(_pendingCount));
            _pendingCount += n;
            buffer = buffer[n..];
            if (_pendingCount == _pending.Length) Flush(_pendingCount);
        }
    }

    /// <summary>Pads the last block with zeros and writes it.</summary>
    public void Finish()
    {
        int rem = _pendingCount % 16;
        if (rem != 0)
        {
            Array.Clear(_pending, _pendingCount, 16 - rem);
            _pendingCount += 16 - rem;
        }
        Flush(_pendingCount);
    }
}
