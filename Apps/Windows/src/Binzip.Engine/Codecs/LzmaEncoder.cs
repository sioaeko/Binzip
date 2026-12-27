// SPDX-License-Identifier: MIT
// BinzipEngine - LZMA encoder with LZMA2 chunk framing, written from the published format
// description: range encoder, literal / match / rep coding with the 12-state machine,
// a hash-chain match finder and a price-driven (optimal) or greedy-lazy (fast) parser.

using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Binzip.Engine;

/// <summary>Encoder tuning. Levels 0–9 trade speed for ratio, like the familiar xz -0…-9 presets.</summary>
public struct LzmaEncoderOptions
{
    public int DictionarySize;
    /// <summary>A match at least this long is taken at once without further search.</summary>
    public int NiceLength;
    /// <summary>How many hash-chain candidates are examined per position.</summary>
    public int Depth;
    /// <summary>Price-based parsing (levels 4+) instead of greedy with one step of lazy evaluation.</summary>
    public bool Optimal;
    public int Lc, Lp, Pb;

    static readonly int[] DictLog = [18, 20, 21, 22, 22, 23, 23, 24, 25, 26];
    static readonly int[] Nice = [32, 32, 48, 64, 32, 48, 64, 96, 128, 273];
    static readonly int[] Depths = [4, 8, 16, 32, 16, 32, 48, 64, 128, 256];

    public LzmaEncoderOptions(int level = 6)
    {
        int l = Math.Clamp(level, 0, 9);
        DictionarySize = 1 << DictLog[l];
        NiceLength = Nice[l];
        Depth = Depths[l];
        Optimal = l >= 4;
        Lc = 3; Lp = 0; Pb = 2;
    }

    /// <summary>Shrinks the dictionary to the smallest LZMA2 size that still covers an input of known size.</summary>
    public void Fit(long inputSize)
    {
        if (inputSize < 0) return;
        long want = Math.Min(DictionarySize, Math.Max(4096, inputSize));
        int p = 0;
        while (p < 39 && Lzma2EncodeStream.DictionarySize(p) < want) p++;
        DictionarySize = (int)Math.Min(DictionarySize, Lzma2EncodeStream.DictionarySize(p));
    }
}

/// <summary>LZMA2 encoder (as used by .xz and 7z). Feed it with <c>Write</c>, then call <c>Finish</c>.</summary>
public sealed class Lzma2EncodeStream : IWriteStream, IDisposable
{
    readonly BlockEncoder _encoder;
    public byte DictionaryProperty { get; }

    public static long DictionarySize(int p) => (long)(2 | (p & 1)) << (p / 2 + 11);

    public static byte DictionaryPropertyFor(long size)
    {
        int p = 0;
        while (p < 39 && DictionarySize(p) < size) p++;
        return (byte)p;
    }

    public Lzma2EncodeStream(IWriteStream output, LzmaEncoderOptions? options = null)
    {
        var o = options ?? new LzmaEncoderOptions(6);
        o.DictionarySize = Math.Clamp(o.DictionarySize, 4096, 1 << 30);
        DictionaryProperty = DictionaryPropertyFor(o.DictionarySize);
        int unit = o.DictionarySize >= 1 << 23 ? 4 << 20 : 2 << 20;
        int history = Math.Min(o.DictionarySize, 64 << 20) & ~15;
        // Account for input, a contiguous working window, hash tables, chains and output.
        int budget = Math.Clamp(320 / (10 + 6 * (unit >> 20) + (history >> 20)), 1, 8);
        _encoder = new BlockEncoder(output, unit, history, budget, b => Lzma2Block.Encode(b, o));
    }

    public void Write(ReadOnlySpan<byte> data)
    {
        if (_encoder.IsClosed) throw new ArchiveException(ArchiveErrorCode.InvalidArgument, "LZMA2 encoder already finished");
        _encoder.Write(data);
    }
    public void Finish() => _encoder.Finish();
    public void Dispose() => _encoder.Dispose();
}

/// <summary>One LZMA2 fragment. Dictionary history survives a probability-state reset.</summary>
internal sealed unsafe class Lzma2Block : IDisposable
{
    readonly IWriteStream _output;
    readonly int _dictSize;
    readonly int _nice;
    readonly int _depth;
    readonly bool _optimal;
    readonly int _lc, _lp, _pb;
    readonly int _pbMask, _lpMask;
    readonly byte _propsByte;
    readonly byte* _buf;
    readonly int _bufEnd;
    int _mfPos;
    readonly int _hash4Bits;
    readonly uint* _head2;
    readonly uint* _head3;
    readonly uint* _head4;
    readonly uint* _chain;
    readonly int _chainStart;
    readonly int* _matchLens;
    readonly int* _matchDists;
    int _matchCount;

    // MARK: probability model
    const int OIsMatch = 0;
    const int OIsRep = 192;
    const int ORepG0 = 204;
    const int ORepG1 = 216;
    const int ORepG2 = 228;
    const int ORep0Long = 240;
    const int OPosSlot = 432;
    const int OPosSpecial = 688;
    const int OAlign = 804;
    const int OLen = 820;
    const int ORepLen = 1334;
    const int OLiteral = 1848;
    readonly ushort* _probs;
    readonly int _probCount;

    int _state;
    int _rep0, _rep1, _rep2, _rep3;
    int _encPos;

    // MARK: range encoder
    ulong _low;
    uint _range = 0xFFFFFFFF;
    byte _cache;
    long _cacheSize = 1;
    readonly byte* _out;
    int _outCount;

    // MARK: LZMA2 chunking
    const int MaxChunkUnpacked = 1 << 21;
    const int MaxChunkPacked = 1 << 16;
    int _chunkStart;
    bool _needDictReset = true;
    bool _needProps = true;
    bool _needStateReset;
    bool _disposed;

    // MARK: prices (1/16 bit units)
    readonly uint* _priceTab;
    readonly uint* _lenPrices;
    readonly uint* _repLenPrices;
    readonly uint* _slotPrices;
    readonly uint* _distPrices;
    readonly uint* _alignPrices;
    readonly uint* _treePrices;
    int _sinceRefresh = int.MaxValue / 2;
    readonly int _distSlotCount;

    // MARK: optimal parser nodes
    const int OptLimit = 1 << 11;
    const int OptCap = OptLimit + 276;
    const uint Infinity = uint.MaxValue / 2;
    readonly uint* _optPrice;
    readonly int* _optPrev;
    readonly byte* _optKind;     // 0 lit, 1 shortrep, 2 rep, 3 match
    readonly int* _optDist;      // match distance or rep index
    readonly byte* _optState;
    readonly int* _optReps;
    readonly int* _pathNodes;

    // fast parser lookahead cache
    bool _haveCached;
    int _cachedLen, _cachedDist;

    static T* Alloc<T>(long count, bool zero = false) where T : unmanaged
    {
        var bytes = (nuint)(count * sizeof(T));
        return (T*)(zero ? NativeMemory.AllocZeroed(bytes) : NativeMemory.Alloc(bytes));
    }

    internal static byte[] Encode(BlockEncoder.Block block, LzmaEncoderOptions options)
    {
        if (block.Count == 0) return [0];
        ulong stored = BlockProbe.StoredMask(block.Bytes, block.History);
        if (stored == BlockProbe.All(block.Count))
        {
            var data = block.Bytes;
            byte[] raw = GC.AllocateUninitializedArray<byte>(data.Length + ((data.Length + 65535) >> 16) * 3
                                                              + (block.Last ? 1 : 0));
            int p = 0;
            while (!data.IsEmpty)
            {
                int n = Math.Min(data.Length, 65536);
                raw[p] = (byte)(p == 0 && block.History.Length == 0 ? 1 : 2);
                raw[p + 1] = (byte)((n - 1) >> 8);
                raw[p + 2] = (byte)(n - 1);
                data[..n].CopyTo(raw.AsSpan(p + 3));
                p += n + 3;
                data = data[n..];
            }
            if (block.Last) raw[p] = 0;
            return raw;
        }

        var output = new MemoryWriteStream();
        using var worker = new Lzma2Block(output, options, block);
        worker.EncodeAvailable(stored);
        worker.FlushChunk();
        if (block.Last) output.Write([0]);
        return output.Data;
    }

    Lzma2Block(IWriteStream output, LzmaEncoderOptions o, BlockEncoder.Block block)
    {
        _output = output;
        int prefix = block.HistoryLength;
        _bufEnd = prefix + block.Count;
        _dictSize = Math.Min(o.DictionarySize, Math.Max(4096, _bufEnd));
        _nice = Math.Clamp(o.NiceLength, 8, 273);
        _depth = Math.Max(1, o.Depth);
        _optimal = o.Optimal;
        _lc = Math.Clamp(o.Lc, 0, 4);
        _lp = Math.Clamp(o.Lp, 0, 4 - _lc);
        _pb = Math.Clamp(o.Pb, 0, 4);
        _pbMask = (1 << _pb) - 1;
        _lpMask = (1 << _lp) - 1;
        _propsByte = (byte)((_pb * 5 + _lp) * 9 + _lc);

        int log2Dict = 31 - BitOperations.LeadingZeroCount((uint)_dictSize);
        _distSlotCount = Math.Min(64, 2 * log2Dict + 2);
        _hash4Bits = Math.Clamp(log2Dict - 1, 12, 20);
        _head2 = Alloc<uint>(1 << 16, true);
        _head3 = Alloc<uint>(1 << 16, true);
        _head4 = Alloc<uint>(1 << _hash4Bits, true);
        _chainStart = prefix;
        _chain = Alloc<uint>(block.Count);
        _matchLens = Alloc<int>(280);
        _matchDists = Alloc<int>(280);

        _buf = Alloc<byte>(_bufEnd);
        int offset = 0;
        foreach (byte[] prior in block.History)
        {
            prior.CopyTo(new Span<byte>(_buf + offset, prior.Length));
            offset += prior.Length;
        }
        block.Bytes.CopyTo(new Span<byte>(_buf + prefix, block.Count));
        _encPos = _mfPos = _chunkStart = prefix;
        _needDictReset = prefix == 0;
        SeedHistory(prefix);

        _probCount = OLiteral + (0x300 << (_lc + _lp));
        _probs = Alloc<ushort>(_probCount);
        _out = Alloc<byte>(70_000);

        _priceTab = Alloc<uint>(129);
        _lenPrices = Alloc<uint>(16 * 274, true);
        _repLenPrices = Alloc<uint>(16 * 274, true);
        _slotPrices = Alloc<uint>(4 * 64, true);
        _distPrices = Alloc<uint>(4 * 128, true);
        _alignPrices = Alloc<uint>(16, true);
        _treePrices = Alloc<uint>(512, true);

        _optPrice = Alloc<uint>(OptCap);
        _optPrev = Alloc<int>(OptCap, true);
        _optKind = Alloc<byte>(OptCap, true);
        _optDist = Alloc<int>(OptCap, true);
        _optState = Alloc<byte>(OptCap, true);
        _optReps = Alloc<int>(OptCap * 4, true);
        _pathNodes = Alloc<int>(OptCap, true);

        for (int i = 0; i <= 128; i++)
        {
            double p = (i * 16.0 + 8) / 2048;
            _priceTab[i] = (uint)Math.Round(-Math.Log2(Math.Min(p, 1)) * 16);
        }
        ResetState();
    }

    ~Lzma2Block() => Free();

    public void Dispose()
    {
        Free();
        GC.SuppressFinalize(this);
    }

    void Free()
    {
        if (_disposed) return;
        _disposed = true;
        NativeMemory.Free(_buf);
        NativeMemory.Free(_head2); NativeMemory.Free(_head3); NativeMemory.Free(_head4); NativeMemory.Free(_chain);
        NativeMemory.Free(_matchLens); NativeMemory.Free(_matchDists);
        NativeMemory.Free(_probs); NativeMemory.Free(_out);
        NativeMemory.Free(_priceTab); NativeMemory.Free(_lenPrices); NativeMemory.Free(_repLenPrices);
        NativeMemory.Free(_slotPrices); NativeMemory.Free(_distPrices); NativeMemory.Free(_alignPrices);
        NativeMemory.Free(_treePrices);
        NativeMemory.Free(_optPrice); NativeMemory.Free(_optPrev); NativeMemory.Free(_optKind);
        NativeMemory.Free(_optDist); NativeMemory.Free(_optState); NativeMemory.Free(_optReps); NativeMemory.Free(_pathNodes);
    }

    void ResetState()
    {
        for (int i = 0; i < _probCount; i++) _probs[i] = 1024;
        _state = 0;
        _rep0 = _rep1 = _rep2 = _rep3 = 0;
        _sinceRefresh = int.MaxValue / 2;
    }

    // Only whole units, or a tail rounded to 16 bytes, are retained. This keeps
    // all position contexts (lp, pb <= 4) aligned with the decoder after a reset.
    void SeedHistory(int prefix)
    {
        // Sparse anchors find long-distance matches without rebuilding the entire
        // dictionary for each worker. Near the join also index the short strings.
        int end = Math.Min(prefix, _bufEnd - 3);
        int dense = Math.Max(0, end - 32768);
        for (int p = 0; p < dense; p += 32)
        {
            uint v = Unsafe.ReadUnaligned<uint>(_buf + p);
            _head4[(v * 0x9E3779B1u) >> (32 - _hash4Bits)] = (uint)p + 1;
        }
        for (int p = dense; p < end; p++)
        {
            uint v = Unsafe.ReadUnaligned<uint>(_buf + p);
            uint cur = (uint)p + 1;
            _head2[v & 65535] = cur;
            _head3[((v & 0xFFFFFF) * 0x9E3779B1u) >> 16] = cur;
            _head4[(v * 0x9E3779B1u) >> (32 - _hash4Bits)] = cur;
        }
    }

    void EncodeAvailable(ulong stored)
    {
        int nextProbe = _chainStart;
        while (_encPos < _bufEnd)
        {
            if (stored != 0 && _encPos >= nextProbe && !_haveCached)
            {
                // Decisions are applied only at symbol boundaries. Raw bytes stay
                // in the dictionary and can be referenced by later compressed data.
                int i = (_encPos - _chainStart) / BlockProbe.Region;
                nextProbe = Math.Min(_bufEnd, _chainStart + (i + 1) * BlockProbe.Region);
                if ((stored & (1UL << i)) != 0)
                {
                    while (nextProbe < _bufEnd && (stored & (1UL << ++i)) != 0)
                        nextProbe = Math.Min(_bufEnd, nextProbe + BlockProbe.Region);
                    FlushChunk();
                    WriteStored(_encPos, nextProbe);
                    Skip(nextProbe - _encPos, stored: true);
                    _encPos = _chunkStart = nextProbe;
                    continue;
                }
            }
            // A full rep0 is already the longest possible match. Bypass the price
            // graph and the chain walk in runs of the same period.
            if (!_haveCached && _rep0 < _encPos && _bufEnd - _encPos >= 273)
            {
                byte* p = _buf + _encPos;
                if (MatchLength(p, p - _rep0 - 1, 273) == 273)
                {
                    EncodeSymbol(273, _rep0);
                    Skip(273);
                    continue;
                }
            }
            if (_optimal) ParseOptimal(); else ParseFast();
        }
    }

    // MARK: match finder

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static int MatchLength(byte* p, byte* q, int limit)
    {
        int len = 0;
        while (len + 8 <= limit)
        {
            ulong x = Unsafe.ReadUnaligned<ulong>(p + len) ^ Unsafe.ReadUnaligned<ulong>(q + len);
            if (x != 0) return len + (BitOperations.TrailingZeroCount(x) >> 3);
            len += 8;
        }
        while (len < limit && p[len] == q[len]) len++;
        return len;
    }

    /// <summary>Finds matches at mfPos (each strictly longer than the previous, nearest first) and inserts it.</summary>
    void FindMatches()
    {
        int pos = _mfPos;
        _mfPos++;
        _matchCount = 0;
        int avail = _bufEnd - pos;
        if (avail < 4) return;
        int maxLen = Math.Min(273, avail);
        byte* p = _buf + pos;
        uint v = Unsafe.ReadUnaligned<uint>(p);
        int h2 = (int)(v & 0xFFFF);
        int h3 = (int)(((v & 0xFFFFFF) * 0x9E3779B1u) >> 16);
        int h4 = (int)((v * 0x9E3779B1u) >> (32 - _hash4Bits));
        uint cur = (uint)pos + 1;
        int minPos = pos - _dictSize;
        int best = 1;

        uint c2 = _head2[h2];
        _head2[h2] = cur;
        if (c2 != 0)
        {
            int cp = (int)c2 - 1;
            if (cp >= minPos)
            {
                int len = MatchLength(p, _buf + cp, maxLen);
                if (len > best)
                {
                    _matchLens[0] = len; _matchDists[0] = (int)(pos - cp - 1); _matchCount = 1;
                    best = len;
                }
            }
        }
        uint c3 = _head3[h3];
        _head3[h3] = cur;
        if (c3 != 0 && best < maxLen)
        {
            int cp = (int)c3 - 1;
            if (cp >= minPos)
            {
                byte* q = _buf + cp;
                if (q[best] == p[best])
                {
                    int len = MatchLength(p, q, maxLen);
                    if (len > best)
                    {
                        _matchLens[_matchCount] = len; _matchDists[_matchCount] = (int)(pos - cp - 1); _matchCount++;
                        best = len;
                    }
                }
            }
        }
        uint c = _head4[h4];
        _head4[h4] = cur;
        _chain[pos - _chainStart] = c;
        int left = _depth;
        while (c != 0 && left > 0 && best < maxLen)
        {
            int cp = (int)c - 1;
            if (cp < minPos) break;
            byte* q = _buf + cp;
            if (Unsafe.ReadUnaligned<ushort>(q + best - 1) == Unsafe.ReadUnaligned<ushort>(p + best - 1)
                && Unsafe.ReadUnaligned<ushort>(q) == (ushort)v)
            {
                int len = MatchLength(p, q, maxLen);
                if (len > best)
                {
                    _matchLens[_matchCount] = len; _matchDists[_matchCount] = (int)(pos - cp - 1); _matchCount++;
                    best = len;
                }
            }
            if (cp < _chainStart) break;
            c = _chain[cp - _chainStart];
            left--;
        }
    }

    /// <summary>Inserts <paramref name="n"/> positions without searching.</summary>
    void Skip(int n, bool stored = false)
    {
        int end = _mfPos + n;
        // Inside a long match retain periodic anchors and the dense tail. Unindexed
        // positions are unreachable and never referenced by the chains.
        int stride = stored ? 16 : n >= 96 && _depth <= 64 ? 8 : 1;
        while (_mfPos < end)
        {
            int pos = _mfPos;
            _mfPos += end - pos > 16 ? stride : 1;
            if (_bufEnd - pos < 4) continue;
            uint v = Unsafe.ReadUnaligned<uint>(_buf + pos);
            uint cur = (uint)pos + 1;
            _head2[v & 0xFFFF] = cur;
            _head3[((v & 0xFFFFFF) * 0x9E3779B1u) >> 16] = cur;
            int h4 = (int)((v * 0x9E3779B1u) >> (32 - _hash4Bits));
            _chain[pos - _chainStart] = _head4[h4];
            _head4[h4] = cur;
        }
    }

    // MARK: range encoder

    void ResetRangeEncoder()
    {
        _low = 0;
        _range = 0xFFFFFFFF;
        _cache = 0;
        _cacheSize = 1;
        _outCount = 0;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void ShiftLow()
    {
        if (_low < 0xFF000000 || _low >= (1UL << 32))
        {
            byte carry = (byte)(_low >> 32);
            byte t = _cache;
            do
            {
                _out[_outCount++] = (byte)(t + carry);
                t = 0xFF;
            } while (--_cacheSize != 0);
            _cache = (byte)(_low >> 24);
        }
        _cacheSize++;
        _low = (_low & 0x00FFFFFF) << 8;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Bit(int i, int b)
    {
        uint p = _probs[i];
        uint bound = (_range >> 11) * p;
        if (b == 0)
        {
            _range = bound;
            _probs[i] = (ushort)(p + ((2048 - p) >> 5));
        }
        else
        {
            _low += bound;
            _range -= bound;
            _probs[i] = (ushort)(p - (p >> 5));
        }
        while (_range < (1u << 24))
        {
            _range <<= 8;
            ShiftLow();
        }
    }

    void DirectBits(int v, int count)
    {
        int i = count;
        while (i > 0)
        {
            i--;
            _range >>= 1;
            if (((v >> i) & 1) != 0) _low += _range;
            if (_range < (1u << 24))
            {
                _range <<= 8;
                ShiftLow();
            }
        }
    }

    void FlushRangeEncoder()
    {
        for (int i = 0; i < 5; i++) ShiftLow();
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Tree(int bse, int bits, int sym)
    {
        int m = 1;
        int i = bits;
        while (i > 0)
        {
            i--;
            int b = (sym >> i) & 1;
            Bit(bse + m, b);
            m = (m << 1) | b;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void ReverseTree(int bse, int bits, int sym)
    {
        int m = 1;
        for (int i = 0; i < bits; i++)
        {
            int b = (sym >> i) & 1;
            Bit(bse + m, b);
            m = (m << 1) | b;
        }
    }

    void EncodeLength(int bse, int len, int posState)
    {
        int l = len - 2;
        if (l < 8)
        {
            Bit(bse, 0);
            Tree(bse + 2 + posState * 8, 3, l);
        }
        else if (l < 16)
        {
            Bit(bse, 1);
            Bit(bse + 1, 0);
            Tree(bse + 2 + 128 + posState * 8, 3, l - 8);
        }
        else
        {
            Bit(bse, 1);
            Bit(bse + 1, 1);
            Tree(bse + 2 + 256, 8, l - 16);
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static int DistSlot(int d)
    {
        if (d < 4) return d;
        int n = 31 - BitOperations.LeadingZeroCount((uint)d);
        return (n << 1) | ((d >> (n - 1)) & 1);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    int LiteralBase(long pos, int prev) => OLiteral + 0x300 * ((((int)pos & _lpMask) << _lc) + (prev >> (8 - _lc)));

    // MARK: symbol output

    /// <summary>
    /// Encodes one symbol at encPos: a literal (dist &lt; 0), or len bytes copied from dist + 1 bytes
    /// back. Rep distances are detected here, so callers only give real distances.
    /// </summary>
    void EncodeSymbol(int len, int dist)
    {
        if (_encPos - _chunkStart + len > MaxChunkUnpacked || _outCount + _cacheSize + 64 > MaxChunkPacked)
            FlushChunk();
        int pos = _encPos;
        int ps = (int)pos & _pbMask;
        int isMatch = OIsMatch + (_state << 4) + ps;
        byte* ptr = _buf + pos;

        if (dist < 0 || (len == 1 && (dist != _rep0 || _rep0 >= pos)))
        {
            Bit(isMatch, 0);
            int prev = pos > 0 ? ptr[-1] : 0;
            int bse = LiteralBase(pos, prev);
            int bt = ptr[0];
            int sym = 1;
            int i = 8;
            if (_state >= 7)
            {
                int mb = ptr[-_rep0 - 1];
                while (i > 0)
                {
                    i--;
                    int matchBit = (mb >> i) & 1;
                    int b = (bt >> i) & 1;
                    Bit(bse + ((1 + matchBit) << 8) + sym, b);
                    sym = (sym << 1) | b;
                    if (matchBit != b) break;
                }
            }
            while (i > 0)
            {
                i--;
                int b = (bt >> i) & 1;
                Bit(bse + sym, b);
                sym = (sym << 1) | b;
            }
            _state = _state < 4 ? 0 : (_state < 10 ? _state - 3 : _state - 6);
            _encPos++;
            _sinceRefresh++;
            return;
        }

        Bit(isMatch, 1);
        if (len == 1)
        {
            // short rep: one byte from rep0
            Bit(OIsRep + _state, 1);
            Bit(ORepG0 + _state, 0);
            Bit(ORep0Long + (_state << 4) + ps, 0);
            _state = _state < 7 ? 9 : 11;
            _encPos++;
            _sinceRefresh++;
            return;
        }

        int repIndex = dist == _rep0 ? 0 : dist == _rep1 ? 1 : dist == _rep2 ? 2 : dist == _rep3 ? 3 : -1;
        if (repIndex >= 0)
        {
            Bit(OIsRep + _state, 1);
            if (repIndex == 0)
            {
                Bit(ORepG0 + _state, 0);
                Bit(ORep0Long + (_state << 4) + ps, 1);
            }
            else
            {
                Bit(ORepG0 + _state, 1);
                if (repIndex == 1) Bit(ORepG1 + _state, 0);
                else
                {
                    Bit(ORepG1 + _state, 1);
                    Bit(ORepG2 + _state, repIndex - 2);
                    if (repIndex == 3) _rep3 = _rep2;
                    _rep2 = _rep1;
                }
                _rep1 = _rep0;
                _rep0 = dist;
            }
            EncodeLength(ORepLen, len, ps);
            _state = _state < 7 ? 8 : 11;
        }
        else
        {
            Bit(OIsRep + _state, 0);
            EncodeLength(OLen, len, ps);
            int lenState = Math.Min(len - 2, 3);
            int slot = DistSlot(dist);
            Tree(OPosSlot + lenState * 64, 6, slot);
            if (slot >= 4)
            {
                int footer = (slot >> 1) - 1;
                int bse = (2 | (slot & 1)) << footer;
                int reduced = dist - bse;
                if (slot < 14) ReverseTree(OPosSpecial + bse - slot, footer, reduced);
                else
                {
                    DirectBits(reduced >> 4, footer - 4);
                    ReverseTree(OAlign, 4, reduced & 15);
                }
            }
            _rep3 = _rep2; _rep2 = _rep1; _rep1 = _rep0; _rep0 = dist;
            _state = _state < 7 ? 7 : 10;
        }
        _encPos += len;
        _sinceRefresh++;
    }

    /// <summary>Ends the current LZMA2 chunk; stores it uncompressed when LZMA did not help.</summary>
    void FlushChunk()
    {
        int u = _encPos - _chunkStart;
        if (u <= 0) return;
        FlushRangeEncoder();
        int packed = _outCount;
        if (packed < u)
        {
            byte ctrl = (byte)(_needDictReset ? 0xE0 : _needProps ? 0xC0 : _needStateReset ? 0xA0 : 0x80);
            ctrl |= (byte)((u - 1) >> 16);
            Span<byte> h = [ctrl, (byte)(((u - 1) >> 8) & 0xFF), (byte)((u - 1) & 0xFF),
                            (byte)((packed - 1) >> 8), (byte)((packed - 1) & 0xFF), _propsByte];
            _output.Write(ctrl >= 0xC0 ? h : h[..5]);
            _output.Write(new ReadOnlySpan<byte>(_out, packed));
            _needDictReset = false;
            _needProps = false;
            _needStateReset = false;
        }
        else WriteStored(_chunkStart, _encPos);
        ResetRangeEncoder();
        _chunkStart = _encPos;
    }

    void WriteStored(int start, int end)
    {
        while (start < end)
        {
            int n = Math.Min(BlockProbe.Region, end - start);
            _output.Write([(byte)(_needDictReset ? 1 : 2), (byte)((n - 1) >> 8), (byte)(n - 1)]);
            _output.Write(new ReadOnlySpan<byte>(_buf + start, n));
            _needDictReset = false;
            start += n;
        }
        ResetState();
        _needStateReset = true;
    }

    // MARK: fast parser

    (int Len, int Dist) LongestMatch()
        => _matchCount > 0 ? (_matchLens[_matchCount - 1], _matchDists[_matchCount - 1]) : (0, 0);

    void ParseFast()
    {
        int pos = _encPos;
        int mainLen, mainDist;
        if (_haveCached)
        {
            mainLen = _cachedLen; mainDist = _cachedDist;
            _haveCached = false;
        }
        else
        {
            FindMatches();
            (mainLen, mainDist) = LongestMatch();
        }
        int maxLen = Math.Min(273, _bufEnd - pos);
        byte* ptr = _buf + pos;
        int repLen = 0, repDist = 0;
        if (maxLen >= 2)
        {
            for (int k = 0; k < 4; k++)
            {
                int d = k == 0 ? _rep0 : k == 1 ? _rep1 : k == 2 ? _rep2 : _rep3;
                if (d >= pos) continue;
                byte* q = ptr - d - 1;
                if (q[0] == ptr[0] && q[1] == ptr[1])
                {
                    int l = MatchLength(ptr, q, maxLen);
                    if (l > repLen) { repLen = l; repDist = d; }
                }
            }
        }
        if (repLen >= _nice)
        {
            EncodeSymbol(repLen, repDist);
            Skip(repLen - 1);
            return;
        }
        if (mainLen >= _nice)
        {
            EncodeSymbol(mainLen, mainDist);
            Skip(mainLen - 1);
            return;
        }
        if (mainLen == 2 && mainDist >= 128) mainLen = 0;
        if (repLen >= 2 && (repLen + 1 >= mainLen || (repLen + 2 >= mainLen && mainDist >= 1 << 9)
                            || (repLen + 3 >= mainLen && mainDist >= 1 << 15)))
        {
            EncodeSymbol(repLen, repDist);
            Skip(repLen - 1);
            return;
        }
        if (mainLen < 2)
        {
            EncodeSymbol(1, -1);
            return;
        }
        // one step of lazy evaluation
        FindMatches();
        var (nextLen, nextDist) = LongestMatch();
        if (nextLen >= 2 && (nextLen > mainLen + 1 || (nextLen == mainLen + 1 && nextDist >> 7 <= mainDist)
                             || (nextLen == mainLen && nextDist < mainDist >> 7)))
        {
            _cachedLen = nextLen; _cachedDist = nextDist;
            _haveCached = true;
            EncodeSymbol(1, -1);
            return;
        }
        EncodeSymbol(mainLen, mainDist);
        Skip(mainLen - 2);
    }

    // MARK: prices

    [MethodImpl(MethodImplOptions.AggressiveInlining)] uint Price0(int i) => _priceTab[_probs[i] >> 4];
    [MethodImpl(MethodImplOptions.AggressiveInlining)] uint Price1(int i) => _priceTab[(2048 - _probs[i]) >> 4];
    [MethodImpl(MethodImplOptions.AggressiveInlining)] uint Price(int i, int b) => b == 0 ? Price0(i) : Price1(i);

    uint TreePrice(int bse, int bits, int sym)
    {
        uint p = 0;
        int m = 1;
        int i = bits;
        while (i > 0)
        {
            i--;
            int b = (sym >> i) & 1;
            p += Price(bse + m, b);
            m = (m << 1) | b;
        }
        return p;
    }

    uint ReverseTreePrice(int bse, int bits, int sym)
    {
        uint p = 0;
        int m = 1;
        for (int i = 0; i < bits; i++)
        {
            int b = (sym >> i) & 1;
            p += Price(bse + m, b);
            m = (m << 1) | b;
        }
        return p;
    }

    void FillLengthPrices(int bse, uint* dst)
    {
        uint a0 = Price0(bse), a1 = Price1(bse);
        uint b0 = Price0(bse + 1), b1 = Price1(bse + 1);
        // Each edge contributes to every leaf below it. Compute a prefix once per node.
        _treePrices[1] = a1 + b1;
        int highBase = bse + 2 + 256;
        for (int node = 1; node < 256; node++)
        {
            uint prefix = _treePrices[node];
            _treePrices[node * 2] = prefix + Price0(highBase + node);
            _treePrices[node * 2 + 1] = prefix + Price1(highBase + node);
        }
        for (int ps = 0; ps <= _pbMask; ps++)
        {
            uint* row = dst + ps * 274;
            for (int l = 0; l < 8; l++) row[l + 2] = a0 + TreePrice(bse + 2 + ps * 8, 3, l);
            for (int l = 8; l < 16; l++) row[l + 2] = a1 + b0 + TreePrice(bse + 2 + 128 + ps * 8, 3, l - 8);
            Buffer.MemoryCopy(_treePrices + 256, row + 18, 256 * sizeof(uint), 256 * sizeof(uint));
        }
    }

    void RefreshPrices()
    {
        FillLengthPrices(OLen, _lenPrices);
        FillLengthPrices(ORepLen, _repLenPrices);
        for (int ls = 0; ls < 4; ls++)
        {
            // Walk each six-bit tree once. All leaves share their parents.
            int bse = OPosSlot + ls * 64;
            _treePrices[1] = 0;
            for (int node = 1; node < 64; node++)
            {
                uint prefix = _treePrices[node];
                _treePrices[node * 2] = prefix + Price0(bse + node);
                _treePrices[node * 2 + 1] = prefix + Price1(bse + node);
            }
            for (int slot = 0; slot < _distSlotCount; slot++)
            {
                uint p = _treePrices[64 + slot];
                if (slot >= 14) p += (uint)((slot >> 1) - 5) * 16;
                _slotPrices[ls * 64 + slot] = p;
            }
        }
        // The distance footer is identical for all four length states.
        for (int d = 0; d < 128; d++)
        {
            int slot = DistSlot(d);
            uint footerPrice = 0;
            if (slot >= 4)
            {
                int footer = (slot >> 1) - 1;
                int bse = (2 | (slot & 1)) << footer;
                footerPrice = ReverseTreePrice(OPosSpecial + bse - slot, footer, d - bse);
            }
            for (int ls = 0; ls < 4; ls++)
                _distPrices[ls * 128 + d] = _slotPrices[ls * 64 + slot] + footerPrice;
        }
        for (int i = 0; i < 16; i++) _alignPrices[i] = ReverseTreePrice(OAlign, 4, i);
        _sinceRefresh = 0;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    uint DistPrice(int d, int lenState)
    {
        if (d < 128) return _distPrices[lenState * 128 + d];
        return _slotPrices[lenState * 64 + DistSlot(d)] + _alignPrices[d & 15];
    }

    uint LiteralPrice(long pos, byte* ptr, bool matched, int matchByte)
    {
        int prev = pos > 0 ? ptr[-1] : 0;
        int bse = LiteralBase(pos, prev);
        int bt = ptr[0];
        uint p = 0;
        int sym = 1;
        int i = 8;
        if (matched)
        {
            while (i > 0)
            {
                i--;
                int matchBit = (matchByte >> i) & 1;
                int b = (bt >> i) & 1;
                p += Price(bse + ((1 + matchBit) << 8) + sym, b);
                sym = (sym << 1) | b;
                if (matchBit != b) break;
            }
        }
        while (i > 0)
        {
            i--;
            int b = (bt >> i) & 1;
            p += Price(bse + sym, b);
            sym = (sym << 1) | b;
        }
        return p;
    }

    // MARK: optimal parser

    /// <summary>
    /// Chooses the cheapest symbol sequence for the next stretch of input by a forward pass
    /// over up to OptLimit positions, then encodes it.
    /// </summary>
    void ParseOptimal()
    {
        if (_sinceRefresh >= 256) RefreshPrices();
        int p0 = _encPos;
        int end = 0;
        _optPrice[0] = 0;
        int i = 0;
        Span<int> repLens = stackalloc int[4];

        while (true)
        {
            int pos = p0 + i;
            int st;
            int r0, r1, r2, r3;
            if (i == 0)
            {
                st = _state; r0 = _rep0; r1 = _rep1; r2 = _rep2; r3 = _rep3;
            }
            else
            {
                int pr = _optPrev[i];
                st = _optState[pr];
                r0 = _optReps[pr * 4]; r1 = _optReps[pr * 4 + 1]; r2 = _optReps[pr * 4 + 2]; r3 = _optReps[pr * 4 + 3];
                switch (_optKind[i])
                {
                    case 0:
                        st = st < 4 ? 0 : (st < 10 ? st - 3 : st - 6);
                        break;
                    case 1:
                        st = st < 7 ? 9 : 11;
                        break;
                    case 2:
                        switch (_optDist[i])
                        {
                            case 1: (r0, r1) = (r1, r0); break;
                            case 2: (r0, r1, r2) = (r2, r0, r1); break;
                            case 3: (r0, r1, r2, r3) = (r3, r0, r1, r2); break;
                        }
                        st = st < 7 ? 8 : 11;
                        break;
                    default:
                        (r0, r1, r2, r3) = (_optDist[i], r0, r1, r2);
                        st = st < 7 ? 7 : 10;
                        break;
                }
            }
            _optState[i] = (byte)st;
            _optReps[i * 4] = r0; _optReps[i * 4 + 1] = r1; _optReps[i * 4 + 2] = r2; _optReps[i * 4 + 3] = r3;

            int maxLen = Math.Min(273, _bufEnd - pos);
            byte* ptr = _buf + pos;
            int ps = (int)pos & _pbMask;
            FindMatches();
            var (mainLen, mainDist) = LongestMatch();

            repLens.Clear();
            int bestRep = 0, bestRepIndex = 0;
            if (maxLen >= 2)
            {
                for (int k = 0; k < 4; k++)
                {
                    int d = k == 0 ? r0 : k == 1 ? r1 : k == 2 ? r2 : r3;
                    if (d >= pos) continue;
                    byte* q = ptr - d - 1;
                    if (Unsafe.ReadUnaligned<ushort>(q) != Unsafe.ReadUnaligned<ushort>(ptr)) continue;
                    int l = MatchLength(ptr, q, maxLen);
                    repLens[k] = l;
                    if (l > bestRep) { bestRep = l; bestRepIndex = k; }
                }
            }

            // Long enough: take it and stop looking further ahead.
            if (bestRep >= _nice || mainLen >= _nice)
            {
                int j;
                if (bestRep >= mainLen)
                {
                    j = i + bestRep;
                    _optKind[j] = 2; _optDist[j] = bestRepIndex;
                }
                else
                {
                    j = i + mainLen;
                    _optKind[j] = 3; _optDist[j] = mainDist;
                }
                _optPrev[j] = i;
                end = j;
                Skip(j - i - 1);
                break;
            }

            if (i == 0 && mainLen == 0 && bestRep == 0 && (r0 >= pos || ptr[0] != ptr[-r0 - 1]))
            {
                EncodeSymbol(1, -1);
                return;
            }

            uint bse = _optPrice[i];
            int isMatchIdx = OIsMatch + (st << 4) + ps;
            int curByte = ptr[0];
            int matchByte = r0 < pos ? ptr[-r0 - 1] : -1;

            while (end < i + 1) _optPrice[++end] = Infinity;
            uint lit = bse + Price0(isMatchIdx) + LiteralPrice(pos, ptr, st >= 7, Math.Max(0, matchByte));
            if (lit < _optPrice[i + 1])
            {
                _optPrice[i + 1] = lit; _optPrev[i + 1] = i; _optKind[i + 1] = 0;
            }
            uint matchBase = bse + Price1(isMatchIdx);
            uint repBase = matchBase + Price1(OIsRep + st);
            if (curByte == matchByte)
            {
                uint c = repBase + Price0(ORepG0 + st) + Price0(ORep0Long + (st << 4) + ps);
                if (c < _optPrice[i + 1])
                {
                    _optPrice[i + 1] = c; _optPrev[i + 1] = i; _optKind[i + 1] = 1;
                }
            }
            for (int k = 0; k < 4; k++)
            {
                int rl = repLens[k];
                if (rl < 2) continue;
                uint rp = repBase;
                if (k == 0) rp += Price0(ORepG0 + st) + Price1(ORep0Long + (st << 4) + ps);
                else
                {
                    rp += Price1(ORepG0 + st);
                    if (k == 1) rp += Price0(ORepG1 + st);
                    else rp += Price1(ORepG1 + st) + Price(ORepG2 + st, k - 2);
                }
                while (end < i + rl) _optPrice[++end] = Infinity;
                uint* row = _repLenPrices + ps * 274;
                for (int l = 2; l <= rl; l++)
                {
                    uint c = rp + row[l];
                    if (c < _optPrice[i + l])
                    {
                        _optPrice[i + l] = c; _optPrev[i + l] = i; _optKind[i + l] = 2; _optDist[i + l] = k;
                    }
                }
            }
            if (_matchCount > 0)
            {
                uint nb = matchBase + Price0(OIsRep + st);
                while (end < i + mainLen) _optPrice[++end] = Infinity;
                uint* row = _lenPrices + ps * 274;
                int l = 2;
                for (int m = 0; m < _matchCount; m++)
                {
                    int ml = _matchLens[m], d = _matchDists[m];
                    uint longPrice = ml >= 5 ? DistPrice(d, 3) : 0;
                    while (l <= ml)
                    {
                        uint c = nb + row[l] + (l >= 5 ? longPrice : DistPrice(d, l - 2));
                        if (c < _optPrice[i + l])
                        {
                            _optPrice[i + l] = c; _optPrev[i + l] = i; _optKind[i + l] = 3; _optDist[i + l] = d;
                        }
                        l++;
                    }
                }
            }

            i++;
            if (i >= end) break;
            if (i >= OptLimit)
            {
                end = i;
                break;
            }
        }

        // Walk back from the end, then encode front to back.
        int n = 0;
        int jj = end;
        while (jj > 0)
        {
            _pathNodes[n++] = jj;
            jj = _optPrev[jj];
        }
        while (n > 0)
        {
            n--;
            int node = _pathNodes[n];
            int pr = _optPrev[node];
            switch (_optKind[node])
            {
                case 0: EncodeSymbol(1, -1); break;
                case 1: EncodeSymbol(1, _optReps[pr * 4]); break;
                case 2: EncodeSymbol(node - pr, _optReps[pr * 4 + _optDist[node]]); break;
                default: EncodeSymbol(node - pr, _optDist[node]); break;
            }
        }
    }
}
