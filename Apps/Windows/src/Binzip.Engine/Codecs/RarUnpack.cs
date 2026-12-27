// SPDX-License-Identifier: MIT
// BinzipEngine - RAR LZ decoders: the RAR 5.0 algorithm and the RAR 2.9/3.x ("v29") algorithm.
// Written from public descriptions of the bitstreams and black-box analysis of archives made
// by RARLAB's own tools; no unrar code was used. Read only: RAR's license does not allow
// building a compatible compressor from this knowledge, and Binzip does not try to.
//
// Both formats are MSB-first bitstreams of canonical Huffman codes over a sliding window,
// optionally followed by post-processing filters (E8/E9 call translation, delta, ARM) applied
// to ranges of the output. RAR 3.x PPMd text blocks use the shared PPMd var.H model
// (Ppmd7.cs) with RAR's range coder. Custom RarVM programs are reported as unsupported.

using System.Buffers.Binary;
using System.Runtime.CompilerServices;

namespace Binzip.Engine;

// MARK: - Bit input

/// <summary>
/// MSB-first bit reader over a byte stream. Reading past the end yields zero bits; callers
/// check <see cref="Overrun"/> to detect truncated input.
/// </summary>
internal sealed class RarBitInput
{
    readonly IReadStream _src;
    readonly byte[] _buf = new byte[64 * 1024];
    int _bufPos, _bufLen;
    ulong _bits;     // next bit is bit 63
    int _count;      // valid bits in _bits
    bool _eof;
    long _loadedBytes;
    /// <summary>Bits consumed so far.</summary>
    public long Position { get; private set; }

    public RarBitInput(IReadStream src) => _src = src;

    /// <summary>True once more bits were consumed than the input holds.</summary>
    public bool Overrun => _eof && Position > _loadedBytes * 8;

    /// <summary>True when every real input bit has been consumed.</summary>
    public bool Exhausted
    {
        get
        {
            if (!_eof && _bufPos == _bufLen && _count == 0) Refill();
            return _eof && Position >= _loadedBytes * 8;
        }
    }

    void Refill()
    {
        _bufLen = _src.Read(_buf);
        _bufPos = 0;
        if (_bufLen == 0) _eof = true;
    }

    void Fill()
    {
        while (_count <= 56)
        {
            if (_bufPos == _bufLen)
            {
                if (_eof)
                {
                    _count = 64; // zero padding
                    return;
                }
                Refill();
                if (_bufLen == 0) { _count = 64; return; }
            }
            _bits |= (ulong)_buf[_bufPos++] << (56 - _count);
            _loadedBytes++;
            _count += 8;
        }
    }

    /// <summary>Next <paramref name="n"/> bits (1...32) without consuming them.</summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint Peek(int n)
    {
        if (_count < n) Fill();
        return (uint)(_bits >> (64 - n));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Skip(int n)
    {
        if (_count < n) Fill();
        _bits = n == 64 ? 0 : _bits << n;
        _count -= n;
        Position += n;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public uint Read(int n)
    {
        if (n == 0) return 0;
        uint v = Peek(n);
        Skip(n);
        return v;
    }

    public ulong ReadWide(int n)
    {
        if (n <= 32) return Read(n);
        ulong hi = Read(n - 32);
        return (hi << 32) | Read(32);
    }

    public void AlignToByte()
    {
        int r = (int)(Position & 7);
        if (r != 0) Skip(8 - r);
    }

    /// <summary>Skips forward to an absolute bit position.</summary>
    public void SkipToBit(long target)
    {
        long left = target - Position;
        if (left < 0) throw ArchiveException.Corrupt("RAR block overlaps the next one");
        while (left > 0)
        {
            int n = (int)Math.Min(left, 32);
            Skip(n);
            left -= n;
        }
    }
}

// MARK: - Canonical Huffman decoder

internal sealed class RarHuffman
{
    const int QuickBits = 10;
    readonly ushort[] _quick = new ushort[1 << QuickBits]; // sym << 4 | len
    readonly uint[] _limit = new uint[17];   // exclusive, 16 bit left justified
    readonly uint[] _first = new uint[17];
    readonly int[] _offset = new int[17];
    ushort[] _symbols = [];
    public bool IsEmpty { get; private set; } = true;

    public void Build(ReadOnlySpan<byte> lengths)
    {
        Span<int> counts = stackalloc int[16];
        foreach (var l in lengths)
        {
            if (l == 0) continue;
            if (l >= 16) throw ArchiveException.Corrupt("RAR Huffman length");
            counts[l]++;
        }
        Span<int> next = stackalloc int[17];
        int total = 0;
        for (int l = 1; l < 16; l++)
        {
            _offset[l] = total;
            next[l] = total;
            total += counts[l];
        }
        _symbols = new ushort[total];
        for (int i = 0; i < lengths.Length; i++)
        {
            int l = lengths[i];
            if (l > 0) _symbols[next[l]++] = (ushort)i;
        }
        uint code = 0;
        for (int l = 1; l < 16; l++)
        {
            _first[l] = code;
            code += (uint)counts[l] << (16 - l);
            if (code > 0x10000) throw ArchiveException.Corrupt("RAR Huffman table oversubscribed");
            _limit[l] = code;
        }
        _limit[16] = code;
        IsEmpty = total == 0;
        Array.Clear(_quick);
        for (int l = 1; l <= QuickBits; l++)
        {
            for (int k = 0; k < counts[l]; k++)
            {
                ushort sym = _symbols[_offset[l] + k];
                uint c = (_first[l] + ((uint)k << (16 - l))) >> (16 - QuickBits);
                int span = 1 << (QuickBits - l);
                for (int j = 0; j < span; j++) _quick[c + j] = (ushort)((sym << 4) | l);
            }
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public int Decode(RarBitInput input)
    {
        uint v = input.Peek(16);
        ushort q = _quick[v >> (16 - QuickBits)];
        if (q != 0)
        {
            input.Skip(q & 15);
            return q >> 4;
        }
        for (int l = QuickBits + 1; l < 16; l++)
        {
            if (v >= _limit[l]) continue;
            input.Skip(l);
            int idx = _offset[l] + (int)((v - _first[l]) >> (16 - l));
            if (idx >= _symbols.Length) break;
            return _symbols[idx];
        }
        throw ArchiveException.Corrupt("invalid RAR Huffman code");
    }
}

// MARK: - Shared window, output and filter engine

internal abstract record RarFilterKind
{
    public sealed record Delta(int Channels) : RarFilterKind;
    /// <param name="Wrap">RAR 5.0 reduces the offset modulo 16 MB.</param>
    public sealed record E8(bool E9, bool Wrap) : RarFilterKind;
    public sealed record Arm : RarFilterKind;
    /// <summary>RAR 3.x adaptive linear predictor.</summary>
    public sealed record Audio(int Channels) : RarFilterKind;
    /// <summary>RAR 3.x true color predictor.</summary>
    public sealed record Rgb(int Width, int PosR) : RarFilterKind;
}

internal abstract class RarUnpacker : IDisposable
{
    protected sealed record Filter(long Start, int Length, RarFilterKind Kind);

    public readonly int WindowSize;
    protected readonly int Mask;
    protected readonly byte[] Window;

    /// <summary>Absolute number of bytes decoded into the window.</summary>
    protected long UnpPos;
    /// <summary>Absolute number of bytes handed to the consumer.</summary>
    long _wrPos;
    long _fileStart;
    protected long FileEnd { get; private set; } = long.MaxValue;
    protected readonly List<Filter> Filters = [];
    byte[] _filtered = [];
    int _filteredPos;
    protected RarBitInput Input = null!;
    /// <summary>The decoder saw the end of the current file's data.</summary>
    protected bool FileDone;
    bool _started;
    bool _disposed;

    /// <summary>
    /// <paramref name="dictionarySize"/> is the archive's window; <paramref name="totalHint"/> (sum of the sizes
    /// that will be decoded with this window, -1 = unknown) keeps the allocation small for small files.
    /// </summary>
    protected RarUnpacker(long dictionarySize, long totalHint)
    {
        long maxFilter = 8 << 20;
        long want = Math.Max(dictionarySize, maxFilter);
        if (totalHint >= 0) want = Math.Min(want, totalHint + 16);
        want = Math.Max(want, 1 << 16);
        long size = 1 << 16;
        while (size < want) size <<= 1;
        if (size > 1L << 30) throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, "RAR dictionary larger than 1 GB");
        WindowSize = (int)size;
        Mask = WindowSize - 1;
        Window = new byte[WindowSize];
    }

    // Subclass hooks.
    protected virtual void ResetState() { }
    protected virtual void BeginFile() { }
    protected virtual void FinishPreviousFile() { }
    protected abstract void DecodeMore(long target);

    // Recovery owns a decoder for one candidate. Ordinary entry streams may
    // share a solid decoder, so their reader decides when to release it.
    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        DisposeResources();
    }

    protected virtual void DisposeResources() { }

    /// <summary>Finishes the current member before starting a solid continuation.</summary>
    public void FinishFile()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (!_started) return;
        if (_wrPos != UnpPos || (FileEnd != long.MaxValue && _wrPos != FileEnd))
            throw new ArchiveException(ArchiveErrorCode.Corrupted, "solid RAR stream out of sync");
        FinishPreviousFile();
    }

    /// <summary>Starts a file. Call <see cref="FinishFile"/> first for a solid continuation.</summary>
    public void StartFile(IReadStream packed, long size, bool solid)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        _started = true;
        if (!solid)
        {
            ResetState();
            Filters.Clear();
        }
        UnpPos = _wrPos;  // drop anything decoded past the previous file
        _filtered = [];
        _filteredPos = 0;
        _fileStart = _wrPos;
        FileEnd = size >= 0 ? _fileStart + size : long.MaxValue;
        Input = new RarBitInput(packed);
        FileDone = false;
        BeginFile();
    }

    /// <summary>Reads decoded bytes of the current file.</summary>
    public int Read(Span<byte> buffer)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (buffer.Length == 0) return 0;
        while (true)
        {
            if (_filteredPos < _filtered.Length)
            {
                int k = Math.Min(buffer.Length, _filtered.Length - _filteredPos);
                _filtered.AsSpan(_filteredPos, k).CopyTo(buffer);
                _filteredPos += k;
                return k;
            }
            if (_wrPos >= FileEnd) return 0;
            // Drop filters that start inside data already written (malformed or chained).
            while (Filters.Count > 0 && Filters[0].Start < _wrPos) Filters.RemoveAt(0);
            long limit = Math.Min(UnpPos, FileEnd);
            if (Filters.Count > 0)
            {
                var f = Filters[0];
                if (f.Start == _wrPos)
                {
                    if (UnpPos >= f.Start + f.Length)
                    {
                        RunFilters();
                        continue;
                    }
                    limit = _wrPos;
                }
                else limit = Math.Min(limit, f.Start);
            }
            if (_wrPos < limit)
            {
                int idx = (int)(_wrPos & Mask);
                int n = (int)Math.Min(Math.Min(buffer.Length, limit - _wrPos), WindowSize - idx);
                Window.AsSpan(idx, n).CopyTo(buffer);
                _wrPos += n;
                return n;
            }
            if (FileDone)
            {
                if (FileEnd == long.MaxValue && Filters.Count == 0) { FileEnd = _wrPos; return 0; }
                throw new ArchiveException(ArchiveErrorCode.Truncated, "RAR data ends early");
            }
            long target = _wrPos + Math.Max(buffer.Length, 1 << 16);
            if (Filters.Count > 0 && Filters[0].Start == _wrPos) target = Math.Max(target, Filters[0].Start + Filters[0].Length);
            target = Math.Min(target, FileEnd);
            DecodeMore(target);
            if (UnpPos - _wrPos > WindowSize) throw ArchiveException.Corrupt("RAR filter larger than the window");
        }
    }

    /// <summary>Applies the filter(s) starting at wrPos and queues their output.</summary>
    void RunFilters()
    {
        var f = Filters[0];
        Filters.RemoveAt(0);
        var data = new byte[f.Length];
        int done = 0;
        while (done < f.Length)
        {
            int idx = (int)((f.Start + done) & Mask);
            int n = Math.Min(f.Length - done, WindowSize - idx);
            Window.AsSpan(idx, n).CopyTo(data.AsSpan(done));
            done += n;
        }
        long fileOffset = f.Start - _fileStart;
        data = Apply(f.Kind, data, fileOffset);
        // A following filter over the same block processes this one's output.
        while (Filters.Count > 0 && Filters[0].Start == f.Start && Filters[0].Length == f.Length)
        {
            var g = Filters[0];
            Filters.RemoveAt(0);
            data = Apply(g.Kind, data, fileOffset);
        }
        _filtered = data;
        _filteredPos = 0;
        _wrPos = f.Start + f.Length;
    }

    internal static byte[] Apply(RarFilterKind kind, byte[] data, long fileOffset)
    {
        int n = data.Length;
        switch (kind)
        {
            case RarFilterKind.Delta d:
                {
                    // Input holds the channels one after another, each as negated byte differences.
                    var out_ = new byte[n];
                    int src = 0;
                    for (int ch = 0; ch < d.Channels; ch++)
                    {
                        byte prev = 0;
                        for (int dst = ch; dst < n; dst += d.Channels)
                        {
                            prev = (byte)(prev - data[src++]);
                            out_[dst] = prev;
                        }
                    }
                    return out_;
                }
            case RarFilterKind.E8 e:
                {
                    if (n <= 4) return data;
                    const long fileSize = 0x1000000;
                    int pos = 0;
                    while (pos < n - 4)
                    {
                        byte b = data[pos++];
                        if (!(b == 0xE8 || (e.E9 && b == 0xE9))) continue;
                        long offset = pos + fileOffset;
                        offset = e.Wrap ? offset % fileSize : unchecked((int)offset);
                        long addr = BinaryPrimitives.ReadInt32LittleEndian(data.AsSpan(pos));
                        long? newAddr = null;
                        if (addr < 0)
                        {
                            if (addr + offset >= 0) newAddr = addr + fileSize;
                        }
                        else if (addr < fileSize) newAddr = addr - offset;
                        if (newAddr is long v) BinaryPrimitives.WriteUInt32LittleEndian(data.AsSpan(pos), unchecked((uint)v));
                        pos += 4;
                    }
                    return data;
                }
            case RarFilterKind.Audio a:
                return AudioFilter(data, a.Channels);
            case RarFilterKind.Rgb r:
                return RgbFilter(data, r.Width, r.PosR);
            case RarFilterKind.Arm:
                {
                    for (int pos = 0; pos + 3 < n; pos += 4)
                    {
                        if (data[pos + 3] != 0xEB) continue;
                        uint v = data[pos] | ((uint)data[pos + 1] << 8) | ((uint)data[pos + 2] << 16);
                        v = unchecked(v - (uint)((fileOffset + pos) / 4));
                        data[pos] = (byte)v; data[pos + 1] = (byte)(v >> 8); data[pos + 2] = (byte)(v >> 16);
                    }
                    return data;
                }
        }
        return data;
    }

    /// <summary>
    /// Audio: per channel, predicts each byte from the previous one and three past deltas with
    /// weights that are retuned every 32 samples towards the smallest accumulated error.
    /// </summary>
    static byte[] AudioFilter(byte[] src, int channels)
    {
        int n = src.Length;
        if (channels <= 0) return src;
        var out_ = new byte[n];
        int sp = 0;
        var dif = new int[7];
        for (int ch = 0; ch < channels; ch++)
        {
            int prevByte = 0, prevDelta = 0;
            int d1 = 0, d2 = 0, d3 = 0;
            int k1 = 0, k2 = 0, k3 = 0;
            Array.Clear(dif);
            int byteCount = 0;
            for (int i = ch; i < n && sp < n; i += channels)
            {
                d3 = d2;
                d2 = prevDelta - d1;
                d1 = prevDelta;
                int predicted = 8 * prevByte + k1 * d1 + k2 * d2 + k3 * d3;
                predicted = (predicted >> 3) & 0xFF;
                int cur = src[sp++];
                predicted = (predicted - cur) & 0xFF;
                out_[i] = (byte)predicted;
                prevDelta = (sbyte)(byte)(predicted - prevByte);
                prevByte = predicted;
                int d = (sbyte)(byte)cur << 3;
                dif[0] += Math.Abs(d);
                dif[1] += Math.Abs(d - d1); dif[2] += Math.Abs(d + d1);
                dif[3] += Math.Abs(d - d2); dif[4] += Math.Abs(d + d2);
                dif[5] += Math.Abs(d - d3); dif[6] += Math.Abs(d + d3);
                if ((byteCount & 0x1F) == 0)
                {
                    int minDif = dif[0], numMin = 0;
                    dif[0] = 0;
                    for (int j = 1; j < 7; j++)
                    {
                        if (dif[j] < minDif) { minDif = dif[j]; numMin = j; }
                        dif[j] = 0;
                    }
                    switch (numMin)
                    {
                        case 1: if (k1 >= -16) k1--; break;
                        case 2: if (k1 < 16) k1++; break;
                        case 3: if (k2 >= -16) k2--; break;
                        case 4: if (k2 < 16) k2++; break;
                        case 5: if (k3 >= -16) k3--; break;
                        case 6: if (k3 < 16) k3++; break;
                    }
                }
                byteCount++;
            }
        }
        return out_;
    }

    /// <summary>
    /// True color: per channel of 3, a Paeth-style prediction from the left, upper and
    /// upper-left pixels (<paramref name="width"/> bytes per row), then green is added back to red and blue.
    /// </summary>
    static byte[] RgbFilter(byte[] src, int width, int posR)
    {
        int n = src.Length;
        if (width < 3 || posR < 0 || posR > 2) return src;
        var out_ = new byte[n];
        int sp = 0;
        for (int ch = 0; ch < 3; ch++)
        {
            int prev = 0;
            for (int i = ch; i < n && sp < n; i += 3)
            {
                int predicted;
                if (i >= width + 3)
                {
                    int upper = out_[i - width];
                    int upperLeft = out_[i - width - 3];
                    predicted = prev + upper - upperLeft;
                    int pa = Math.Abs(predicted - prev), pb = Math.Abs(predicted - upper), pc = Math.Abs(predicted - upperLeft);
                    if (pa <= pb && pa <= pc) predicted = prev;
                    else if (pb <= pc) predicted = upper;
                    else predicted = upperLeft;
                }
                else predicted = prev;
                prev = (predicted - src[sp++]) & 0xFF;
                out_[i] = (byte)prev;
            }
        }
        for (int i = posR; i + 2 < n; i += 3)
        {
            byte g = out_[i + 1];
            out_[i] = (byte)(out_[i] + g);
            out_[i + 2] = (byte)(out_[i + 2] + g);
        }
        return out_;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    protected void PutByte(byte b)
    {
        Window[(int)(UnpPos & Mask)] = b;
        UnpPos++;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    protected void CopyMatch(int length, long distance)
    {
        int src = (int)((UnpPos - distance) & Mask);
        int dst = (int)(UnpPos & Mask);
        UnpPos += length;
        if (distance >= length && src + length <= WindowSize && dst + length <= WindowSize)
        {
            Buffer.BlockCopy(Window, src, Window, dst, length);
            return;
        }
        var w = Window;
        for (int i = 0; i < length; i++)
        {
            w[dst] = w[src];
            src = (src + 1) & Mask;
            dst = (dst + 1) & Mask;
        }
    }
}

// MARK: - RAR 5.0

internal sealed class Rar5Unpacker : RarUnpacker
{
    readonly int _distanceCodes;
    readonly RarHuffman _mainTable = new();
    readonly RarHuffman _distTable = new();
    readonly RarHuffman _lowTable = new();
    readonly RarHuffman _repTable = new();
    bool _tablesRead;
    readonly long[] _oldDist = new long[4];
    int _lastLength;
    bool _inBlock, _lastBlock;
    long _blockEnd;      // bit position where the block's symbols end
    long _blockByteEnd;  // bit position of the next block header

    /// <param name="version">
    /// The algorithm version from the file header (0 = RAR 5.0, 1 = RAR 7.0, which adds distance
    /// codes for windows above 4 GB).
    /// </param>
    public Rar5Unpacker(long dictionarySize, long totalHint, int version) : base(dictionarySize, totalHint)
        => _distanceCodes = version == 0 ? 64 : 80;

    protected override void ResetState()
    {
        _tablesRead = false;
        Array.Clear(_oldDist);
        _lastLength = 0;
    }

    protected override void BeginFile()
    {
        _inBlock = false;
        _lastBlock = false;
    }

    void ReadBlockHeader()
    {
        Input.AlignToByte();
        uint flags = Input.Read(8);
        uint check = Input.Read(8);
        int byteCount = (int)((flags >> 3) & 3) + 1;
        if (byteCount >= 4) throw ArchiveException.Corrupt("RAR5 block header");
        uint size = 0;
        uint sum = 0x5A ^ flags;
        for (int i = 0; i < byteCount; i++)
        {
            uint b = Input.Read(8);
            size |= b << (8 * i);
            sum ^= b;
        }
        if ((sum & 0xFF) != check || Input.Overrun) throw ArchiveException.Corrupt("RAR5 block header checksum");
        long start = Input.Position;
        _blockByteEnd = start + (long)size * 8;
        _blockEnd = size == 0 ? start : start + (long)(size - 1) * 8 + (flags & 7) + 1;
        _lastBlock = (flags & 0x40) != 0;
        _inBlock = true;
        if ((flags & 0x80) != 0) ReadTables();
        else if (!_tablesRead) throw ArchiveException.Corrupt("RAR5 block without Huffman tables");
    }

    void ReadTables()
    {
        var bitLengths = new byte[20];
        int i = 0;
        while (i < 20)
        {
            byte l = (byte)Input.Read(4);
            if (l == 15)
            {
                int zeros = (int)Input.Read(4);
                if (zeros == 0) bitLengths[i++] = 15;
                else for (int k = 0; k < zeros + 2 && i < 20; k++) bitLengths[i++] = 0;
            }
            else bitLengths[i++] = l;
        }
        var bc = new RarHuffman();
        bc.Build(bitLengths);
        int total = 306 + _distanceCodes + 16 + 44;
        var table = new byte[total];
        i = 0;
        while (i < total)
        {
            int n = bc.Decode(Input);
            if (n < 16) table[i++] = (byte)n;
            else if (n < 18)
            {
                int count = n == 16 ? (int)Input.Read(3) + 3 : (int)Input.Read(7) + 11;
                if (i == 0) throw ArchiveException.Corrupt("RAR5 table repeat at start");
                byte prev = table[i - 1];
                for (int k = 0; k < count && i < total; k++) table[i++] = prev;
            }
            else
            {
                int count = n == 18 ? (int)Input.Read(3) + 3 : (int)Input.Read(7) + 11;
                for (int k = 0; k < count && i < total; k++) table[i++] = 0;
            }
        }
        if (Input.Overrun) throw new ArchiveException(ArchiveErrorCode.Truncated);
        _mainTable.Build(table.AsSpan(0, 306));
        _distTable.Build(table.AsSpan(306, _distanceCodes));
        _lowTable.Build(table.AsSpan(306 + _distanceCodes, 16));
        _repTable.Build(table.AsSpan(322 + _distanceCodes, total - 322 - _distanceCodes));
        _tablesRead = true;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    int SlotToLength(int slot)
    {
        if (slot < 8) return slot + 2;
        int bits = slot / 4 - 1;
        return 2 + ((4 | (slot & 3)) << bits) + (int)Input.Read(bits);
    }

    long ReadFilterData()
    {
        int bytes = (int)Input.Read(2) + 1;
        long v = 0;
        for (int i = 0; i < bytes; i++) v |= (long)Input.Read(8) << (8 * i);
        return v;
    }

    void ReadFilter()
    {
        long blockStart = ReadFilterData();
        long blockLength = ReadFilterData();
        uint type = Input.Read(3);
        RarFilterKind kind = type switch
        {
            0 => new RarFilterKind.Delta((int)Input.Read(5) + 1),
            1 => new RarFilterKind.E8(false, true),
            2 => new RarFilterKind.E8(true, true),
            3 => new RarFilterKind.Arm(),
            _ => throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"RAR5 filter type {type}"),
        };
        if (blockLength <= 0) return;
        if (blockLength > 0x400000) throw ArchiveException.Corrupt("RAR5 filter block too large");
        if (Filters.Count >= 8192) throw ArchiveException.Corrupt("too many RAR5 filters");
        Filters.Add(new Filter(UnpPos + blockStart, (int)blockLength, kind));
    }

    protected override void DecodeMore(long target)
    {
        while (UnpPos < target)
        {
            if (!_inBlock || Input.Position >= _blockEnd)
            {
                if (_inBlock && _lastBlock) { FileDone = true; return; }
                if (_inBlock) Input.SkipToBit(_blockByteEnd);
                if (Input.Exhausted) { FileDone = true; return; }
                ReadBlockHeader();
                continue;
            }
            if (Input.Overrun) throw new ArchiveException(ArchiveErrorCode.Truncated);
            int sym = _mainTable.Decode(Input);
            if (sym < 256) PutByte((byte)sym);
            else if (sym >= 262)
            {
                int length = SlotToLength(sym - 262);
                int slot = _distTable.Decode(Input);
                long distance;
                if (slot < 4) distance = slot + 1;
                else
                {
                    int bits = slot / 2 - 1;
                    distance = 1 + ((long)(2 | (slot & 1)) << bits);
                    if (bits >= 4)
                    {
                        if (bits > 4) distance += (long)Input.ReadWide(bits - 4) << 4;
                        distance += _lowTable.Decode(Input);
                    }
                    else distance += Input.Read(bits);
                }
                if (distance > 0x100)
                {
                    length++;
                    if (distance > 0x2000)
                    {
                        length++;
                        if (distance > 0x40000) length++;
                    }
                }
                _oldDist[3] = _oldDist[2]; _oldDist[2] = _oldDist[1]; _oldDist[1] = _oldDist[0]; _oldDist[0] = distance;
                _lastLength = length;
                Copy(length, distance);
            }
            else if (sym == 256) ReadFilter();
            else if (sym == 257)
            {
                if (_lastLength != 0) Copy(_lastLength, _oldDist[0]);
            }
            else
            {
                int idx = sym - 258;
                long distance = _oldDist[idx];
                for (int k = idx; k > 0; k--) _oldDist[k] = _oldDist[k - 1];
                _oldDist[0] = distance;
                int length = SlotToLength(_repTable.Decode(Input));
                _lastLength = length;
                Copy(length, distance);
            }
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Copy(int length, long distance)
    {
        if (distance <= 0 || distance > WindowSize) throw ArchiveException.Corrupt("RAR5 match distance");
        CopyMatch(length, distance);
    }
}

// MARK: - RAR 2.9 / 3.x

internal sealed class Rar3Unpacker : RarUnpacker
{
    static readonly int[] LengthBase = [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20, 24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224];
    static readonly int[] LengthBits = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5];
    static readonly long[] ShortBase = [0, 4, 8, 16, 32, 64, 128, 192];
    static readonly int[] ShortBits = [2, 2, 3, 4, 5, 6, 6, 6];
    /// <summary>60 distance slots: 4 without extra bits, two each for 1...15 extra bits, 14 with 16 and 12 with 18.</summary>
    static readonly int[] DistBits = BuildDistBits();
    static readonly long[] DistBase = BuildDistBase();

    static int[] BuildDistBits()
    {
        var bits = new List<int> { 0, 0, 0, 0 };
        for (int b = 1; b <= 15; b++) { bits.Add(b); bits.Add(b); }
        bits.AddRange(Enumerable.Repeat(16, 14));
        bits.AddRange(Enumerable.Repeat(18, 12));
        return bits.ToArray();
    }

    static long[] BuildDistBase()
    {
        var bits = BuildDistBits();
        var b = new long[bits.Length];
        long d = 0;
        for (int i = 0; i < bits.Length; i++) { b[i] = d; d += 1L << bits[i]; }
        return b;
    }

    const int TableSize = 299 + 60 + 17 + 28;

    readonly RarHuffman _mainTable = new();
    readonly RarHuffman _distTable = new();
    readonly RarHuffman _lowTable = new();
    readonly RarHuffman _repTable = new();
    byte[] _oldTable = new byte[TableSize];
    bool _tablesRead;
    readonly long[] _oldDist = new long[4];
    int _lastLength;
    int _prevLowDist;
    int _lowDistRepeat;
    // RarVM filter bookkeeping
    readonly List<RarFilterKind> _filterKinds = [];
    readonly List<int> _filterLengths = [];
    int _lastFilter;
    // PPMd blocks
    bool _ppmBlock;
    Ppmd7Model? _ppmModel;
    PpmdRarRangeDecoder? _ppmCoder;
    byte _escChar = 2;

    public Rar3Unpacker(long dictionarySize, long totalHint) : base(dictionarySize, totalHint) { }

    protected override void DisposeResources()
    {
        _ppmModel?.Dispose();
        _ppmModel = null;
        _ppmCoder = null;
    }

    protected override void ResetState()
    {
        _ppmBlock = false;
        _ppmModel?.Dispose();
        _ppmModel = null;
        _ppmCoder = null;
        _escChar = 2;
        _tablesRead = false;
        _oldTable = new byte[TableSize];
        Array.Clear(_oldDist);
        _lastLength = 0;
        _prevLowDist = 0;
        _lowDistRepeat = 0;
        _filterKinds.Clear();
        _filterLengths.Clear();
        _lastFilter = 0;
    }

    protected override void BeginFile()
    {
        if (!_tablesRead) ReadTables();
    }

    /// <summary>
    /// Consumes the end-of-file marker that follows the last byte of a solid member, which tells
    /// whether the next member starts with new tables.
    /// </summary>
    protected override void FinishPreviousFile()
    {
        if (FileDone || UnpPos != FileEnd || Input.Exhausted) return;
        long end = FileEnd;
        DecodeMore(end + 1);
        if (UnpPos != end) throw ArchiveException.Corrupt("RAR solid member is longer than recorded");
    }

    void ReadTables()
    {
        Input.AlignToByte();
        uint head = Input.Peek(16);
        if ((head & 0x8000) != 0)
        {
            // A PPMd block starts with a flags byte; a fresh model (the only way to start one here)
            // needs the reset flag and an order above 1. Anything else is garbage, for example data
            // decrypted with a wrong password.
            uint flags = head >> 8;
            if (_ppmModel == null && ((flags & 0x20) == 0 || (flags & 0x1F) == 0)) throw ArchiveException.Corrupt("RAR PPMd block header");
            StartPpm();
            return;
        }
        _ppmBlock = false;
        if ((head & 0x4000) == 0) _oldTable = new byte[TableSize];
        Input.Skip(2);
        _prevLowDist = 0;
        _lowDistRepeat = 0;

        var bitLengths = new byte[20];
        int i = 0;
        while (i < 20)
        {
            byte l = (byte)Input.Read(4);
            if (l == 15)
            {
                int zeros = (int)Input.Read(4);
                if (zeros == 0) bitLengths[i++] = 15;
                else for (int k = 0; k < zeros + 2 && i < 20; k++) bitLengths[i++] = 0;
            }
            else bitLengths[i++] = l;
        }
        var bc = new RarHuffman();
        bc.Build(bitLengths);
        var table = new byte[TableSize];
        i = 0;
        while (i < TableSize)
        {
            int n = bc.Decode(Input);
            if (n < 16) { table[i] = (byte)((n + _oldTable[i]) & 0xF); i++; }
            else if (n < 18)
            {
                int count = n == 16 ? (int)Input.Read(3) + 3 : (int)Input.Read(7) + 11;
                if (i == 0) throw ArchiveException.Corrupt("RAR table repeat at start");
                for (int k = 0; k < count && i < TableSize; k++) { table[i] = table[i - 1]; i++; }
            }
            else
            {
                int count = n == 18 ? (int)Input.Read(3) + 3 : (int)Input.Read(7) + 11;
                for (int k = 0; k < count && i < TableSize; k++) table[i++] = 0;
            }
        }
        if (Input.Overrun) throw new ArchiveException(ArchiveErrorCode.Truncated);
        _mainTable.Build(table.AsSpan(0, 299));
        _distTable.Build(table.AsSpan(299, 60));
        _lowTable.Build(table.AsSpan(359, 17));
        _repTable.Build(table.AsSpan(376, 28));
        _oldTable = table;
        _tablesRead = true;
    }

    /// <summary>
    /// PPMd block header: flags (0x40 new escape byte, 0x20 reset with memory size, low 5 bits
    /// order - 1), then the range coder's first bytes.
    /// </summary>
    void StartPpm()
    {
        int flags = (int)Input.Read(8);
        bool reset = (flags & 0x20) != 0;
        int maxMB = 0;
        if (reset) maxMB = (int)Input.Read(8);
        else if (_ppmModel == null) throw ArchiveException.Corrupt("RAR PPMd block without a model");
        if ((flags & 0x40) != 0) _escChar = (byte)Input.Read(8);
        var inp = Input;
        _ppmCoder = new PpmdRarRangeDecoder(() =>
        {
            try { return (byte)inp.Read(8); }
            catch (ArchiveException) { return 0; }
        });
        if (reset)
        {
            int order = (flags & 0x1F) + 1;
            if (order > 16) order = 16 + (order - 16) * 3;
            if (order == 1) throw ArchiveException.Corrupt("RAR PPMd order");
            _ppmModel?.Dispose();
            var model = new Ppmd7Model((maxMB + 1) << 20);
            model.Initialize(order);
            _ppmModel = model;
        }
        if (Input.Overrun) throw new ArchiveException(ArchiveErrorCode.Truncated);
        _ppmBlock = true;
        _tablesRead = true;
    }

    int PpmChar()
    {
        if (_ppmModel == null || _ppmCoder == null) throw ArchiveException.Corrupt("RAR PPMd state");
        int c = _ppmModel.DecodeSymbol(_ppmCoder);
        if (c < 0 || Input.Overrun) throw ArchiveException.Corrupt("RAR PPMd data");
        return c;
    }

    /// <summary>One PPMd step: a literal, or an escape sequence (new tables, end of file, filter, match).</summary>
    void DecodePpmStep()
    {
        int ch = PpmChar();
        if (ch != _escChar)
        {
            PutByte((byte)ch);
            return;
        }
        int next = PpmChar();
        switch (next)
        {
            case 0:
                ReadTables();
                break;
            case 2:
                FileDone = true;
                break;
            case 3:
                {
                    int first = PpmChar();
                    int length = (first & 7) + 1;
                    if (length == 7) length = PpmChar() + 7;
                    else if (length == 8)
                    {
                        length = PpmChar() << 8;
                        length += PpmChar();
                    }
                    var code = new byte[length];
                    for (int i = 0; i < length; i++) code[i] = (byte)PpmChar();
                    ParseFilter(first, code);
                    break;
                }
            case 4:
                {
                    long distance = 0;
                    for (int i = 0; i < 3; i++) distance = (distance << 8) + PpmChar();
                    int length = PpmChar();
                    Copy(length + 32, distance + 2);
                    break;
                }
            case 5:
                {
                    int length = PpmChar();
                    Copy(length + 4, 1);
                    break;
                }
            default:
                PutByte((byte)ch);
                break;
        }
    }

    /// <summary>Symbol 256: end of a block. Returns after reading new tables, or marks the file done.</summary>
    void ReadEndOfBlock()
    {
        uint bits = Input.Peek(16);
        bool newFile = false;
        bool newTable;
        if ((bits & 0x8000) != 0)
        {
            newTable = true;
            Input.Skip(1);
        }
        else
        {
            newFile = true;
            newTable = (bits & 0x4000) != 0;
            Input.Skip(2);
        }
        _tablesRead = !newTable;
        if (newFile) FileDone = true;
        else if (newTable) ReadTables();
    }

    protected override void DecodeMore(long target)
    {
        while (UnpPos < target && !FileDone)
        {
            if (Input.Overrun) throw new ArchiveException(ArchiveErrorCode.Truncated);
            if (_ppmBlock)
            {
                DecodePpmStep();
                continue;
            }
            int sym = _mainTable.Decode(Input);
            if (sym < 256) PutByte((byte)sym);
            else if (sym >= 271)
            {
                int ls = sym - 271;
                int length = LengthBase[ls] + 3 + (int)Input.Read(LengthBits[ls]);
                int ds = _distTable.Decode(Input);
                long distance = DistBase[ds] + 1;
                int bits = DistBits[ds];
                if (ds > 9)
                {
                    if (bits > 4) distance += (long)Input.Read(bits - 4) << 4;
                    if (_lowDistRepeat > 0)
                    {
                        _lowDistRepeat--;
                        distance += _prevLowDist;
                    }
                    else
                    {
                        int low = _lowTable.Decode(Input);
                        if (low == 16)
                        {
                            _lowDistRepeat = 15;
                            distance += _prevLowDist;
                        }
                        else
                        {
                            distance += low;
                            _prevLowDist = low;
                        }
                    }
                }
                else distance += Input.Read(bits);
                if (distance >= 0x2000)
                {
                    length++;
                    if (distance >= 0x40000) length++;
                }
                InsertOld(distance);
                _lastLength = length;
                Copy(length, distance);
            }
            else if (sym == 256) ReadEndOfBlock();
            else if (sym == 257) ReadFilter();
            else if (sym == 258)
            {
                if (_lastLength != 0) Copy(_lastLength, _oldDist[0]);
            }
            else if (sym < 263)
            {
                int idx = sym - 259;
                long distance = _oldDist[idx];
                for (int k = idx; k > 0; k--) _oldDist[k] = _oldDist[k - 1];
                _oldDist[0] = distance;
                int ls = _repTable.Decode(Input);
                int length = LengthBase[ls] + 2 + (int)Input.Read(LengthBits[ls]);
                _lastLength = length;
                Copy(length, distance);
            }
            else
            {
                int k = sym - 263;
                long distance = ShortBase[k] + 1 + Input.Read(ShortBits[k]);
                InsertOld(distance);
                _lastLength = 2;
                Copy(2, distance);
            }
        }
    }

    void InsertOld(long d)
    {
        _oldDist[3] = _oldDist[2]; _oldDist[2] = _oldDist[1]; _oldDist[1] = _oldDist[0]; _oldDist[0] = d;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Copy(int length, long distance)
    {
        if (distance <= 0 || distance > WindowSize) throw ArchiveException.Corrupt("RAR match distance");
        CopyMatch(length, distance);
    }

    // MARK: RarVM filters

    /// <summary>Variable length number used inside filter records.</summary>
    static long VmNumber(RarBitInput inp)
    {
        uint v = inp.Peek(16);
        switch (v & 0xC000)
        {
            case 0:
                inp.Skip(6);
                return (v >> 10) & 0xF;
            case 0x4000:
                if ((v & 0x3C00) == 0)
                {
                    inp.Skip(14);
                    return unchecked((int)(0xFFFFFF00 | ((v >> 2) & 0xFF)));
                }
                inp.Skip(10);
                return (v >> 6) & 0xFF;
            case 0x8000:
                inp.Skip(2);
                return inp.Read(16);
            default:
                inp.Skip(2);
                return inp.Read(32);
        }
    }

    void ReadFilter()
    {
        int firstByte = (int)Input.Read(8);
        int length = (firstByte & 7) + 1;
        if (length == 7) length = (int)Input.Read(8) + 7;
        else if (length == 8) length = (int)Input.Read(16);
        var code = new byte[length];
        for (int i = 0; i < length; i++) code[i] = (byte)Input.Read(8);
        if (Input.Overrun) throw new ArchiveException(ArchiveErrorCode.Truncated);
        ParseFilter(firstByte, code);
    }

    void ParseFilter(int firstByte, byte[] record)
    {
        var inp = new RarBitInput(new MemoryReadStream(record));
        int pos;
        if ((firstByte & 0x80) != 0)
        {
            pos = (int)VmNumber(inp);
            if (pos == 0)
            {
                _filterKinds.Clear();
                _filterLengths.Clear();
            }
            else pos--;
        }
        else pos = _lastFilter;
        if (pos < 0 || pos > _filterKinds.Count || _filterKinds.Count >= 1024) throw ArchiveException.Corrupt("RAR filter index");
        _lastFilter = pos;
        bool isNew = pos == _filterKinds.Count;
        long blockStart = VmNumber(inp);
        if ((firstByte & 0x40) != 0) blockStart += 258;
        int blockLength;
        if ((firstByte & 0x20) != 0) blockLength = unchecked((int)VmNumber(inp));
        else blockLength = pos < _filterLengths.Count ? _filterLengths[pos] : 0;
        var registers = new long[7];
        if ((firstByte & 0x10) != 0)
        {
            uint initMask = inp.Read(7);
            for (int i = 0; i < 7; i++)
                if ((initMask & (1u << i)) != 0) registers[i] = VmNumber(inp);
        }
        if (isNew)
        {
            int codeSize = (int)VmNumber(inp);
            if (codeSize <= 0 || codeSize >= 0x10000) throw ArchiveException.Corrupt("RAR filter code size");
            var bytecode = new byte[codeSize];
            for (int i = 0; i < codeSize; i++) bytecode[i] = (byte)inp.Read(8);
            _filterKinds.Add(Identify(bytecode));
            _filterLengths.Add(blockLength);
        }
        else if ((firstByte & 0x20) != 0) _filterLengths[pos] = blockLength;
        // Global data (0x08) is only used by custom programs; standard filters ignore it.
        var kind = _filterKinds[pos];
        switch (kind)
        {
            case RarFilterKind.Delta:
                kind = new RarFilterKind.Delta((int)registers[0]);
                if (registers[0] <= 0 || registers[0] > 32) throw ArchiveException.Corrupt("RAR delta filter channels");
                break;
            case RarFilterKind.Audio:
                kind = new RarFilterKind.Audio((int)registers[0]);
                if (registers[0] <= 0 || registers[0] > 32) throw ArchiveException.Corrupt("RAR audio filter channels");
                break;
            case RarFilterKind.Rgb:
                {
                    int w = (int)registers[0] - 3, p = (int)registers[1];
                    if (w < 3 || w > 0x8000 || p < 0 || p > 2) throw ArchiveException.Corrupt("RAR RGB filter parameters");
                    kind = new RarFilterKind.Rgb(w, p);
                    break;
                }
        }
        if (blockLength <= 0 || blockLength > 0x400000 || blockStart < 0) return;
        if (Filters.Count >= 8192) throw ArchiveException.Corrupt("too many RAR filters");
        Filters.Add(new Filter(UnpPos + blockStart, blockLength, kind));
    }

    /// <summary>
    /// RAR 3.x stores filters as RarVM bytecode. RAR itself only emits a few standard programs,
    /// recognised here by length and CRC-32 of the bytecode. Custom programs and the Itanium filter
    /// would need a RarVM interpreter and are reported as unsupported.
    /// </summary>
    internal static RarFilterKind Identify(byte[] bytecode)
    {
        uint crc = Crc32.Checksum(bytecode);
        return (bytecode.Length, crc) switch
        {
            (53, 0xAD576887) => new RarFilterKind.E8(false, false),
            (57, 0x3CD7E57E) => new RarFilterKind.E8(true, false),
            (29, 0x0E06077D) => new RarFilterKind.Delta(0),
            (216, 0xBC85E701) => new RarFilterKind.Audio(0),
            (149, 0x1C2C5DC8) => new RarFilterKind.Rgb(0, 0),
            _ => throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"RAR 3.x VM filter ({bytecode.Length} bytes, CRC {crc:X8})"),
        };
    }
}
