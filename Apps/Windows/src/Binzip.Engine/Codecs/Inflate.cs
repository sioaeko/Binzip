// SPDX-License-Identifier: MIT
// BinzipEngine - Deflate / Deflate64 decoder (RFC 1951), written from the specification.

using System.Buffers.Binary;
using System.Runtime.CompilerServices;

namespace Binzip.Engine;

/// <summary>
/// Canonical Huffman decoding table with a single direct lookup level.
/// Entries are <c>symbol &lt;&lt; 4 | codeLength</c>; 0 marks an unused code.
/// </summary>
internal sealed class HuffmanTable
{
    public const int MaxBits = 15;
    public int Bits;
    public ushort[] Entries = [];

    /// <summary>Builds the table from per-symbol code lengths (LSB-first bit order, as deflate uses).</summary>
    public void Build(ReadOnlySpan<byte> lengths)
    {
        Span<int> count = stackalloc int[16];
        count.Clear();
        int maxLen = 0;
        foreach (var l in lengths)
        {
            if (l == 0) continue;
            count[l]++;
            if (l > maxLen) maxLen = l;
        }
        Bits = Math.Max(1, maxLen);
        int size = 1 << Bits;
        if (Entries.Length < size) Entries = new ushort[size];
        else Array.Clear(Entries, 0, size);
        if (maxLen == 0) return;

        // Over-subscribed code sets are invalid; incomplete ones are allowed.
        int left = 1;
        for (int len = 1; len <= 15; len++)
        {
            left <<= 1;
            left -= count[len];
            if (left < 0) throw ArchiveException.Corrupt("over-subscribed Huffman code");
        }

        Span<int> next = stackalloc int[16];
        int code = 0;
        for (int len = 1; len <= 15; len++)
        {
            code = (code + count[len - 1]) << 1;
            next[len] = code;
        }
        for (int sym = 0; sym < lengths.Length; sym++)
        {
            int len = lengths[sym];
            if (len == 0) continue;
            int c = next[len]++;
            int rev = 0;
            for (int k = 0; k < len; k++)
            {
                rev = (rev << 1) | (c & 1);
                c >>= 1;
            }
            var entry = (ushort)((sym << 4) | len);
            for (int i = rev; i < size; i += 1 << len) Entries[i] = entry;
        }
    }
}

/// <summary>Pull-model inflater: decompresses a raw deflate stream read from <c>input</c>.</summary>
public sealed class InflateStream : IReadStream
{
    static readonly int[] LengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
    static readonly int[] LengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
    static readonly int[] DistBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
                                      1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577, 32769, 49153];
    static readonly int[] DistExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14];
    static readonly int[] CodeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

    readonly IReadStream _input;
    readonly bool _deflate64;

    readonly byte[] _inBuf = new byte[64 * 1024];
    int _inPos, _inEnd;
    bool _inEof;
    int _padBytes;

    ulong _bitBuf;
    int _bitCount;

    const int WindowSize = 1 << 16;
    const int WindowMask = WindowSize - 1;
    readonly byte[] _window = new byte[WindowSize];
    long _wpos;
    public long TotalOut { get; private set; }

    enum State { Header, Stored, Codes, Done }
    State _state = State.Header;
    int _storedRemaining;
    bool _lastBlock;
    int _copyLen, _copyDist;

    readonly HuffmanTable _dynamicLit = new(), _dynamicDist = new(), _clTable = new();
    HuffmanTable _lit = FixedLit, _dist = FixedDist;

    public InflateStream(IReadStream input, bool deflate64 = false)
    {
        _input = input;
        _deflate64 = deflate64;
    }

    public bool IsFinished => _state == State.Done;

    /// <summary>Input bytes that were read ahead but belong to whatever follows the deflate stream.</summary>
    public byte[] TakeUnusedInput()
    {
        var out_ = new List<byte>();
        int drop = _bitCount % 8;
        _bitBuf >>= drop;
        _bitCount -= drop;
        while (_bitCount >= 8)
        {
            out_.Add((byte)(_bitBuf & 0xFF));
            _bitBuf >>= 8;
            _bitCount -= 8;
        }
        if (_padBytes > 0) out_.RemoveRange(Math.Max(0, out_.Count - _padBytes), Math.Min(_padBytes, out_.Count));
        for (int i = _inPos; i < _inEnd; i++) out_.Add(_inBuf[i]);
        _inPos = _inEnd;
        return out_.ToArray();
    }

    // MARK: bit input

    void FillInput()
    {
        _inPos = 0;
        _inEnd = 0;
        if (_inEof) return;
        int n = _input.Read(_inBuf);
        if (n == 0) _inEof = true;
        _inEnd = n;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Need(int n)
    {
        if (_bitCount >= n) return;
        // Requests are at most 16 bits. Preserve any read-ahead for the gzip trailer.
        if (_inEnd - _inPos >= 4)
        {
            _bitBuf |= (ulong)BinaryPrimitives.ReadUInt32LittleEndian(_inBuf.AsSpan(_inPos)) << _bitCount;
            _inPos += 4;
            _bitCount += 32;
            return;
        }
        while (_bitCount < n)
        {
            if (_inPos == _inEnd)
            {
                FillInput();
                if (_inEnd == 0)
                {
                    // Allow a little zero padding so table lookups near the end work.
                    _padBytes++;
                    if (_padBytes > 4) throw new ArchiveException(ArchiveErrorCode.Truncated, "deflate stream");
                    _bitCount += 8;
                    continue;
                }
            }
            _bitBuf |= (ulong)_inBuf[_inPos++] << _bitCount;
            _bitCount += 8;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    int Take(int n)
    {
        if (n == 0) return 0;
        Need(n);
        int v = (int)(_bitBuf & ((1UL << n) - 1));
        _bitBuf >>= n;
        _bitCount -= n;
        return v;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    int Decode(HuffmanTable t)
    {
        Need(t.Bits);
        int e = t.Entries[(int)(_bitBuf & (ulong)((1 << t.Bits) - 1))];
        int len = e & 15;
        if (len == 0) throw ArchiveException.Corrupt("invalid Huffman code");
        _bitBuf >>= len;
        _bitCount -= len;
        return e >> 4;
    }

    // MARK: block headers

    static readonly HuffmanTable FixedLit = FixedTable(BuildFixedLit());
    static readonly HuffmanTable FixedDist = FixedTable(Enumerable.Repeat((byte)5, 32).ToArray());

    static HuffmanTable FixedTable(byte[] lengths)
    {
        var table = new HuffmanTable();
        table.Build(lengths);
        return table;
    }

    static byte[] BuildFixedLit()
    {
        var l = new byte[288];
        for (int i = 0; i < 144; i++) l[i] = 8;
        for (int i = 144; i < 256; i++) l[i] = 9;
        for (int i = 256; i < 280; i++) l[i] = 7;
        for (int i = 280; i < 288; i++) l[i] = 8;
        return l;
    }

    void ReadDynamicTables()
    {
        int hlit = Take(5) + 257;
        int hdist = Take(5) + 1;
        int hclen = Take(4) + 4;
        if (hlit > 288 || hdist > 32) throw ArchiveException.Corrupt("bad dynamic block header");
        var clen = new byte[19];
        for (int i = 0; i < hclen; i++) clen[CodeLengthOrder[i]] = (byte)Take(3);
        _clTable.Build(clen);

        var lengths = new byte[hlit + hdist];
        int k = 0;
        while (k < lengths.Length)
        {
            int sym = Decode(_clTable);
            if (sym <= 15)
            {
                lengths[k++] = (byte)sym;
            }
            else if (sym == 16)
            {
                if (k == 0) throw ArchiveException.Corrupt("repeat without previous length");
                byte prev = lengths[k - 1];
                int r = 3 + Take(2);
                if (k + r > lengths.Length) throw ArchiveException.Corrupt("code lengths overflow");
                for (int j = 0; j < r; j++) lengths[k++] = prev;
            }
            else if (sym is 17 or 18)
            {
                int r = sym == 17 ? 3 + Take(3) : 11 + Take(7);
                if (k + r > lengths.Length) throw ArchiveException.Corrupt("code lengths overflow");
                k += r;
            }
            else throw ArchiveException.Corrupt("bad code length symbol");
        }
        if (lengths[256] == 0) throw ArchiveException.Corrupt("missing end-of-block code");
        _lit = _dynamicLit;
        _dist = _dynamicDist;
        _lit.Build(lengths.AsSpan(0, hlit));
        _dist.Build(lengths.AsSpan(hlit));
    }

    // A Deflate length/distance pair takes at most 15 + 5 + 15 + 13
    // bits and emits at most 258 bytes. One refill suffices away from
    // the ends of the buffers. Deflate64 uses the general path.
    int DecodeBuffered(Span<byte> output, int pos)
    {
        var literals = _lit.Entries;
        var distances = _dist.Entries;
        ulong lmask = (1UL << _lit.Bits) - 1, dmask = (1UL << _dist.Bits) - 1;
        ulong bits = _bitBuf;
        int have = _bitCount, cursor = _inPos;
        while (output.Length - pos >= 258 && _inEnd - cursor >= 8)
        {
            if (have < 48)
            {
                bits |= BinaryPrimitives.ReadUInt64LittleEndian(_inBuf.AsSpan(cursor)) << have;
                int bytes = 7 - (have >> 3);
                cursor += bytes;
                have += bytes << 3;
            }
            int code = literals[(int)(bits & lmask)];
            if (code == 0) throw ArchiveException.Corrupt("invalid Huffman code");
            bits >>= code & 15;
            have -= code & 15;
            int symbol = code >> 4;
            if (symbol < 256)
            {
                output[pos++] = (byte)symbol;
                continue;
            }
            if (symbol == 256) { _state = State.Header; break; }
            int li = symbol - 257;
            if (li >= 29) throw ArchiveException.Corrupt("invalid length symbol");
            int lbits = LengthExtra[li];
            int length = LengthBase[li] + (int)(bits & ((1UL << lbits) - 1));
            bits >>= lbits;
            have -= lbits;
            int dc = distances[(int)(bits & dmask)];
            int ds = dc >> 4;
            if (dc == 0 || ds >= 30) throw ArchiveException.Corrupt("invalid distance code");
            bits >>= dc & 15;
            have -= dc & 15;
            int dbits = DistExtra[ds];
            int d = DistBase[ds] + (int)(bits & ((1UL << dbits) - 1));
            bits >>= dbits;
            have -= dbits;
            if (d <= pos && d >= length)
                output.Slice(pos - d, length).CopyTo(output[pos..]);
            else if (d == 1 && pos > 0)
                output.Slice(pos, length).Fill(output[pos - 1]);
            else
            {
                if (d > _wpos + pos) throw ArchiveException.Corrupt("distance too far back");
                _copyLen = length;
                _copyDist = d;
                break;
            }
            pos += length;
        }
        // Exclude the high partial byte from read-ahead accounting.
        _bitBuf = bits & ((1UL << have) - 1);
        _bitCount = have;
        _inPos = cursor;
        return pos;
    }

    // MARK: IReadStream

    public int Read(Span<byte> out_)
    {
        int cap = out_.Length;
        if (cap == 0) return 0;
        int produced = 0;
        var w = _window;

        while (produced < cap)
        {
            if (_copyLen > 0)
            {
                int n = Math.Min(_copyLen, cap - produced);
                // Only the prefix outside this read lives in the history ring.
                // Once the output contains a whole period, double it in-place.
                int end = produced + n;
                if (_copyDist > produced)
                {
                    int past = Math.Min(n, _copyDist - produced);
                    int src = (int)((_wpos + produced - _copyDist) & WindowMask);
                    int first = Math.Min(past, WindowSize - src);
                    w.AsSpan(src, first).CopyTo(out_[produced..]);
                    if (first < past) w.AsSpan(0, past - first).CopyTo(out_[(produced + first)..]);
                    produced += past;
                }
                if (produced < end)
                {
                    int src = produced - _copyDist;
                    if (_copyDist == 1) out_[produced..end].Fill(out_[src]);
                    else
                    {
                        do
                        {
                            int size = Math.Min(produced - src, end - produced);
                            out_.Slice(src, size).CopyTo(out_[produced..]);
                            produced += size;
                        } while (produced < end);
                    }
                    produced = end;
                }
                _copyLen -= n;
                continue;
            }

            if (_state == State.Done) break;

            if (_state == State.Header)
            {
                if (_lastBlock)
                {
                    _state = State.Done;
                    if (_padBytes * 8 > _bitCount) throw new ArchiveException(ArchiveErrorCode.Truncated, "deflate stream");
                    continue;
                }
                _lastBlock = Take(1) == 1;
                switch (Take(2))
                {
                    case 0:
                        {
                            int drop = _bitCount % 8;
                            _bitBuf >>= drop;
                            _bitCount -= drop;
                            int len = Take(16);
                            int nlen = Take(16);
                            if (len != (~nlen & 0xFFFF)) throw ArchiveException.Corrupt("stored block length check failed");
                            _storedRemaining = len;
                            _state = State.Stored;
                            break;
                        }
                    case 1:
                        _lit = FixedLit;
                        _dist = FixedDist;
                        _state = State.Codes;
                        break;
                    case 2:
                        ReadDynamicTables();
                        _state = State.Codes;
                        break;
                    default:
                        throw ArchiveException.Corrupt("invalid block type");
                }
                continue;
            }

            if (_state == State.Stored)
            {
                while (_storedRemaining > 0 && produced < cap)
                {
                    if (_bitCount >= 8)
                    {
                        out_[produced++] = (byte)_bitBuf;
                        _bitBuf >>= 8;
                        _bitCount -= 8;
                        _storedRemaining--;
                        continue;
                    }
                    if (_inPos == _inEnd)
                    {
                        FillInput();
                        if (_inEnd == 0) throw new ArchiveException(ArchiveErrorCode.Truncated, "stored block");
                    }
                    int n = Math.Min(_storedRemaining, Math.Min(cap - produced, _inEnd - _inPos));
                    _inBuf.AsSpan(_inPos, n).CopyTo(out_[produced..]);
                    _inPos += n;
                    produced += n;
                    _storedRemaining -= n;
                }
                if (_storedRemaining == 0) _state = State.Header;
                continue;
            }

            // State.Codes
            while (produced < cap)
            {
                if (!_deflate64 && cap - produced >= 258 && _inEnd - _inPos >= 8)
                {
                    produced = DecodeBuffered(out_, produced);
                    break;
                }
                int sym = Decode(_lit);
                if (sym < 256)
                {
                    out_[produced++] = (byte)sym;
                    continue;
                }
                if (sym == 256)
                {
                    _state = State.Header;
                    break;
                }
                int li = sym - 257;
                if (li >= 29) throw ArchiveException.Corrupt("invalid length symbol");
                int length = li == 28 && _deflate64 ? 3 + Take(16) : LengthBase[li] + Take(LengthExtra[li]);
                int ds = Decode(_dist);
                if (ds >= (_deflate64 ? 32 : 30)) throw ArchiveException.Corrupt("invalid distance symbol");
                int d = DistBase[ds] + Take(DistExtra[ds]);
                if (d > _wpos + produced) throw ArchiveException.Corrupt("distance too far back");
                _copyLen = length;
                _copyDist = d;
                break;
            }
        }
        if (_state != State.Done && produced != 0)
        {
            int keep = Math.Min(WindowSize, produced);
            int start = (int)((_wpos + produced - keep) & WindowMask);
            int first = Math.Min(keep, WindowSize - start);
            out_.Slice(produced - keep, first).CopyTo(w.AsSpan(start));
            if (first < keep) out_.Slice(produced - keep + first, keep - first).CopyTo(w);
        }
        _wpos += produced;
        TotalOut += produced;
        return produced;
    }
}

public static class Inflate
{
    /// <summary>One-shot helper for small buffers.</summary>
    public static byte[] Decompress(byte[] data, bool deflate64 = false)
        => new InflateStream(new MemoryReadStream(data), deflate64).ReadAll();
}
