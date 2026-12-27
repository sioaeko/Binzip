// SPDX-License-Identifier: MIT
// BinzipEngine - BLAKE2s and BLAKE2sp (RFC 7693 and the BLAKE2 specification, section 2.10
// parallel modes). BLAKE2sp is the file hash of RAR 5.0.

using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.CompilerServices;

namespace Binzip.Engine;

internal sealed class Blake2s
{
    static readonly uint[] IV = [0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19];
    static readonly byte[,] Sigma =
    {
        { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
        { 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3 },
        { 11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4 },
        { 7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8 },
        { 9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13 },
        { 2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9 },
        { 12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11 },
        { 13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10 },
        { 6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5 },
        { 10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0 },
    };

    readonly uint[] _h = new uint[8];
    readonly byte[] _block = new byte[64];
    int _blockLen;
    ulong _counter;
    readonly bool _lastNode;
    readonly uint[] _m = new uint[16];
    readonly uint[] _v = new uint[16];

    /// <summary>Parameter block fields used by the tree modes (key length is always 0 here).</summary>
    public Blake2s(byte fanout = 1, byte depth = 1, ulong nodeOffset = 0, byte nodeDepth = 0, byte innerLength = 0, bool lastNode = false)
    {
        Span<uint> p = stackalloc uint[8];
        p[0] = 32u | ((uint)fanout << 16) | ((uint)depth << 24);
        p[1] = 0; // leaf length
        p[2] = (uint)nodeOffset;
        p[3] = ((uint)(nodeOffset >> 32) & 0xFFFF) | ((uint)nodeDepth << 16) | ((uint)innerLength << 24);
        for (int i = 0; i < 8; i++) _h[i] = IV[i] ^ p[i];
        _lastNode = lastNode;
    }

    public void Update(ReadOnlySpan<byte> data)
    {
        int i = 0;
        while (i < data.Length)
        {
            // The last block must be compressed with the final flag, so only compress a full
            // buffer when more input follows.
            if (_blockLen == 64)
            {
                _counter += 64;
                Compress(false);
                _blockLen = 0;
            }
            int n = Math.Min(64 - _blockLen, data.Length - i);
            data.Slice(i, n).CopyTo(_block.AsSpan(_blockLen));
            _blockLen += n;
            i += n;
        }
    }

    public byte[] Finalize()
    {
        _counter += (ulong)_blockLen;
        Array.Clear(_block, _blockLen, 64 - _blockLen);
        Compress(true);
        var out_ = new byte[32];
        for (int i = 0; i < 8; i++) BinaryPrimitives.WriteUInt32LittleEndian(out_.AsSpan(i * 4), _h[i]);
        return out_;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static void G(uint[] v, int a, int b, int c, int d, uint x, uint y)
    {
        v[a] = v[a] + v[b] + x; v[d] = BitOperations.RotateRight(v[d] ^ v[a], 16);
        v[c] = v[c] + v[d]; v[b] = BitOperations.RotateRight(v[b] ^ v[c], 12);
        v[a] = v[a] + v[b] + y; v[d] = BitOperations.RotateRight(v[d] ^ v[a], 8);
        v[c] = v[c] + v[d]; v[b] = BitOperations.RotateRight(v[b] ^ v[c], 7);
    }

    void Compress(bool final)
    {
        var m = _m;
        var v = _v;
        for (int i = 0; i < 16; i++) m[i] = BinaryPrimitives.ReadUInt32LittleEndian(_block.AsSpan(i * 4));
        for (int i = 0; i < 8; i++) { v[i] = _h[i]; v[i + 8] = IV[i]; }
        v[12] ^= (uint)_counter;
        v[13] ^= (uint)(_counter >> 32);
        if (final)
        {
            v[14] = ~v[14];
            if (_lastNode) v[15] = ~v[15];
        }
        for (int r = 0; r < 10; r++)
        {
            G(v, 0, 4, 8, 12, m[Sigma[r, 0]], m[Sigma[r, 1]]);
            G(v, 1, 5, 9, 13, m[Sigma[r, 2]], m[Sigma[r, 3]]);
            G(v, 2, 6, 10, 14, m[Sigma[r, 4]], m[Sigma[r, 5]]);
            G(v, 3, 7, 11, 15, m[Sigma[r, 6]], m[Sigma[r, 7]]);
            G(v, 0, 5, 10, 15, m[Sigma[r, 8]], m[Sigma[r, 9]]);
            G(v, 1, 6, 11, 12, m[Sigma[r, 10]], m[Sigma[r, 11]]);
            G(v, 2, 7, 8, 13, m[Sigma[r, 12]], m[Sigma[r, 13]]);
            G(v, 3, 4, 9, 14, m[Sigma[r, 14]], m[Sigma[r, 15]]);
        }
        for (int i = 0; i < 8; i++) _h[i] ^= v[i] ^ v[i + 8];
    }
}

/// <summary>BLAKE2sp: eight BLAKE2s leaves fed 64 byte blocks round robin, combined by a root node.</summary>
public sealed class Blake2sp
{
    readonly Blake2s[] _leaves = new Blake2s[8];
    readonly byte[] _stripe = new byte[512];
    int _stripeLen;

    public Blake2sp()
    {
        for (int k = 0; k < 8; k++)
            _leaves[k] = new Blake2s(8, 2, (ulong)k, 0, 32, k == 7);
    }

    public void Update(ReadOnlySpan<byte> data)
    {
        int i = 0;
        while (i < data.Length)
        {
            int n = Math.Min(512 - _stripeLen, data.Length - i);
            data.Slice(i, n).CopyTo(_stripe.AsSpan(_stripeLen));
            _stripeLen += n;
            i += n;
            // Keep a full stripe buffered until more data arrives: its blocks may be the last ones.
            if (_stripeLen == 512 && i < data.Length) FlushStripe();
        }
    }

    void FlushStripe()
    {
        for (int k = 0; k < 8; k++) _leaves[k].Update(_stripe.AsSpan(k * 64, 64));
        _stripeLen = 0;
    }

    public byte[] Finalize()
    {
        for (int k = 0; k < 8; k++)
        {
            if (_stripeLen <= k * 64) continue;
            int end = Math.Min(_stripeLen, k * 64 + 64);
            _leaves[k].Update(_stripe.AsSpan(k * 64, end - k * 64));
        }
        var root = new Blake2s(8, 2, 0, 1, 32, true);
        for (int k = 0; k < 8; k++) root.Update(_leaves[k].Finalize());
        return root.Finalize();
    }

    public static byte[] Hash(ReadOnlySpan<byte> bytes)
    {
        var h = new Blake2sp();
        h.Update(bytes);
        return h.Finalize();
    }
}
