// SPDX-License-Identifier: MIT
// BinzipEngine - CRC-32 (IEEE 802.3, reflected), CRC-32/BZIP2 and CRC-64/XZ.

using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;

namespace Binzip.Engine;

public struct Crc32
{
    internal static readonly uint[] Table = BuildTable();

    static uint[] BuildTable()
    {
        var t = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
            t[i] = c;
        }
        return t;
    }

    uint _crc;
    bool _started;

    public readonly uint Value => (_started ? _crc : 0xFFFFFFFF) ^ 0xFFFFFFFF;

    public void Update(ReadOnlySpan<byte> buffer)
    {
        _crc = Crc32Fast.Update(_started ? _crc : 0xFFFFFFFF, buffer);
        _started = true;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void UpdateByte(byte b)
    {
        uint c = _started ? _crc : 0xFFFFFFFF;
        _crc = Table[(c ^ b) & 0xFF] ^ (c >> 8);
        _started = true;
    }

    public static uint Checksum(ReadOnlySpan<byte> bytes)
    {
        var c = new Crc32();
        c.Update(bytes);
        return c.Value;
    }

    /// <summary>Raw table step used by ZipCrypto key updates.</summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal static uint Step(uint crc, byte b) => Table[(crc ^ b) & 0xFF] ^ (crc >> 8);

    /// <summary>x^(2^k) mod P for k = 0...63, in the reflected bit order the CRC uses.</summary>
    static readonly uint[] PowerOfX = BuildPowers();

    static uint[] BuildPowers()
    {
        var p = new uint[64];
        p[0] = 0x40000000; // x^1
        for (int k = 1; k < 64; k++) p[k] = MultiplyModP(p[k - 1], p[k - 1]);
        return p;
    }

    /// <summary>Product of two polynomials over GF(2) modulo the CRC polynomial (bit 31 is x^0).</summary>
    static uint MultiplyModP(uint a, uint b)
    {
        uint product = 0;
        for (uint bit = 0x80000000; bit != 0; bit >>= 1)
        {
            if ((a & bit) != 0) product ^= b;
            b = (b & 1) != 0 ? (b >> 1) ^ 0xEDB88320 : b >> 1;
        }
        return product;
    }

    /// <summary>
    /// CRC of the concatenation A + B from the CRC of A, the CRC of B and the length of B.
    /// Lets independent units be checksummed in parallel and folded together in order.
    /// </summary>
    public static uint Combine(uint crcA, uint crcB, long lengthB)
    {
        if (lengthB <= 0) return crcA;
        // Appending B multiplies A's remainder by x^(8 * lengthB).
        uint shift = 0x80000000; // x^0
        ulong bits = (ulong)lengthB << 3;
        for (int k = 0; bits != 0; k++, bits >>= 1)
            if ((bits & 1) != 0) shift = MultiplyModP(shift, PowerOfX[k]);
        return MultiplyModP(shift, crcA) ^ crcB;
    }
}

/// <summary>Slicing-by-8 CRC-32 kernel.</summary>
internal static class Crc32Fast
{
    static readonly uint[] Flat = Build();

    static uint[] Build()
    {
        var t0 = Crc32.Table;
        var flat = new uint[8 * 256];
        for (int i = 0; i < 256; i++) flat[i] = t0[i];
        for (int i = 0; i < 256; i++)
        {
            uint c = t0[i];
            for (int k = 1; k < 8; k++)
            {
                c = t0[c & 0xFF] ^ (c >> 8);
                flat[k * 256 + i] = c;
            }
        }
        return flat;
    }

    // In reflected order bit 31 is x^0. Move each 64-bit half forward to
    // the next block, leaving 32 low zero bits for the new input.
    static ulong Factor(int bits)
    {
        uint x = 0x80000000;
        for (int i = 1; i < bits; i++) x = (x >> 1) ^ ((x & 1) != 0 ? 0xEDB88320 : 0);
        return (ulong)x << 32;
    }

    static readonly Vector128<ulong> Step64 = Vector128.Create(Factor(512 + 64), Factor(512));
    static readonly Vector128<ulong> Step16 = Vector128.Create(Factor(128 + 64), Factor(128));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Vector128<ulong> Fold(Vector128<ulong> value, Vector128<ulong> factor, Vector128<ulong> next)
    {
        var low = Pclmulqdq.CarrylessMultiply(value, factor, 0x00);
        var high = Pclmulqdq.CarrylessMultiply(value, factor, 0x11);
        return low ^ high ^ next;
    }

    public static unsafe uint Update(uint c, ReadOnlySpan<byte> buffer)
    {
        // The x86 SSE4.2 CRC instruction uses a different polynomial. Fold
        // four independent lanes with the ZIP polynomial, then reduce the
        // final 16 bytes and any tail with the same portable tables.
        if (!Pclmulqdq.IsSupported || buffer.Length < 512) return UpdateTable(c, buffer);
        int end = buffer.Length & ~63;
        fixed (byte* p = buffer)
        {
            var a = Unsafe.ReadUnaligned<Vector128<ulong>>(p) ^ Vector128.Create((ulong)c, 0UL);
            var b = Unsafe.ReadUnaligned<Vector128<ulong>>(p + 16);
            var d = Unsafe.ReadUnaligned<Vector128<ulong>>(p + 32);
            var e = Unsafe.ReadUnaligned<Vector128<ulong>>(p + 48);
            for (int off = 64; off < end; off += 64)
            {
                a = Fold(a, Step64, Unsafe.ReadUnaligned<Vector128<ulong>>(p + off));
                b = Fold(b, Step64, Unsafe.ReadUnaligned<Vector128<ulong>>(p + off + 16));
                d = Fold(d, Step64, Unsafe.ReadUnaligned<Vector128<ulong>>(p + off + 32));
                e = Fold(e, Step64, Unsafe.ReadUnaligned<Vector128<ulong>>(p + off + 48));
            }
            var result = Fold(Fold(Fold(a, Step16, b), Step16, d), Step16, e);
            Span<byte> last = stackalloc byte[16];
            result.AsByte().CopyTo(last);
            c = UpdateTable(0, last);
        }
        return end == buffer.Length ? c : UpdateTable(c, buffer[end..]);
    }

    internal static unsafe uint UpdateTable(uint c, ReadOnlySpan<byte> buffer)
    {
        int n = buffer.Length;
        fixed (byte* p0 = buffer)
        fixed (uint* t = Flat)
        {
            byte* p = p0;
            while (n >= 8)
            {
                uint one = (*(uint*)p) ^ c;
                uint two = *(uint*)(p + 4);
                c = t[7 * 256 + (one & 0xFF)] ^ t[6 * 256 + ((one >> 8) & 0xFF)]
                  ^ t[5 * 256 + ((one >> 16) & 0xFF)] ^ t[4 * 256 + (one >> 24)]
                  ^ t[3 * 256 + (two & 0xFF)] ^ t[2 * 256 + ((two >> 8) & 0xFF)]
                  ^ t[1 * 256 + ((two >> 16) & 0xFF)] ^ t[two >> 24];
                p += 8;
                n -= 8;
            }
            while (n > 0)
            {
                c = t[(c ^ *p) & 0xFF] ^ (c >> 8);
                p++;
                n--;
            }
        }
        return c;
    }
}

/// <summary>CRC-32 used by bzip2 (non-reflected, polynomial 0x04C11DB7).</summary>
internal struct Crc32BZip2
{
    internal static readonly uint[] Table = Build();

    static uint[] Build()
    {
        var t = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i << 24;
            for (int k = 0; k < 8; k++) c = (c & 0x80000000) != 0 ? (c << 1) ^ 0x04C11DB7 : c << 1;
            t[i] = c;
        }
        return t;
    }

    public uint Crc;
    public static Crc32BZip2 Create() => new() { Crc = 0xFFFFFFFF };
    public readonly uint Value => ~Crc;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void UpdateByte(byte b) => Crc = (Crc << 8) ^ Table[(Crc >> 24) ^ b];
}

/// <summary>CRC-64 (ECMA-182, as used by .xz).</summary>
internal struct Crc64
{
    static readonly ulong[] Table = Build();

    static ulong[] Build()
    {
        var t = new ulong[8 * 256];
        for (ulong i = 0; i < 256; i++)
        {
            ulong c = i;
            for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xC96C5795D7870F42 ^ (c >> 1) : c >> 1;
            t[i] = c;
        }
        for (int i = 256; i < t.Length; i++)
        {
            ulong previous = t[i - 256];
            t[i] = t[previous & 255] ^ (previous >> 8);
        }
        return t;
    }

    ulong _crc;
    bool _started;
    public readonly ulong Value => ~(_started ? _crc : ~0UL);

    public void Update(ReadOnlySpan<byte> buffer)
    {
        ulong c = _started ? _crc : ~0UL;
        var t = Table;
        while (buffer.Length >= 8)
        {
            ulong w = System.Buffers.Binary.BinaryPrimitives.ReadUInt64LittleEndian(buffer) ^ c;
            c = t[1792 + (byte)w] ^ t[1536 + (byte)(w >> 8)] ^ t[1280 + (byte)(w >> 16)]
              ^ t[1024 + (byte)(w >> 24)] ^ t[768 + (byte)(w >> 32)] ^ t[512 + (byte)(w >> 40)]
              ^ t[256 + (byte)(w >> 48)] ^ t[w >> 56];
            buffer = buffer[8..];
        }
        foreach (byte b in buffer) c = t[(byte)(c ^ b)] ^ (c >> 8);
        _crc = c;
        _started = true;
    }
}
