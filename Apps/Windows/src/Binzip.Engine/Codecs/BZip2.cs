// SPDX-License-Identifier: MIT
// BinzipEngine - bzip2 decoder and encoder, written from the format description.
// Decoder: Burrows-Wheeler + MTF + Huffman, concatenated streams, block and stream CRCs.
// Encoder: RLE1, BWT (cyclic prefix doubling), MTF with RUNA/RUNB zero runs, and up to six
// Huffman tables refined over four passes.

using System.Runtime.CompilerServices;

namespace Binzip.Engine;

/// <summary>MSB-first bit reader over a read stream.</summary>
internal sealed class MsbBitReader
{
    readonly IReadStream _input;
    readonly byte[] _buf = new byte[64 * 1024];
    int _pos, _end;
    ulong _acc;
    int _count;
    public bool Exhausted { get; private set; }

    public MsbBitReader(IReadStream input) => _input = input;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    bool TryFill(int n)
    {
        while (_count < n)
        {
            if (_pos == _end)
            {
                _end = _input.Read(_buf);
                _pos = 0;
                if (_end == 0)
                {
                    Exhausted = true;
                    return false;
                }
            }
            _acc = (_acc << 8) | _buf[_pos++];
            _count += 8;
        }
        return true;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Fill(int n)
    {
        if (!TryFill(n)) throw new ArchiveException(ArchiveErrorCode.Truncated, "bzip2 stream");
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint Bits(int n)
    {
        Fill(n);
        _count -= n;
        return (uint)((_acc >> _count) & ((1UL << n) - 1));
    }

    public bool Bit() => Bits(1) == 1;

    /// <summary>Peeks up to n bits, padding with zeros at the end of input.</summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint Peek(int n)
    {
        if (!TryFill(n))
        {
            if (_count == 0) throw new ArchiveException(ArchiveErrorCode.Truncated, "bzip2 stream");
            int pad = n - _count;
            return (uint)((_acc << pad) & ((1UL << n) - 1));
        }
        return (uint)((_acc >> (_count - n)) & ((1UL << n) - 1));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Consume(int n)
    {
        if (_count < n) Fill(n);
        _count -= n;
    }

    public void AlignToByte() => _count -= _count % 8;

    /// <summary>True if no more input exists after the current position.</summary>
    public bool AtEnd()
    {
        if (_count >= 8) return false;
        if (_pos < _end) return false;
        _end = _input.Read(_buf);
        _pos = 0;
        return _end == 0;
    }
}

public enum BZip2Variant
{
    Standard,
    /// <summary>
    /// ALZip's variant: no stream header, 32-bit "DLZ\x01" block markers without block CRC or
    /// randomisation bit, and a bit-aligned "DLZ\x02" end marker without stream CRC.
    /// </summary>
    Alz,
}

public sealed class BZip2DecodeStream : IReadStream
{
    readonly MsbBitReader _br;
    readonly BZip2Variant _variant;
    int _blockSize100k;
    uint[] _tt = [];
    uint _streamCrc;
    bool _finished, _started;

    // output state of the current block
    int _blockLength;
    uint _tPos;
    int _produced;
    int _lastByte = -1;
    int _runCount;
    int _pendingRun;
    byte _pendingByte;
    Crc32BZip2 _blockCrc = Crc32BZip2.Create();
    uint _expectedBlockCrc;
    bool _inBlock;

    public BZip2DecodeStream(IReadStream input, BZip2Variant variant = BZip2Variant.Standard)
    {
        _br = new MsbBitReader(input);
        _variant = variant;
    }

    void ReadStreamHeader()
    {
        uint b = _br.Bits(8), z = _br.Bits(8), h = _br.Bits(8), level = _br.Bits(8);
        if (b != 0x42 || z != 0x5A || h != 0x68 || level < 0x31 || level > 0x39)
            throw ArchiveException.Corrupt("not a bzip2 stream");
        _blockSize100k = (int)(level - 0x30);
        if (_tt.Length < _blockSize100k * 100_000) _tt = new uint[_blockSize100k * 100_000];
        _streamCrc = 0;
    }

    /// <summary>Reads the next block; returns false at the end of all streams.</summary>
    bool NextBlock()
    {
        if (!_started)
        {
            _started = true;
            if (_variant == BZip2Variant.Alz)
            {
                _blockSize100k = 9;
                _tt = new uint[900_000];
            }
            else ReadStreamHeader();
        }
        if (_variant == BZip2Variant.Alz)
        {
            uint marker = _br.Bits(32);
            if (marker == 0x444C5A01)
            {
                DecodeBlock();
                return true;
            }
            if (marker == 0x444C5A02) return false;
            throw ArchiveException.Corrupt("bad ALZ bzip2 block marker");
        }
        while (true)
        {
            uint magicHi = _br.Bits(24);
            uint magicLo = _br.Bits(24);
            if (magicHi == 0x314159 && magicLo == 0x265359)
            {
                DecodeBlock();
                return true;
            }
            if (magicHi == 0x177245 && magicLo == 0x385090)
            {
                uint stored = _br.Bits(32);
                if (stored != _streamCrc) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "bzip2 stream CRC");
                _br.AlignToByte();
                // concatenated stream?
                if (_br.AtEnd()) return false;
                uint peek;
                try { peek = _br.Peek(8); } catch (ArchiveException) { return false; }
                if (peek != 0x42) return false;
                ReadStreamHeader();
                continue;
            }
            throw ArchiveException.Corrupt("bad bzip2 block magic");
        }
    }

    void DecodeBlock()
    {
        if (_variant == BZip2Variant.Standard)
        {
            _expectedBlockCrc = _br.Bits(32);
            if (_br.Bit()) throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, "randomised bzip2 blocks");
        }
        int origPtr = (int)_br.Bits(24);

        // symbol map
        uint used16 = _br.Bits(16);
        var seqToUnseq = new List<byte>();
        for (int i = 0; i < 16; i++)
        {
            if ((used16 & (0x8000u >> i)) == 0) continue;
            uint bits16 = _br.Bits(16);
            for (int j = 0; j < 16; j++)
                if ((bits16 & (0x8000u >> j)) != 0) seqToUnseq.Add((byte)(i * 16 + j));
        }
        if (seqToUnseq.Count == 0) throw ArchiveException.Corrupt("bzip2 empty symbol map");
        int alphaSize = seqToUnseq.Count + 2;

        int nGroups = (int)_br.Bits(3);
        if (nGroups is < 2 or > 6) throw ArchiveException.Corrupt("bzip2 group count");
        int nSelectors = (int)_br.Bits(15);
        if (nSelectors < 1) throw ArchiveException.Corrupt("bzip2 selectors");
        var mtfGroups = new List<byte>();
        for (int i = 0; i < nGroups; i++) mtfGroups.Add((byte)i);
        var selectors = new byte[nSelectors];
        for (int i = 0; i < nSelectors; i++)
        {
            int j = 0;
            while (_br.Bit())
            {
                j++;
                if (j >= nGroups) throw ArchiveException.Corrupt("bzip2 selector");
            }
            byte v = mtfGroups[j];
            mtfGroups.RemoveAt(j);
            mtfGroups.Insert(0, v);
            selectors[i] = v;
        }

        // code lengths and decoding tables per group
        var limits = new int[nGroups][];
        var bases = new int[nGroups][];
        var perms = new int[nGroups][];
        var minLens = new int[nGroups];
        for (int t = 0; t < nGroups; t++)
        {
            var lens = new int[alphaSize];
            int curr = (int)_br.Bits(5);
            for (int s = 0; s < alphaSize; s++)
            {
                while (true)
                {
                    if (curr is < 1 or > 20) throw ArchiveException.Corrupt("bzip2 code length");
                    if (!_br.Bit()) break;
                    curr += _br.Bit() ? -1 : 1;
                }
                lens[s] = curr;
            }
            int minLen = lens.Min(), maxLen = lens.Max();
            var perm = new List<int>();
            for (int l = minLen; l <= maxLen; l++)
                for (int s = 0; s < alphaSize; s++)
                    if (lens[s] == l) perm.Add(s);
            var limit = new int[22];
            Array.Fill(limit, -1);
            var bse = new int[22];
            var count = new int[22];
            foreach (var l in lens) count[l]++;
            int code = 0, idx = 0;
            for (int l = minLen; l <= maxLen; l++)
            {
                bse[l] = idx - code;     // perm index = code + base[l]
                code += count[l];
                idx += count[l];
                limit[l] = code - 1;
                code <<= 1;
            }
            limits[t] = limit; bases[t] = bse; perms[t] = perm.ToArray(); minLens[t] = minLen;
        }

        // MTF / RLE2 decoding
        var mtf = new byte[seqToUnseq.Count];
        for (int i = 0; i < mtf.Length; i++) mtf[i] = (byte)i;
        var unzftab = new int[256];
        int limitTT = _blockSize100k * 100_000;
        var tt = _tt;
        int cnt = 0;
        int groupPos = 0;
        int selIdx = -1;
        int g = 0;
        int runLength = 0;
        int runBit = 1;
        int eob = alphaSize - 1;

        while (true)
        {
            // decode symbol
            if (groupPos == 0)
            {
                selIdx++;
                if (selIdx >= nSelectors) throw ArchiveException.Corrupt("bzip2 selector overflow");
                g = selectors[selIdx];
                groupPos = 50;
            }
            groupPos--;
            int len = minLens[g];
            int c = (int)_br.Peek(len);
            var lim = limits[g];
            while (len <= 20 && c > lim[len])
            {
                len++;
                if (len > 20) break;
                c = (int)_br.Peek(len);
            }
            if (len > 20) throw ArchiveException.Corrupt("bzip2 Huffman code");
            _br.Consume(len);
            int pi = c + bases[g][len];
            if (pi < 0 || pi >= perms[g].Length) throw ArchiveException.Corrupt("bzip2 Huffman index");
            int sym = perms[g][pi];

            if (sym <= 1)
            { // RUNA / RUNB
                runLength += (sym + 1) * runBit;
                runBit <<= 1;
                if (runLength > limitTT) throw ArchiveException.Corrupt("bzip2 run too long");
                continue;
            }
            if (runLength > 0)
            {
                byte rb = seqToUnseq[mtf[0]];
                if (cnt + runLength > limitTT) throw ArchiveException.Corrupt("bzip2 block overflow");
                unzftab[rb] += runLength;
                for (int r = 0; r < runLength; r++) tt[cnt++] = rb;
                runLength = 0;
                runBit = 1;
            }
            if (sym == eob) break;
            int k = sym - 1;
            if (k >= mtf.Length) throw ArchiveException.Corrupt("bzip2 MTF index");
            byte v = mtf[k];
            Array.Copy(mtf, 0, mtf, 1, k);
            mtf[0] = v;
            byte b = seqToUnseq[v];
            if (cnt >= limitTT) throw ArchiveException.Corrupt("bzip2 block overflow");
            unzftab[b]++;
            tt[cnt++] = b;
        }
        if (origPtr >= cnt) throw ArchiveException.Corrupt("bzip2 origPtr");

        // inverse BWT
        var cftab = new int[257];
        for (int i = 0; i < 256; i++) cftab[i + 1] = cftab[i] + unzftab[i];
        for (int i = 0; i < cnt; i++)
        {
            int b = (int)(tt[i] & 0xFF);
            tt[cftab[b]] |= (uint)i << 8;
            cftab[b]++;
        }
        _blockLength = cnt;
        _tPos = tt[origPtr] >> 8;
        _produced = 0;
        _lastByte = -1;
        _runCount = 0;
        _pendingRun = 0;
        _blockCrc = Crc32BZip2.Create();
        _inBlock = true;
    }

    void EndBlock()
    {
        if (_variant == BZip2Variant.Alz)
        {
            _inBlock = false;
            return;
        }
        if (_blockCrc.Value != _expectedBlockCrc) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "bzip2 block CRC");
        _streamCrc = ((_streamCrc << 1) | (_streamCrc >> 31)) ^ _expectedBlockCrc;
        _inBlock = false;
    }

    public int Read(Span<byte> out_)
    {
        int n = 0;
        var tt = _tt;
        while (n < out_.Length)
        {
            if (_pendingRun > 0)
            {
                out_[n++] = _pendingByte;
                _blockCrc.UpdateByte(_pendingByte);
                _pendingRun--;
                continue;
            }
            if (!_inBlock)
            {
                if (_finished) break;
                if (!NextBlock())
                {
                    _finished = true;
                    break;
                }
                tt = _tt;
                continue;
            }
            if (_produced >= _blockLength)
            {
                EndBlock();
                continue;
            }
            // next byte from the BWT
            uint entry = tt[_tPos];
            byte b = (byte)(entry & 0xFF);
            _tPos = entry >> 8;
            _produced++;
            // RLE1: four equal bytes are followed by a repeat count
            if (_runCount == 4)
            {
                _pendingRun = b;
                _pendingByte = (byte)_lastByte;
                _runCount = 0;
                _lastByte = -1;
                continue;
            }
            if (b == _lastByte) _runCount++;
            else
            {
                _runCount = 1;
                _lastByte = b;
            }
            out_[n++] = b;
            _blockCrc.UpdateByte(b);
        }
        return n;
    }
}

/// <summary>MSB-first bit writer.</summary>
internal sealed class MsbBitWriter
{
    public byte[] Out = new byte[1 << 17];
    public int OutCount;
    ulong _acc;
    int _count;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Put(uint value, int bits)
    {
        _acc = (_acc << bits) | (value & ((1UL << bits) - 1));
        _count += bits;
        while (_count >= 8)
        {
            _count -= 8;
            if (OutCount == Out.Length) Array.Resize(ref Out, Out.Length * 2);
            Out[OutCount++] = (byte)(_acc >> _count);
        }
    }

    public void FlushToByte()
    {
        if (_count > 0)
        {
            if (OutCount == Out.Length) Array.Resize(ref Out, Out.Length * 2);
            Out[OutCount++] = (byte)(_acc << (8 - _count));
            _count = 0;
        }
        _acc = 0;
    }
}

/// <summary>Compresses everything written to it into a bzip2 stream on <c>output</c>. Call <c>Finish()</c>.</summary>
public sealed class BZip2WriteStream : IWriteStream
{
    readonly IWriteStream _output;
    readonly int _level;
    readonly int _blockLimit;
    readonly byte[] _block;
    int _blockCount;
    Crc32BZip2 _blockCrc = Crc32BZip2.Create();
    uint _combinedCrc;
    int _runByte = -1;
    int _runLength;
    readonly MsbBitWriter _bits = new();
    bool _finished;

    public BZip2WriteStream(IWriteStream output, int level)
    {
        _output = output;
        _level = Math.Clamp(level, 1, 9);
        _blockLimit = _level * 100_000 - 19;
        _block = new byte[_blockLimit + 8];
        _bits.Put(0x42, 8); _bits.Put(0x5A, 8); _bits.Put(0x68, 8); _bits.Put((uint)(0x30 + _level), 8);
    }

    public void Write(ReadOnlySpan<byte> buffer)
    {
        foreach (var b in buffer)
        {
            if (b == _runByte && _runLength < 255) _runLength++;
            else
            {
                FlushRun();
                _runByte = b;
                _runLength = 1;
            }
        }
    }

    /// <summary>RLE1: runs of 4..255 equal bytes become 4 bytes plus a count byte.</summary>
    void FlushRun()
    {
        if (_runByte < 0) return;
        if (_blockCount + 5 > _blockLimit) CompressBlock();
        byte b = (byte)_runByte;
        for (int i = 0; i < _runLength; i++) _blockCrc.UpdateByte(b);
        if (_runLength < 4)
        {
            for (int i = 0; i < _runLength; i++) _block[_blockCount++] = b;
        }
        else
        {
            _block[_blockCount++] = b; _block[_blockCount++] = b; _block[_blockCount++] = b; _block[_blockCount++] = b;
            _block[_blockCount++] = (byte)(_runLength - 4);
        }
        _runByte = -1;
        _runLength = 0;
    }

    public void Finish()
    {
        if (_finished) return;
        FlushRun();
        if (_blockCount > 0) CompressBlock();
        _bits.Put(0x177245, 24); _bits.Put(0x385090, 24);
        _bits.Put(_combinedCrc, 32);
        _bits.FlushToByte();
        Emit();
        _finished = true;
    }

    void Emit()
    {
        if (_bits.OutCount > 0)
        {
            _output.Write(_bits.Out.AsSpan(0, _bits.OutCount));
            _bits.OutCount = 0;
        }
    }

    /// <summary>Sorted rotation start positions (cyclic prefix doubling with counting sorts).</summary>
    internal static int[] SortRotations(ReadOnlySpan<byte> data)
    {
        int n = data.Length;
        var sa = new int[n];
        var rank = new int[n];
        var tmp = new int[n];
        var cnt = new int[Math.Max(256, n) + 1];

        foreach (var b in data) cnt[b + 1]++;
        for (int i = 0; i < 256; i++) cnt[i + 1] += cnt[i];
        for (int i = 0; i < n; i++) sa[cnt[data[i]]++] = i;
        int classes = 0;
        for (int j = 0; j < n; j++)
        {
            if (j > 0 && data[sa[j]] != data[sa[j - 1]]) classes++;
            rank[sa[j]] = classes;
        }
        classes++;

        int k = 1;
        while (classes < n && k < n)
        {
            // order by second key: position p = sa[j] - k
            for (int j = 0; j < n; j++)
            {
                int p = sa[j] - k;
                if (p < 0) p += n;
                tmp[j] = p;
            }
            // stable counting sort by first key
            Array.Clear(cnt, 0, classes + 1);
            for (int i = 0; i < n; i++) cnt[rank[i] + 1]++;
            for (int i = 0; i < classes; i++) cnt[i + 1] += cnt[i];
            for (int j = 0; j < n; j++)
            {
                int p = tmp[j];
                sa[cnt[rank[p]]++] = p;
            }
            // new ranks
            var newRank = tmp;
            int c = 0;
            newRank[sa[0]] = 0;
            for (int j = 1; j < n; j++)
            {
                int a = sa[j], b = sa[j - 1];
                int a2 = a + k, b2 = b + k;
                if (a2 >= n) a2 -= n;
                if (b2 >= n) b2 -= n;
                if (rank[a] != rank[b] || rank[a2] != rank[b2]) c++;
                newRank[a] = c;
            }
            tmp = rank;
            rank = newRank;
            classes = c + 1;
            k <<= 1;
        }
        return sa;
    }

    void CompressBlock()
    {
        int n = _blockCount;
        var block = _block.AsSpan(0, n);
        uint crc = _blockCrc.Value;
        _combinedCrc = ((_combinedCrc << 1) | (_combinedCrc >> 31)) ^ crc;

        // BWT
        var sa = SortRotations(block);
        int origPtr = 0;
        var last = new byte[n];
        for (int j = 0; j < n; j++)
        {
            int s = sa[j];
            if (s == 0) origPtr = j;
            last[j] = block[s == 0 ? n - 1 : s - 1];
        }

        // symbol map
        var inUse = new bool[256];
        foreach (var b in block) inUse[b] = true;
        var seqOf = new int[256];
        int nInUse = 0;
        for (int i = 0; i < 256; i++) if (inUse[i]) seqOf[i] = nInUse++;
        int alphaSize = nInUse + 2;
        int eob = nInUse + 1;

        // MTF + RUNA/RUNB
        var mtf = new int[nInUse];
        for (int i = 0; i < nInUse; i++) mtf[i] = i;
        var symbols = new ushort[n + 1 + n / 2 + 8];
        int symCount = 0;
        var freq = new int[alphaSize];
        int zPend = 0;
        void FlushZeros()
        {
            if (zPend <= 0) return;
            zPend--;
            while (true)
            {
                ushort s = (ushort)((zPend & 1) != 0 ? 1 : 0);
                symbols[symCount++] = s;
                freq[s]++;
                if (zPend < 2) break;
                zPend = (zPend - 2) / 2;
            }
            zPend = 0;
        }
        foreach (var b in last)
        {
            int seq = seqOf[b];
            if (mtf[0] == seq)
            {
                zPend++;
                continue;
            }
            FlushZeros();
            int j = 1;
            while (mtf[j] != seq) j++;
            Array.Copy(mtf, 0, mtf, 1, j);
            mtf[0] = seq;
            symbols[symCount++] = (ushort)(j + 1);
            freq[j + 1]++;
        }
        FlushZeros();
        symbols[symCount++] = (ushort)eob;
        freq[eob]++;

        // Huffman tables
        int nMTF = symCount;
        int nGroups = nMTF < 200 ? 2 : nMTF < 600 ? 3 : nMTF < 1200 ? 4 : nMTF < 2400 ? 5 : 6;
        var lens = new byte[nGroups][];
        for (int t = 0; t < nGroups; t++) lens[t] = new byte[alphaSize];
        // initial tables: contiguous symbol ranges with roughly equal frequency
        int remaining = nMTF;
        int gs = 0;
        for (int t = 0; t < nGroups; t++)
        {
            int target = remaining / (nGroups - t);
            int ge = gs - 1;
            int acc = 0;
            while (acc < target && ge < alphaSize - 1)
            {
                ge++;
                acc += freq[ge];
            }
            for (int v = 0; v < alphaSize; v++) lens[t][v] = (byte)((v >= gs && v <= ge) ? 0 : 15);
            gs = ge + 1;
            remaining -= acc;
        }

        int nSelectors = (nMTF + 49) / 50;
        var selectors = new byte[nSelectors];
        for (int iter = 0; iter < 4; iter++)
        {
            var rfreq = new int[nGroups][];
            for (int t = 0; t < nGroups; t++) rfreq[t] = new int[alphaSize];
            int start = 0, sel = 0;
            while (start < nMTF)
            {
                int end = Math.Min(start + 50, nMTF);
                int best = 0;
                int bestCost = int.MaxValue;
                for (int t = 0; t < nGroups; t++)
                {
                    int cost = 0;
                    var lt = lens[t];
                    for (int i = start; i < end; i++) cost += lt[symbols[i]];
                    if (cost < bestCost) { bestCost = cost; best = t; }
                }
                selectors[sel++] = (byte)best;
                for (int i = start; i < end; i++) rfreq[best][symbols[i]]++;
                start = end;
            }
            for (int t = 0; t < nGroups; t++)
            {
                // every symbol needs a code (lengths 1...17)
                var f = new int[alphaSize];
                for (int i = 0; i < alphaSize; i++) f[i] = rfreq[t][i] + 1;
                lens[t] = HuffmanBuilder.Lengths(f, 17);
            }
        }

        // canonical codes (MSB-first, ordered by length then symbol)
        var codes = new uint[nGroups][];
        for (int t = 0; t < nGroups; t++)
        {
            codes[t] = new uint[alphaSize];
            int minLen = lens[t].Min(), maxLen = lens[t].Max();
            uint vec = 0;
            for (int l = minLen; l <= maxLen; l++)
            {
                for (int s = 0; s < alphaSize; s++)
                    if (lens[t][s] == l) codes[t][s] = vec++;
                vec <<= 1;
            }
        }

        // block header
        _bits.Put(0x314159, 24); _bits.Put(0x265359, 24);
        _bits.Put(crc, 32);
        _bits.Put(0, 1);
        _bits.Put((uint)origPtr, 24);
        uint used16 = 0;
        for (int i = 0; i < 16; i++)
        {
            for (int j = 0; j < 16; j++)
                if (inUse[i * 16 + j]) { used16 |= 0x8000u >> i; break; }
        }
        _bits.Put(used16, 16);
        for (int i = 0; i < 16; i++)
        {
            if ((used16 & (0x8000u >> i)) == 0) continue;
            uint w = 0;
            for (int j = 0; j < 16; j++) if (inUse[i * 16 + j]) w |= 0x8000u >> j;
            _bits.Put(w, 16);
        }
        _bits.Put((uint)nGroups, 3);
        _bits.Put((uint)nSelectors, 15);
        var order = new List<byte>();
        for (int i = 0; i < nGroups; i++) order.Add((byte)i);
        foreach (var s in selectors)
        {
            int j = order.IndexOf(s);
            for (int x = 0; x < j; x++) _bits.Put(1, 1);
            _bits.Put(0, 1);
            order.RemoveAt(j);
            order.Insert(0, s);
        }
        for (int t = 0; t < nGroups; t++)
        {
            int curr = lens[t][0];
            _bits.Put((uint)curr, 5);
            for (int s = 0; s < alphaSize; s++)
            {
                int l = lens[t][s];
                while (curr < l) { _bits.Put(2, 2); curr++; }
                while (curr > l) { _bits.Put(3, 2); curr--; }
                _bits.Put(0, 1);
            }
        }
        // symbols
        for (int i = 0; i < symCount; i++)
        {
            int t = selectors[i / 50];
            int s = symbols[i];
            _bits.Put(codes[t][s], lens[t][s]);
            if (_bits.OutCount > 1 << 16) Emit();
        }
        Emit();

        _blockCount = 0;
        _blockCrc = Crc32BZip2.Create();
    }
}

public static class BZip2
{
    public static byte[] Compress(byte[] data, int level = 9)
    {
        var sink = new MemoryWriteStream();
        var w = new BZip2WriteStream(sink, level);
        w.Write(data);
        w.Finish();
        return sink.Data;
    }
}
