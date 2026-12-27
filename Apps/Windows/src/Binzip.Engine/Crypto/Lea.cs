// SPDX-License-Identifier: MIT
// BinzipEngine - LEA block cipher (KS X 3246 / ISO/IEC 29192-2), 128-bit block, 128/192/256-bit keys.
// Written from the published standard. Used by EGG archives (LEA-128 / LEA-256).

using System.Buffers.Binary;
using System.Numerics;

namespace Binzip.Engine;

internal sealed class Lea : IBlockCipher128
{
    static readonly uint[] Delta = [0xC3EFE9DB, 0x44626B02, 0x79E27C8A, 0x78DF30EC, 0x715EA49E, 0xC785DA0A, 0xE04EF22A, 0xE5C40957];
    readonly int _rounds;
    readonly uint[] _rk;   // 6 words per round

    static uint Rol(uint x, int n) => BitOperations.RotateLeft(x, n & 31);
    static uint Ror(uint x, int n) => BitOperations.RotateRight(x, n & 31);

    public Lea(byte[] key)
    {
        if (key.Length is not (16 or 24 or 32)) throw new ArgumentException("LEA key length");
        var t = new uint[key.Length / 4];
        for (int i = 0; i < t.Length; i++) t[i] = BinaryPrimitives.ReadUInt32LittleEndian(key.AsSpan(4 * i));
        var rk = new List<uint>();
        unchecked
        {
            switch (key.Length)
            {
                case 16:
                    _rounds = 24;
                    for (int i = 0; i < 24; i++)
                    {
                        uint c = Delta[i % 4];
                        t[0] = Rol(t[0] + Rol(c, i), 1);
                        t[1] = Rol(t[1] + Rol(c, i + 1), 3);
                        t[2] = Rol(t[2] + Rol(c, i + 2), 6);
                        t[3] = Rol(t[3] + Rol(c, i + 3), 11);
                        rk.AddRange([t[0], t[1], t[2], t[1], t[3], t[1]]);
                    }
                    break;
                case 24:
                    {
                        _rounds = 28;
                        int[] shifts = [1, 3, 6, 11, 13, 17];
                        for (int i = 0; i < 28; i++)
                        {
                            uint c = Delta[i % 6];
                            for (int j = 0; j < 6; j++) t[j] = Rol(t[j] + Rol(c, i + j), shifts[j]);
                            rk.AddRange(t);
                        }
                        break;
                    }
                default:
                    {
                        _rounds = 32;
                        int[] shifts = [1, 3, 6, 11, 13, 17];
                        for (int i = 0; i < 32; i++)
                        {
                            uint c = Delta[i % 8];
                            for (int j = 0; j < 6; j++)
                            {
                                int idx = (6 * i + j) % 8;
                                t[idx] = Rol(t[idx] + Rol(c, i + j), shifts[j]);
                                rk.Add(t[idx]);
                            }
                        }
                        break;
                    }
            }
        }
        _rk = rk.ToArray();
    }

    public void EncryptBlock(ReadOnlySpan<byte> input, Span<byte> output)
    {
        uint x0 = BinaryPrimitives.ReadUInt32LittleEndian(input);
        uint x1 = BinaryPrimitives.ReadUInt32LittleEndian(input[4..]);
        uint x2 = BinaryPrimitives.ReadUInt32LittleEndian(input[8..]);
        uint x3 = BinaryPrimitives.ReadUInt32LittleEndian(input[12..]);
        var k = _rk;
        unchecked
        {
            for (int r = 0; r < _rounds; r++)
            {
                int b = 6 * r;
                uint n0 = Rol((x0 ^ k[b]) + (x1 ^ k[b + 1]), 9);
                uint n1 = Ror((x1 ^ k[b + 2]) + (x2 ^ k[b + 3]), 5);
                uint n2 = Ror((x2 ^ k[b + 4]) + (x3 ^ k[b + 5]), 3);
                x3 = x0;
                x0 = n0; x1 = n1; x2 = n2;
            }
        }
        BinaryPrimitives.WriteUInt32LittleEndian(output, x0);
        BinaryPrimitives.WriteUInt32LittleEndian(output[4..], x1);
        BinaryPrimitives.WriteUInt32LittleEndian(output[8..], x2);
        BinaryPrimitives.WriteUInt32LittleEndian(output[12..], x3);
    }

    public void EncryptBlocks(ReadOnlySpan<byte> input, Span<byte> output)
    {
        for (int off = 0; off + 16 <= input.Length; off += 16) EncryptBlock(input.Slice(off, 16), output.Slice(off, 16));
    }

    public byte[] Encrypt(byte[] block)
    {
        var o = new byte[16];
        EncryptBlock(block, o);
        return o;
    }
}
