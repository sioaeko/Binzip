// SPDX-License-Identifier: MIT
// BinzipEngine - Deflate encoder (RFC 1951): hash-chain LZ77 with lazy matching and
// per-block choice between stored, fixed and dynamic Huffman coding.

using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.CompilerServices;

namespace Binzip.Engine;

/// <summary>Bit writer producing LSB-first deflate bit order.</summary>
internal sealed class BitWriter
{
    public byte[] Out = new byte[1 << 17];
    public int OutCount;
    ulong _acc;
    int _count;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Put(int value, int bits)
    {
        _acc |= (ulong)(uint)value << _count;
        _count += bits;
        // A code and its extra bits occupy at most 28 bits. Keep less
        // than 32 pending bits between calls, and emit complete words.
        if (_count >= 32)
        {
            if (OutCount > Out.Length - 4) Array.Resize(ref Out, Out.Length * 2);
            BinaryPrimitives.WriteUInt32LittleEndian(Out.AsSpan(OutCount), (uint)_acc);
            OutCount += 4;
            _acc >>= 32;
            _count -= 32;
        }
    }

    public void AlignToByte()
    {
        while (_count > 0)
        {
            if (OutCount == Out.Length) Array.Resize(ref Out, Out.Length * 2);
            Out[OutCount++] = (byte)_acc;
            _acc >>= 8;
            _count -= 8;
        }
        _count = 0;
    }

    public void AppendBytes(ReadOnlySpan<byte> bytes)
    {
        if (OutCount + bytes.Length > Out.Length) Array.Resize(ref Out, Math.Max(Out.Length * 2, OutCount + bytes.Length));
        bytes.CopyTo(Out.AsSpan(OutCount));
        OutCount += bytes.Length;
    }

    public int BitPosition => OutCount * 8 + _count;
}

internal static class HuffmanBuilder
{
    /// <summary>Builds length-limited Huffman code lengths for the given symbol frequencies.</summary>
    public static byte[] Lengths(int[] freq, int limit)
    {
        int n = freq.Length;
        var lengths = new byte[n];
        var used = new List<int>();
        for (int i = 0; i < n; i++) if (freq[i] > 0) used.Add(i);
        if (used.Count == 0) return lengths;
        if (used.Count == 1)
        {
            lengths[used[0]] = 1;
            return lengths;
        }

        // Leaves and merged nodes are each ordered by (weight, node index). A pair of queues
        // avoids sorting at every merge, while preserving deterministic tie breaking.
        int u = used.Count;
        var weight = new long[2 * u - 1];
        var left = new int[2 * u - 1];
        var right = new int[2 * u - 1];
        for (int i = 0; i < u; i++) { weight[i] = freq[used[i]]; left[i] = -1; right[i] = -1; }
        int nodeCount = u;
        var leaves = Enumerable.Range(0, u).ToArray();
        Array.Sort(leaves, (a, b) => weight[a] != weight[b] ? weight[a].CompareTo(weight[b]) : a.CompareTo(b));
        int leaf = 0, merged = u;
        int TakeSmallest()
        {
            if (leaf < leaves.Length)
            {
                int candidate = leaves[leaf];
                // Every leaf has a smaller index than every merged node.
                if (merged == nodeCount || weight[candidate] <= weight[merged])
                {
                    leaf++;
                    return candidate;
                }
            }
            return merged++;
        }
        for (int k = 1; k < u; k++)
        {
            int a = TakeSmallest();
            int b = TakeSmallest();
            weight[nodeCount] = weight[a] + weight[b];
            left[nodeCount] = a;
            right[nodeCount] = b;
            nodeCount++;
        }
        var depth = new int[nodeCount];
        var stack = new Stack<int>();
        stack.Push(nodeCount - 1);
        while (stack.Count > 0)
        {
            int i = stack.Pop();
            if (left[i] >= 0)
            {
                depth[left[i]] = depth[i] + 1;
                depth[right[i]] = depth[i] + 1;
                stack.Push(left[i]);
                stack.Push(right[i]);
            }
        }
        var lens = new int[u];
        for (int i = 0; i < u; i++) lens[i] = Math.Min(depth[i], limit);

        // Restore Kraft equality after clipping deep leaves. Avoiding overlap alone
        // can leave an incomplete tree, which independent Deflate decoders reject.
        long target = 1L << limit;
        long kraft = 0;
        foreach (var l in lens) kraft += 1L << (limit - l);
        if (kraft > target)
        {
            var counts = new int[limit + 1];
            foreach (var length in lens) counts[length]++;
            while (kraft > target)
            {
                int bits = limit - 1;
                while (counts[bits] == 0) bits--;
                // Split a shorter leaf, then remove one deepest leaf: same leaf
                // count, exactly one unit less excess, with no undershoot.
                counts[bits]--;
                counts[bits + 1] += 2;
                counts[limit]--;
                kraft--;
            }
            var order = Enumerable.Range(0, u).OrderBy(i => freq[used[i]]).ThenBy(i => i).ToArray();
            int next = 0;
            for (int bits = limit; bits >= 1; bits--)
                for (int k = 0; k < counts[bits]; k++) lens[order[next++]] = bits;
        }
        for (int k = 0; k < u; k++) lengths[used[k]] = (byte)lens[k];
        return lengths;
    }

    /// <summary>Canonical codes (already bit-reversed for LSB-first output).</summary>
    public static int[] CanonicalCodes(byte[] lengths)
    {
        Span<int> count = stackalloc int[16];
        foreach (var l in lengths) if (l > 0) count[l]++;
        Span<int> next = stackalloc int[16];
        int code = 0;
        for (int len = 1; len <= 15; len++)
        {
            code = (code + count[len - 1]) << 1;
            next[len] = code;
        }
        var codes = new int[lengths.Length];
        for (int s = 0; s < lengths.Length; s++)
        {
            int len = lengths[s];
            if (len == 0) continue;
            int c = next[len]++;
            int rev = 0;
            for (int k = 0; k < len; k++)
            {
                rev = (rev << 1) | (c & 1);
                c >>= 1;
            }
            codes[s] = rev;
        }
        return codes;
    }
}

/// <summary>Push-model deflate compressor. Feed with <c>Write</c>, then call <c>Finish</c>.</summary>
public sealed class DeflateEncoder : IDisposable
{
    internal const int Unit = 512 * 1024;
    readonly BlockEncoder _encoder;

    public DeflateEncoder(int level, IWriteStream sink)
    {
        level = Math.Clamp(level, 0, 9);
        _encoder = new BlockEncoder(sink, Unit, level == 0 ? 0 : 32768, 16,
            block => DeflateBlock.Encode(block, level));
    }

    public void Write(ReadOnlySpan<byte> data) => _encoder.Write(data);
    public void Finish() => _encoder.Finish();
    public void Dispose() => _encoder.Dispose();
}

/// <summary>Independent LZ77 parse with the previous window as a read-only dictionary.</summary>
internal sealed unsafe class DeflateBlock
{
    static readonly int[] KLengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
    static readonly int[] KLengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
    static readonly int[] KDistBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
                                       1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577];
    static readonly int[] KDistExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];
    static readonly int[] KCodeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

    /// <summary>length (3...258) -> length symbol index (0...28)</summary>
    static readonly byte[] KLengthCode = BuildLengthCode();

    static byte[] BuildLengthCode()
    {
        var t = new byte[259];
        for (int code = 0; code < 29; code++)
        {
            int lo = KLengthBase[code];
            int hi = code == 28 ? 258 : KLengthBase[code] + (1 << KLengthExtra[code]) - 1;
            for (int l = lo; l <= Math.Min(hi, 258); l++) t[l] = (byte)code;
        }
        t[258] = 28;
        return t;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static int DistCode(int d)
    {
        // distance (1...32768) -> code (0...29)
        if (d <= 4) return d - 1;
        int bits = 64 - BitOperations.LeadingZeroCount((ulong)(d - 1));
        int extra = bits - 2;
        return 2 * extra + 2 + (((d - 1) >> extra) & 1);
    }

    readonly record struct LevelConfig(int Good, int Lazy, int Nice, int Chain, bool UseLazy);

    static readonly LevelConfig[] KLevels =
    [
        new(0, 0, 0, 0, false),       // 0 store
        new(4, 4, 8, 4, false),
        new(4, 5, 16, 8, false),
        new(4, 6, 32, 32, false),
        new(4, 4, 16, 16, true),
        new(8, 16, 32, 32, true),
        new(8, 16, 128, 128, true),
        new(8, 32, 128, 256, true),
        new(32, 128, 258, 1024, true),
        new(32, 258, 258, 4096, true),
    ];

    const int WSize = 32768;
    const int WMask = WSize - 1;
    const int MinMatch = 3;
    const int MaxMatch = 258;
    const int HashBits = 15;
    const int HashSize = 1 << HashBits;
    const int MaxSymbols = 16384;

    static readonly ContextPool<DeflateBlock> Pool = new(() => new DeflateBlock(), 16);
    LevelConfig _cfg;
    readonly byte[] _bufArray = GC.AllocateArray<byte>(DeflateEncoder.Unit + WSize, pinned: true);
    readonly byte* _buf;
    int _end, _pos, _blockStart;
    /// <summary>bytes [blockStart, symEnd) are covered by recorded symbols.</summary>
    int _symEnd;
    readonly int[] _head = new int[HashSize];
    readonly int[] _prev = new int[WSize];

    readonly ushort[] _symLit = new ushort[MaxSymbols];
    readonly ushort[] _symDist = new ushort[MaxSymbols];
    int _symCount;
    readonly int[] _litFreq = new int[286];
    readonly int[] _distFreq = new int[30];

    readonly BitWriter _bits = new();

    // lazy matching state
    bool _matchAvailable;
    int _prevLength = 2;
    int _prevMatch;

    DeflateBlock() => _buf = (byte*)Unsafe.AsPointer(ref _bufArray[0]);

    public static byte[] Encode(BlockEncoder.Block block, int level)
    {
        if (level == 0 || BlockProbe.PreferStored(block.Bytes, block.History))
            return Stored(block.Bytes, block.Last);
        var worker = Pool.Rent();
        try { return worker.Compress(block, level); }
        finally { Pool.Return(worker); }
    }

    static byte[] Stored(ReadOnlySpan<byte> input, bool last)
    {
        int blocks = Math.Max(1, (input.Length + 65534) / 65535);
        byte[] bytes = GC.AllocateUninitializedArray<byte>(input.Length + 5 * blocks);
        for (int i = 0, p = 0; i < blocks; i++)
        {
            int n = Math.Min(input.Length, 65535);
            bytes[p++] = (byte)(last && i == blocks - 1 ? 1 : 0);
            bytes[p++] = (byte)n;
            bytes[p++] = (byte)(n >> 8);
            bytes[p++] = (byte)~n;
            bytes[p++] = (byte)(~n >> 8);
            input[..n].CopyTo(bytes.AsSpan(p));
            input = input[n..];
            p += n;
        }
        return bytes;
    }

    byte[] Compress(BlockEncoder.Block block, int level)
    {
        _cfg = KLevels[level];
        _bits.OutCount = 0;
        _prevLength = 2;
        _matchAvailable = false;
        _pos = _symEnd = _blockStart = block.HistoryLength;
        _end = _pos + block.Count;
        if (_pos != 0) block.History[0].CopyTo(_bufArray, 0);
        block.Bytes.CopyTo(_bufArray.AsSpan(_pos));
        // Only reachable chain links are read. Overwritten positions are always older
        // than the legal distance. No table rebasing or data movement every 32 KiB.
        Array.Fill(_head, -1);
        for (int p = 0; p < _pos && p + 2 < _end; p++) Insert(p);
        Process();
        FlushBlock(block.Last);
        if (!block.Last)
        {
            // RFC 1951 permits alignment padding only inside a stored block.
            _bits.Put(0, 3);
            _bits.AlignToByte();
            _bits.Put(0, 16);
            _bits.Put(65535, 16);
        }
        _bits.AlignToByte();
        return _bits.Out.AsSpan(0, _bits.OutCount).ToArray();
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    int Hash(int p) => ((_buf[p] << 10) ^ (_buf[p + 1] << 5) ^ _buf[p + 2]) & (HashSize - 1);

    /// <summary>Inserts position p into the hash chains; returns the previous head.</summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    int Insert(int p)
    {
        int h = Hash(p);
        int old = _head[h];
        _prev[p & WMask] = old;
        _head[h] = p;
        return old;
    }

    (int Length, int Start) LongestMatch(int startCandidate, int prevLen)
    {
        int chain = _cfg.Chain;
        if (prevLen >= _cfg.Good) chain >>= 2;
        int maxLen = Math.Min(MaxMatch, _end - _pos);
        if (maxLen <= prevLen) return (0, 0);
        int limit = Math.Max(0, _pos - WSize);
        int bestLen = prevLen;
        int bestStart = 0;
        int cand = startCandidate;
        int nice = Math.Min(_cfg.Nice, maxLen);
        byte* scan = _buf + _pos;
        ushort prefix = Unsafe.ReadUnaligned<ushort>(scan);
        ushort suffix = Unsafe.ReadUnaligned<ushort>(scan + bestLen - 1);
        while (cand >= limit && cand < _pos && chain > 0)
        {
            byte* m = _buf + cand;
            if (Unsafe.ReadUnaligned<ushort>(m + bestLen - 1) == suffix && Unsafe.ReadUnaligned<ushort>(m) == prefix)
            {
                int len = 2;
                while (len + 8 <= maxLen)
                {
                    ulong diff = Unsafe.ReadUnaligned<ulong>(m + len) ^ Unsafe.ReadUnaligned<ulong>(scan + len);
                    if (diff != 0)
                    {
                        len += BitOperations.TrailingZeroCount(diff) >> 3;
                        goto compared;
                    }
                    len += 8;
                }
                while (len < maxLen && m[len] == scan[len]) len++;
            compared:
                if (len > bestLen)
                {
                    bestLen = len;
                    bestStart = cand;
                    if (len >= nice) break;
                    suffix = Unsafe.ReadUnaligned<ushort>(scan + bestLen - 1);
                }
            }
            int next = _prev[cand & WMask];
            if (next >= cand) break;
            cand = next;
            chain--;
        }
        return bestLen > prevLen ? (bestLen, bestStart) : (0, 0);
    }

    // MARK: symbol recording

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Literal(byte b)
    {
        _symLit[_symCount] = b;
        _symDist[_symCount] = 0;
        _symCount++;
        _litFreq[b]++;
        _symEnd++;
        if (_symCount >= MaxSymbols) FlushBlock(false);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Match(int length, int distance)
    {
        _symLit[_symCount] = (ushort)length;
        _symDist[_symCount] = (ushort)distance;
        _symCount++;
        _litFreq[257 + KLengthCode[length]]++;
        _distFreq[DistCode(distance)]++;
        _symEnd += length;
        if (_symCount >= MaxSymbols) FlushBlock(false);
    }

    // MARK: LZ77 driver

    void Process()
    {
        if (_cfg.UseLazy)
        {
            while (_pos < _end)
            {
                int hashHead = -1;
                if (_end - _pos >= MinMatch) hashHead = Insert(_pos);
                int lastLen = _prevLength;
                int lastMatch = _prevMatch;
                int matchLen = 2;
                int matchStart = 0;
                if (hashHead >= 0 && lastLen < _cfg.Lazy && _pos - hashHead <= WSize)
                {
                    var r = LongestMatch(hashHead, lastLen);
                    if (r.Length >= 3)
                    {
                        matchLen = r.Length;
                        matchStart = r.Start;
                        if (matchLen == 3 && _pos - matchStart > 4096) matchLen = 2;
                    }
                }
                if (lastLen >= 3 && matchLen <= lastLen)
                {
                    int maxInsert = _pos + lastLen - 2;
                    Match(lastLen, _pos - 1 - lastMatch);
                    // positions pos ... pos+lastLen-2 are covered by the match
                    for (int p = _pos + 1; p <= maxInsert; p++)
                        if (_end - p >= MinMatch) Insert(p);
                    _pos = maxInsert + 1;
                    _matchAvailable = false;
                    _prevLength = 2;
                }
                else if (_matchAvailable)
                {
                    Literal(_buf[_pos - 1]);
                    _prevLength = matchLen;
                    _prevMatch = matchStart;
                    _pos++;
                }
                else
                {
                    _matchAvailable = true;
                    _prevLength = matchLen;
                    _prevMatch = matchStart;
                    _pos++;
                }
            }
            if (_matchAvailable)
            {
                Literal(_buf[_pos - 1]);
                _matchAvailable = false;
                _prevLength = 2;
            }
        }
        else
        {
            while (_pos < _end)
            {
                int hashHead = -1;
                if (_end - _pos >= MinMatch) hashHead = Insert(_pos);
                int len = 0, start = 0;
                if (hashHead >= 0 && _pos - hashHead <= WSize)
                    (len, start) = LongestMatch(hashHead, 2);
                if (len >= 3)
                {
                    Match(len, _pos - start);
                    int stop = _pos + len;
                    if (len <= _cfg.Lazy)
                    {
                        for (int p = _pos + 1; p < stop; p++)
                            if (_end - p >= MinMatch) Insert(p);
                    }
                    _pos = stop;
                }
                else
                {
                    Literal(_buf[_pos]);
                    _pos++;
                }
            }
        }
    }

    // MARK: block output

    void WriteStored(bool final)
    {
        int start = _blockStart;
        int stop = _symEnd;
        do
        {
            int n = Math.Min(65535, stop - start);
            bool isLast = final && start + n >= stop;
            _bits.Put(isLast ? 1 : 0, 1);
            _bits.Put(0, 2);
            _bits.AlignToByte();
            _bits.Put(n, 16);
            _bits.Put(~n & 0xFFFF, 16);
            _bits.AppendBytes(_bufArray.AsSpan(start, n));
            start += n;
        } while (start < stop);
    }

    void FlushBlock(bool final)
    {
        int rawLen = _symEnd - _blockStart;
        if (_symCount == 0 && !final)
        {
            _blockStart = _symEnd;
            return;
        }

        _litFreq[256] = 1;
        var litLens = HuffmanBuilder.Lengths(_litFreq, 15);
        var distLens = HuffmanBuilder.Lengths(_distFreq, 15);
        if (distLens.All(l => l == 0)) distLens[0] = 1;

        // extra bits are the same for fixed and dynamic coding
        long extraBits = 0;
        for (int i = 0; i < KLengthExtra.Length; i++) extraBits += _litFreq[257 + i] * KLengthExtra[i];
        for (int i = 0; i < KDistExtra.Length; i++) extraBits += _distFreq[i] * KDistExtra[i];

        // dynamic header
        int hlit = 286;
        while (hlit > 257 && litLens[hlit - 1] == 0) hlit--;
        int hdist = 30;
        while (hdist > 1 && distLens[hdist - 1] == 0) hdist--;
        var all = new byte[hlit + hdist];
        Array.Copy(litLens, all, hlit);
        Array.Copy(distLens, 0, all, hlit, hdist);
        var rle = new List<(int Sym, int Extra)>();
        int k = 0;
        while (k < all.Length)
        {
            byte l = all[k];
            int run = 1;
            while (k + run < all.Length && all[k + run] == l) run++;
            if (l == 0 && run >= 3)
            {
                int r = run;
                while (r >= 3)
                {
                    if (r >= 11) { int n = Math.Min(r, 138); rle.Add((18, n - 11)); r -= n; }
                    else { int n = Math.Min(r, 10); rle.Add((17, n - 3)); r -= n; }
                }
                for (int j = 0; j < r; j++) rle.Add((0, 0));
            }
            else if (l != 0 && run >= 4)
            {
                rle.Add((l, 0));
                int r = run - 1;
                while (r >= 3) { int n = Math.Min(r, 6); rle.Add((16, n - 3)); r -= n; }
                for (int j = 0; j < r; j++) rle.Add((l, 0));
            }
            else
            {
                for (int j = 0; j < run; j++) rle.Add((l, 0));
            }
            k += run;
        }
        var clFreq = new int[19];
        foreach (var (s, _) in rle) clFreq[s]++;
        var clLens = HuffmanBuilder.Lengths(clFreq, 7);
        int hclen = 19;
        while (hclen > 4 && clLens[KCodeLengthOrder[hclen - 1]] == 0) hclen--;

        long dynBits = 3 + 5 + 5 + 4 + 3 * hclen;
        foreach (var (s, _) in rle) dynBits += clLens[s] + (s == 16 ? 2 : s == 17 ? 3 : s == 18 ? 7 : 0);
        for (int s = 0; s < 286; s++) dynBits += (long)_litFreq[s] * litLens[s];
        for (int s = 0; s < 30; s++) dynBits += (long)_distFreq[s] * distLens[s];
        dynBits += extraBits;

        long fixedBits = 3 + extraBits;
        for (int s = 0; s < 286; s++) fixedBits += (long)_litFreq[s] * (s < 144 ? 8 : s < 256 ? 9 : s < 280 ? 7 : 8);
        for (int s = 0; s < 30; s++) fixedBits += (long)_distFreq[s] * 5;

        long storedBits = (long)rawLen * 8 + ((rawLen / 65535) + 1) * 40;

        if (storedBits <= Math.Min(dynBits, fixedBits) && rawLen > 0)
        {
            WriteStored(final);
        }
        else if (fixedBits <= dynBits)
        {
            var fl = new byte[288];
            for (int s = 0; s < 288; s++) fl[s] = (byte)(s < 144 ? 8 : s < 256 ? 9 : s < 280 ? 7 : 8);
            _bits.Put(final ? 1 : 0, 1);
            _bits.Put(1, 2);
            WriteSymbols(fl, Enumerable.Repeat((byte)5, 30).ToArray());
        }
        else
        {
            _bits.Put(final ? 1 : 0, 1);
            _bits.Put(2, 2);
            _bits.Put(hlit - 257, 5);
            _bits.Put(hdist - 1, 5);
            _bits.Put(hclen - 4, 4);
            for (int j = 0; j < hclen; j++) _bits.Put(clLens[KCodeLengthOrder[j]], 3);
            var clCodes = HuffmanBuilder.CanonicalCodes(clLens);
            foreach (var (s, extra) in rle)
            {
                _bits.Put(clCodes[s], clLens[s]);
                if (s == 16) _bits.Put(extra, 2);
                else if (s == 17) _bits.Put(extra, 3);
                else if (s == 18) _bits.Put(extra, 7);
            }
            WriteSymbols(litLens, distLens);
        }

        _symCount = 0;
        Array.Clear(_litFreq);
        Array.Clear(_distFreq);
        _blockStart = _symEnd;
    }

    void WriteSymbols(byte[] litLens, byte[] distLens)
    {
        var litCodes = HuffmanBuilder.CanonicalCodes(litLens);
        var distCodes = HuffmanBuilder.CanonicalCodes(distLens);
        for (int i = 0; i < _symCount; i++)
        {
            int v = _symLit[i];
            int d = _symDist[i];
            if (d == 0)
            {
                _bits.Put(litCodes[v], litLens[v]);
            }
            else
            {
                int lc = KLengthCode[v];
                int lbits = litLens[257 + lc];
                _bits.Put(litCodes[257 + lc] | ((v - KLengthBase[lc]) << lbits), lbits + KLengthExtra[lc]);
                int dc = DistCode(d);
                int dbits = distLens[dc];
                _bits.Put(distCodes[dc] | ((d - KDistBase[dc]) << dbits), dbits + KDistExtra[dc]);
            }
        }
        _bits.Put(litCodes[256], litLens[256]);
    }
}

/// <summary>Write stream adapter: compresses everything written to it into <c>output</c>.</summary>
public sealed class DeflateWriteStream : IWriteStream, IDisposable
{
    readonly DeflateEncoder _encoder;
    readonly CountingWriteStream _counter;

    public DeflateWriteStream(int level, IWriteStream output)
    {
        _counter = new CountingWriteStream(output);
        _encoder = new DeflateEncoder(level, _counter);
    }

    public long CompressedSize => _counter.Count;

    public void Write(ReadOnlySpan<byte> buffer) => _encoder.Write(buffer);

    public void Finish() => _encoder.Finish();
    public void Dispose() => _encoder.Dispose();
}

public static class Deflate
{
    public static byte[] Compress(byte[] data, int level = 6)
    {
        if (data.Length <= DeflateEncoder.Unit)
            return DeflateBlock.Encode(new(data, data.Length, [], true), Math.Clamp(level, 0, 9));
        var out_ = new MemoryWriteStream();
        using var enc = new DeflateEncoder(level, out_);
        enc.Write(data);
        enc.Finish();
        return out_.Data;
    }
}
