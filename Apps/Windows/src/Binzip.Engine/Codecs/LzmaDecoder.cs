// SPDX-License-Identifier: MIT
// BinzipEngine - LZMA and LZMA2 decoders, written from the published format description
// (range coder, literal/match/rep state machine, LZMA2 chunk framing).

using System.Runtime.CompilerServices;

namespace Binzip.Engine;

/// <summary>Byte reader with exact consumption accounting (needed for LZMA2 chunk boundaries).</summary>
internal sealed class ByteInput
{
    readonly IReadStream _input;
    readonly byte[] _buf = new byte[64 * 1024];
    int _pos, _end;
    public long Consumed { get; private set; }

    public ByteInput(IReadStream input) => _input = input;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public byte Byte()
    {
        if (_pos == _end)
        {
            _end = _input.Read(_buf);
            _pos = 0;
            if (_end == 0) throw new ArchiveException(ArchiveErrorCode.Truncated, "LZMA input");
        }
        Consumed++;
        return _buf[_pos++];
    }

    public void ReadInto(Span<byte> destination)
    {
        int done = 0;
        while (done < destination.Length)
        {
            if (_pos == _end)
            {
                _end = _input.Read(_buf);
                _pos = 0;
                if (_end == 0) throw new ArchiveException(ArchiveErrorCode.Truncated, "LZMA input");
            }
            int count = Math.Min(destination.Length - done, _end - _pos);
            _buf.AsSpan(_pos, count).CopyTo(destination[done..]);
            _pos += count;
            done += count;
            Consumed += count;
        }
    }

    /// <summary>Bytes buffered but not consumed (for containers that continue after the codec).</summary>
    public byte[] RemainingBuffered() => _buf.AsSpan(_pos, _end - _pos).ToArray();
}

internal sealed class RangeDecoder
{
    public uint Range = 0xFFFFFFFF;
    public uint Code;
    readonly ByteInput _input;

    public RangeDecoder(ByteInput input) => _input = input;

    public void Start()
    {
        Range = 0xFFFFFFFF;
        Code = 0;
        if (_input.Byte() != 0) throw ArchiveException.Corrupt("LZMA range coder init");
        for (int i = 0; i < 4; i++) Code = (Code << 8) | _input.Byte();
        if (Code == Range) throw ArchiveException.Corrupt("LZMA range coder init");
    }

    public bool IsFinishedOk => Code == 0;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    void Normalize()
    {
        if (Range < (1u << 24))
        {
            Range <<= 8;
            Code = (Code << 8) | _input.Byte();
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public int Bit(ref ushort p)
    {
        uint bound = (Range >> 11) * p;
        // A widened subtraction preserves the unsigned comparison. A zero
        // bit selects the lower interval and adapts towards 2048. For a one
        // bit, (31 - p) >> 5 is exactly -(p >> 5), including when p is odd.
        int lower = (int)(((long)Code - bound) >> 63);
        Range = (bound & (uint)lower) | ((Range - bound) & ~(uint)lower);
        Code -= bound & ~(uint)lower;
        int target = 31 + ((2048 - 31) & lower);
        p = (ushort)(p + ((target - p) >> 5));
        Normalize();
        return lower + 1;
    }

    public uint Direct(int count)
    {
        uint res = 0;
        for (int i = 0; i < count; i++)
        {
            Range >>= 1;
            Code -= Range;
            uint t = 0u - (Code >> 31);
            Code += Range & t;
            if (Code == Range) throw ArchiveException.Corrupt("LZMA direct bits");
            Normalize();
            res = (res << 1) + (t + 1);
        }
        return res;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public int Tree(ushort[] probs, int offset, int bits)
    {
        int m = 1;
        for (int i = 0; i < bits; i++) m = (m << 1) + Bit(ref probs[offset + m]);
        return m - (1 << bits);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public int TreeReverse(ushort[] probs, int offset, int bits)
    {
        int m = 1, sym = 0;
        for (int i = 0; i < bits; i++)
        {
            int b = Bit(ref probs[offset + m]);
            m = (m << 1) + b;
            sym |= b << i;
        }
        return sym;
    }
}

internal sealed class LzmaLengthDecoder
{
    // [0] choice, [1] choice2, low: 16 x 8 at 2.., mid: 16 x 8, high: 256
    const int LowOff = 2, MidOff = LowOff + 16 * 8, HighOff = MidOff + 16 * 8;
    readonly ushort[] _p = new ushort[HighOff + 256];

    public void Reset() => Array.Fill(_p, (ushort)1024);

    public int Decode(RangeDecoder rc, int posState)
    {
        if (rc.Bit(ref _p[0]) == 0) return rc.Tree(_p, LowOff + posState * 8, 3);
        if (rc.Bit(ref _p[1]) == 0) return 8 + rc.Tree(_p, MidOff + posState * 8, 3);
        return 16 + rc.Tree(_p, HighOff, 8);
    }
}

/// <summary>LZMA decoding engine with an output dictionary. Used directly by .lzma/ZIP/7z and by LZMA2.</summary>
internal sealed class LzmaCore
{
    readonly byte[] _dict;
    readonly int _dictSize;
    int _dictPos;
    public long TotalPos { get; private set; }

    int _lc = 3, _lp, _pb = 2;
    ushort[] _literalProbs = [];
    readonly ushort[] _isMatch = new ushort[192];
    readonly ushort[] _isRep = new ushort[12];
    readonly ushort[] _isRepG0 = new ushort[12];
    readonly ushort[] _isRepG1 = new ushort[12];
    readonly ushort[] _isRepG2 = new ushort[12];
    readonly ushort[] _isRep0Long = new ushort[192];
    readonly ushort[] _posSlot = new ushort[4 * 64];
    readonly ushort[] _posSpecial = new ushort[115];
    readonly ushort[] _align = new ushort[16];
    readonly LzmaLengthDecoder _lenDec = new();
    readonly LzmaLengthDecoder _repLenDec = new();

    int _state;
    uint _rep0, _rep1, _rep2, _rep3;
    public int PendingLen { get; private set; }
    public bool SawEndMarker { get; private set; }

    public LzmaCore(int dictSize)
    {
        _dictSize = Math.Max(dictSize, 4096);
        _dict = new byte[_dictSize];
    }

    public void SetProperties(int lc, int lp, int pb)
    {
        if (lc > 8 || lp > 4 || pb > 4) throw ArchiveException.Corrupt("LZMA properties");
        _lc = lc; _lp = lp; _pb = pb;
        _literalProbs = new ushort[0x300 << (lc + lp)];
        Array.Fill(_literalProbs, (ushort)1024);
    }

    public void SetProperties(byte d)
    {
        int v = d;
        if (v >= 9 * 5 * 5) throw ArchiveException.Corrupt("LZMA properties byte");
        int lc = v % 9; v /= 9;
        int lp = v % 5;
        int pb = v / 5;
        SetProperties(lc, lp, pb);
    }

    public void ResetDictionary()
    {
        _dictPos = 0;
        TotalPos = 0;
    }

    public void ResetState()
    {
        Array.Fill(_literalProbs, (ushort)1024);
        Array.Fill(_isMatch, (ushort)1024);
        Array.Fill(_isRep0Long, (ushort)1024);
        Array.Fill(_isRep, (ushort)1024);
        Array.Fill(_isRepG0, (ushort)1024);
        Array.Fill(_isRepG1, (ushort)1024);
        Array.Fill(_isRepG2, (ushort)1024);
        Array.Fill(_posSlot, (ushort)1024);
        Array.Fill(_posSpecial, (ushort)1024);
        Array.Fill(_align, (ushort)1024);
        _lenDec.Reset();
        _repLenDec.Reset();
        _state = 0;
        _rep0 = _rep1 = _rep2 = _rep3 = 0;
        PendingLen = 0;
    }

    /// <summary>Remember a span already placed in the caller's output buffer.</summary>
    public void Remember(ReadOnlySpan<byte> bytes)
    {
        // Skip overwritten bytes without changing the ring's position
        // relative to TotalPos, even for a span larger than the dictionary.
        int done = Math.Max(0, bytes.Length - _dictSize);
        if (done != 0) _dictPos = (_dictPos + done) % _dictSize;
        while (done < bytes.Length)
        {
            int count = Math.Min(bytes.Length - done, _dictSize - _dictPos);
            bytes.Slice(done, count).CopyTo(_dict.AsSpan(_dictPos));
            _dictPos += count;
            done += count;
            if (_dictPos == _dictSize) _dictPos = 0;
        }
        TotalPos += bytes.Length;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    byte ByteAt(uint distance, Span<byte> output, int n)
    {
        int index = n - (int)distance;
        if (index >= 0) return output[index];
        index += _dictPos;
        if (index < 0) index += _dictSize;
        return _dict[index];
    }

    // The output being filled is the most recent part of the dictionary.
    // Only a match that starts before this read needs the old ring buffer.
    void CopyMatch(Span<byte> output, int n, int count, int distance)
    {
        int end = n + count;
        if (distance > n)
        {
            int past = Math.Min(count, distance - n);
            int start = _dictPos - (distance - n);
            if (start < 0) start += _dictSize;
            int first = Math.Min(past, _dictSize - start);
            _dict.AsSpan(start, first).CopyTo(output[n..]);
            if (first < past) _dict.AsSpan(0, past - first).CopyTo(output[(n + first)..]);
            n += past;
        }
        if (n == end) return;
        if (distance == 1) { output[n..end].Fill(output[n - 1]); return; }
        int src = n - distance;
        do
        {
            int amount = Math.Min(n - src, end - n);
            output.Slice(src, amount).CopyTo(output[n..]);
            n += amount;
        } while (n < end);
    }

    /// <summary>
    /// Decodes until <paramref name="out_"/> is full, the end marker is seen, or
    /// <paramref name="remaining"/> bytes for this stream were produced.
    /// </summary>
    public int Decode(RangeDecoder rc, Span<byte> out_, long? remaining)
    {
        int n = 0;
        int capacity = (int)Math.Min(out_.Length, remaining ?? long.MaxValue);
        int pbMask = (1 << _pb) - 1;
        int lpMask = (1 << _lp) - 1;
        long startPosition = TotalPos;

        while (n < capacity)
        {
            if (PendingLen > 0)
            {
                int count = Math.Min(PendingLen, capacity - n);
                CopyMatch(out_, n, count, (int)_rep0 + 1);
                n += count;
                PendingLen -= count;
                continue;
            }
            if (SawEndMarker) break;

            long position = startPosition + n;
            int posState = (int)position & pbMask;
            if (rc.Bit(ref _isMatch[(_state << 4) + posState]) == 0)
            {
                // literal
                int prev = position > 0 ? ByteAt(1, out_, n) : 0;
                int bse = 0x300 * ((((int)position & lpMask) << _lc) + (prev >> (8 - _lc)));
                int sym = 1;
                var lp = _literalProbs;
                if (_state >= 7)
                {
                    int matchByte = ByteAt(_rep0 + 1, out_, n);
                    while (sym < 0x100)
                    {
                        int matchBit = (matchByte >> 7) & 1;
                        matchByte <<= 1;
                        int b = rc.Bit(ref lp[bse + ((1 + matchBit) << 8) + sym]);
                        sym = (sym << 1) | b;
                        if (matchBit != b) break;
                    }
                }
                while (sym < 0x100) sym = (sym << 1) | rc.Bit(ref lp[bse + sym]);
                byte lit = (byte)(sym - 0x100);
                out_[n++] = lit;
                _state = _state < 4 ? 0 : (_state < 10 ? _state - 3 : _state - 6);
                continue;
            }

            int len;
            if (rc.Bit(ref _isRep[_state]) != 0)
            {
                if (position == 0) throw ArchiveException.Corrupt("LZMA rep at start");
                if (rc.Bit(ref _isRepG0[_state]) == 0)
                {
                    if (rc.Bit(ref _isRep0Long[(_state << 4) + posState]) == 0)
                    {
                        _state = _state < 7 ? 9 : 11;
                        byte b = ByteAt(_rep0 + 1, out_, n);
                        out_[n++] = b;
                        continue;
                    }
                }
                else
                {
                    uint dist;
                    if (rc.Bit(ref _isRepG1[_state]) == 0) dist = _rep1;
                    else
                    {
                        if (rc.Bit(ref _isRepG2[_state]) == 0) dist = _rep2;
                        else
                        {
                            dist = _rep3;
                            _rep3 = _rep2;
                        }
                        _rep2 = _rep1;
                    }
                    _rep1 = _rep0;
                    _rep0 = dist;
                }
                len = _repLenDec.Decode(rc, posState);
                _state = _state < 7 ? 8 : 11;
            }
            else
            {
                _rep3 = _rep2; _rep2 = _rep1; _rep1 = _rep0;
                len = _lenDec.Decode(rc, posState);
                _state = _state < 7 ? 7 : 10;
                int lenState = Math.Min(len, 3);
                int slot = rc.Tree(_posSlot, lenState * 64, 6);
                if (slot < 4) _rep0 = (uint)slot;
                else
                {
                    int numDirect = (slot >> 1) - 1;
                    uint dist = (uint)(2 | (slot & 1)) << numDirect;
                    if (slot < 14)
                    {
                        // reverse bit tree in posSpecial starting at dist - slot
                        int m = 1;
                        int bse = (int)dist - slot;
                        for (int i = 0; i < numDirect; i++)
                        {
                            int b = rc.Bit(ref _posSpecial[bse + m]);
                            m = (m << 1) + b;
                            dist |= (uint)b << i;
                        }
                    }
                    else
                    {
                        dist += rc.Direct(numDirect - 4) << 4;
                        dist += (uint)rc.TreeReverse(_align, 0, 4);
                    }
                    _rep0 = dist;
                    if (_rep0 == 0xFFFFFFFF)
                    {
                        SawEndMarker = true;
                        break;
                    }
                }
                if (_rep0 >= position || _rep0 >= _dictSize)
                    throw ArchiveException.Corrupt("LZMA distance beyond dictionary");
            }
            PendingLen = len + 2;
        }
        Remember(out_[..n]);
        return n;
    }
}

/// <summary>Raw LZMA stream (properties given separately, as in ZIP and 7z).</summary>
public sealed class LzmaDecodeStream : IReadStream
{
    readonly RangeDecoder _rc;
    readonly LzmaCore _core;
    long? _remaining;
    bool _started;

    /// <param name="properties">5 bytes (lc/lp/pb byte + 32-bit dictionary size).</param>
    public LzmaDecodeStream(IReadStream stream, byte[] properties, long? uncompressedSize)
    {
        if (properties.Length < 5) throw ArchiveException.Corrupt("LZMA properties");
        _rc = new RangeDecoder(new ByteInput(stream));
        long dictSize = LE.U32(properties, 1);
        _core = new LzmaCore((int)Math.Max(4096, Math.Min(dictSize, 1 << 30)));
        _core.SetProperties(properties[0]);
        _core.ResetState();
        _remaining = uncompressedSize is long u && u >= 0 ? u : null;
    }

    public int Read(Span<byte> buffer)
    {
        if (buffer.Length == 0) return 0;
        if (!_started)
        {
            _started = true;
            _rc.Start();
        }
        if (_remaining is long r && r <= 0) return 0;
        int n = _core.Decode(_rc, buffer, _remaining);
        if (_remaining is long r2) _remaining = r2 - n;
        if (n == 0 && _remaining is long r3 && r3 > 0 && _core.SawEndMarker)
            throw new ArchiveException(ArchiveErrorCode.Truncated, "LZMA stream ended early");
        return n;
    }
}

/// <summary>.lzma (LZMA-alone) file: 13 byte header followed by an LZMA stream.</summary>
public static class LzmaAlone
{
    public static IReadStream Open(IReadStream stream)
    {
        var header = stream.ReadExactly(13);
        long size = (long)LE.U64(header, 5);
        return new LzmaDecodeStream(stream, header[..5], size == -1 ? null : size);
    }
}

/// <summary>LZMA2 stream (7z, xz).</summary>
public sealed class Lzma2DecodeStream : IReadStream
{
    readonly ByteInput _input;
    readonly RangeDecoder _rc;
    readonly LzmaCore _core;
    int _chunkUnpacked;
    long _chunkPackedStart;
    int _chunkPacked;
    bool _chunkIsLzma;
    int _storedRemaining;
    bool _finished;
    bool _needProps = true;
    bool _needDictReset = true;

    public Lzma2DecodeStream(IReadStream stream, long dictionarySize)
    {
        _input = new ByteInput(stream);
        _rc = new RangeDecoder(_input);
        _core = new LzmaCore((int)Math.Max(4096, Math.Min(dictionarySize, 1 << 30)));
    }

    /// <summary>Dictionary size from the 1-byte LZMA2 property.</summary>
    public static long DictionarySize(byte p)
    {
        if (p > 40) throw ArchiveException.Corrupt("LZMA2 dictionary property");
        if (p == 40) return uint.MaxValue;
        return (long)(2 | (p & 1)) << (p / 2 + 11);
    }

    bool NextChunk()
    {
        byte control = _input.Byte();
        if (control == 0) { _finished = true; return false; }
        if (control is 1 or 2)
        {
            if (control == 1) { _core.ResetDictionary(); _needDictReset = false; }
            else if (_needDictReset) throw ArchiveException.Corrupt("LZMA2 missing dictionary reset");
            _storedRemaining = ((_input.Byte() << 8) | _input.Byte()) + 1;
            _chunkIsLzma = false;
            return true;
        }
        if (control < 0x80) throw ArchiveException.Corrupt("LZMA2 control byte");
        _chunkUnpacked = (((control & 0x1F) << 16) | (_input.Byte() << 8) | _input.Byte()) + 1;
        _chunkPacked = ((_input.Byte() << 8) | _input.Byte()) + 1;
        int mode = (control >> 5) & 3;
        if (mode == 3) { _core.ResetDictionary(); _needDictReset = false; }
        else if (_needDictReset) throw ArchiveException.Corrupt("LZMA2 missing dictionary reset");
        if (mode >= 2)
        {
            _core.SetProperties(_input.Byte());
            _needProps = false;
        }
        else if (_needProps) throw ArchiveException.Corrupt("LZMA2 missing properties");
        if (mode >= 1) _core.ResetState();
        _chunkPackedStart = _input.Consumed;
        _rc.Start();
        _chunkIsLzma = true;
        return true;
    }

    public int Read(Span<byte> out_)
    {
        int n = 0;
        while (n < out_.Length && !_finished)
        {
            if (_storedRemaining > 0)
            {
                int k = Math.Min(out_.Length - n, _storedRemaining);
                var stored = out_.Slice(n, k);
                _input.ReadInto(stored);
                _core.Remember(stored);
                _storedRemaining -= k;
                n += k;
                continue;
            }
            if (_chunkIsLzma && _chunkUnpacked > 0)
            {
                int got = _core.Decode(_rc, out_[n..], _chunkUnpacked);
                _chunkUnpacked -= got;
                n += got;
                if (_chunkUnpacked == 0)
                {
                    if (_core.PendingLen > 0) throw ArchiveException.Corrupt("LZMA2 match crosses chunk");
                    int used = (int)(_input.Consumed - _chunkPackedStart);
                    if (used > _chunkPacked) throw ArchiveException.Corrupt("LZMA2 packed size");
                    for (int i = used; i < _chunkPacked; i++) _input.Byte();
                    _chunkIsLzma = false;
                }
                if (got == 0 && _chunkUnpacked > 0) throw ArchiveException.Corrupt("LZMA2 chunk stalled");
                continue;
            }
            if (!NextChunk()) break;
        }
        return n;
    }

    /// <summary>Input bytes read ahead past the end of the LZMA2 stream.</summary>
    internal byte[] RemainingBuffered() => _input.RemainingBuffered();
    internal long InputConsumed => _input.Consumed;
}
