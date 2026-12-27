// SPDX-License-Identifier: MIT
// BinzipEngine - branch converters (BCJ) and delta filter used by 7z and xz.
// Each decoder is a read stream that converts data produced by an inner stream.

namespace Binzip.Engine;

/// <summary>Base class for in-place converting filters that may need to hold back a few bytes.</summary>
internal abstract class ConvertingStream : IReadStream
{
    protected readonly IReadStream Base;
    readonly byte[] _buf = new byte[64 * 1024 + 16];
    int _start;     // converted bytes ready in [start, ready)
    int _ready;
    int _filled;    // total valid bytes in buf
    bool _eof;

    protected ConvertingStream(IReadStream b) => Base = b;

    /// <summary>Converts data[0..count) in place; returns how many bytes are final. <paramref name="last"/> is true at EOF.</summary>
    protected abstract int Convert(Span<byte> data, bool last);

    public int Read(Span<byte> out_)
    {
        if (out_.Length == 0) return 0;
        while (_start == _ready)
        {
            // move unconverted tail to front
            int tail = _filled - _ready;
            if (tail > 0 && _ready > 0) Array.Copy(_buf, _ready, _buf, 0, tail);
            _filled = tail;
            _start = 0;
            _ready = 0;
            if (_eof)
            {
                if (_filled == 0) return 0;
                Convert(_buf.AsSpan(0, _filled), true);
                _ready = _filled;
                continue;
            }
            int n = Base.Read(_buf.AsSpan(_filled, 64 * 1024 - _filled));
            if (n == 0) { _eof = true; continue; }
            _filled += n;
            _ready = Convert(_buf.AsSpan(0, _filled), false);
        }
        int k = Math.Min(out_.Length, _ready - _start);
        _buf.AsSpan(_start, k).CopyTo(out_);
        _start += k;
        return k;
    }
}

/// <summary>x86 BCJ decoder: converts absolute CALL/JMP targets (E8/E9) back to relative.</summary>
internal sealed class BcjX86DecodeStream : ConvertingStream
{
    uint _nowPos;
    uint _prevPos = unchecked((uint)-5);
    uint _prevMask;

    public BcjX86DecodeStream(IReadStream b, uint startOffset = 0) : base(b) => _nowPos = startOffset;

    static readonly bool[] Allowed = [true, true, true, false, true, false, false, false];
    static readonly int[] BitNumber = [0, 1, 2, 2, 3, 3, 3, 3];

    static bool IsMsByte(byte b) => b == 0 || b == 0xFF;

    protected override int Convert(Span<byte> data, bool last)
    {
        int size = data.Length;
        if (size < 5) return last ? size : 0;
        unchecked
        {
            if (_nowPos - _prevPos > 5) _prevPos = _nowPos - 5;
            int limit = size - 5;
            int pos = 0;
            while (pos <= limit)
            {
                byte b = data[pos];
                if (b != 0xE8 && b != 0xE9)
                {
                    pos++;
                    continue;
                }
                uint offset = _nowPos + (uint)pos - _prevPos;
                _prevPos = _nowPos + (uint)pos;
                if (offset > 5) _prevMask = 0;
                else
                {
                    for (uint k = 0; k < offset; k++)
                    {
                        _prevMask &= 0x77;
                        _prevMask <<= 1;
                    }
                }
                b = data[pos + 4];
                if (IsMsByte(b) && Allowed[(_prevMask >> 1) & 7] && (_prevMask >> 1) < 0x10)
                {
                    uint src = ((uint)b << 24) | ((uint)data[pos + 3] << 16) | ((uint)data[pos + 2] << 8) | data[pos + 1];
                    uint dest;
                    while (true)
                    {
                        dest = src - (_nowPos + (uint)pos + 5);
                        if (_prevMask == 0) break;
                        int i = BitNumber[(_prevMask >> 1) & 7] * 8;
                        b = (byte)(dest >> (24 - i));
                        if (!IsMsByte(b)) break;
                        src = dest ^ ((1u << (32 - i)) - 1);
                    }
                    data[pos + 4] = ((dest >> 24) & 1) != 0 ? (byte)0xFF : (byte)0x00;
                    data[pos + 3] = (byte)(dest >> 16);
                    data[pos + 2] = (byte)(dest >> 8);
                    data[pos + 1] = (byte)dest;
                    pos += 5;
                    _prevMask = 0;
                }
                else
                {
                    pos++;
                    _prevMask |= 1;
                    if (IsMsByte(b)) _prevMask |= 0x10;
                }
            }
            int done = last ? size : pos;
            _nowPos += (uint)done;
            return done;
        }
    }
}

/// <summary>ARM64 BCJ decoder (BL and ADRP instructions).</summary>
internal sealed class BcjArm64DecodeStream : ConvertingStream
{
    uint _pc;

    public BcjArm64DecodeStream(IReadStream b) : base(b) { }

    protected override int Convert(Span<byte> data, bool last)
    {
        int size = data.Length;
        int i = 0;
        unchecked
        {
            while (i + 4 <= size)
            {
                uint ins = data[i] | ((uint)data[i + 1] << 8) | ((uint)data[i + 2] << 16) | ((uint)data[i + 3] << 24);
                uint p = _pc + (uint)i;
                if ((ins >> 26) == 0x25)
                { // BL
                    uint src = ins & 0x03FFFFFF;
                    ins = 0x94000000 | ((src - (p >> 2)) & 0x03FFFFFF);
                }
                else if ((ins & 0x9F000000) == 0x90000000)
                { // ADRP
                    uint src = ((ins >> 29) & 3) | ((ins >> 3) & 0x001FFFFC);
                    if (((src + 0x00020000) & 0x001C0000) == 0)
                    {
                        uint dest = src - (p >> 12);
                        ins &= 0x9000001F;
                        ins |= (dest & 3) << 29;
                        ins |= (dest & 0x0003FFFC) << 3;
                        ins |= (0 - (dest & 0x00020000)) & 0x00E00000;
                    }
                }
                data[i] = (byte)ins; data[i + 1] = (byte)(ins >> 8);
                data[i + 2] = (byte)(ins >> 16); data[i + 3] = (byte)(ins >> 24);
                i += 4;
            }
            int done = last ? size : i;
            _pc += (uint)i;
            return done;
        }
    }
}

/// <summary>ARM (little endian) BL converter.</summary>
internal sealed class BcjArmDecodeStream : ConvertingStream
{
    uint _pc;

    public BcjArmDecodeStream(IReadStream b) : base(b) { }

    protected override int Convert(Span<byte> data, bool last)
    {
        int size = data.Length;
        int i = 0;
        unchecked
        {
            while (i + 4 <= size)
            {
                if (data[i + 3] == 0xEB)
                {
                    uint src = data[i] | ((uint)data[i + 1] << 8) | ((uint)data[i + 2] << 16);
                    uint dest = ((src << 2) - (_pc + (uint)i + 8)) >> 2;
                    data[i] = (byte)dest; data[i + 1] = (byte)(dest >> 8); data[i + 2] = (byte)(dest >> 16);
                }
                i += 4;
            }
            _pc += (uint)i;
        }
        return last ? size : i;
    }
}

/// <summary>Delta filter decoder.</summary>
internal sealed class DeltaDecodeStream : IReadStream
{
    readonly IReadStream _base;
    readonly int _distance;
    readonly byte[] _history = new byte[256];
    int _pos;

    public DeltaDecodeStream(IReadStream b, int distance)
    {
        _base = b;
        _distance = Math.Clamp(distance, 1, 256);
    }

    public int Read(Span<byte> buffer)
    {
        int n = _base.Read(buffer);
        for (int i = 0; i < n; i++)
        {
            byte v = (byte)(buffer[i] + _history[(_pos - _distance + 256) & 255]);
            _history[_pos & 255] = v;
            buffer[i] = v;
            _pos++;
        }
        return n;
    }
}

/// <summary>
/// BCJ2 decoder (7z): x86 branch converter with separate CALL / JUMP target streams and a
/// range coded selector stream.
/// </summary>
internal sealed class Bcj2DecodeStream : IReadStream
{
    readonly ByteInput _main, _call, _jump, _rc;
    uint _range = 0xFFFFFFFF;
    uint _code;
    readonly ushort[] _probs = Enumerable.Repeat((ushort)1024, 258).ToArray();
    byte _prevByte;
    uint _outPos;
    long _remaining;
    readonly byte[] _pending = new byte[4];
    int _pendingPos = 4;
    bool _started;

    public Bcj2DecodeStream(IReadStream main, IReadStream call, IReadStream jump, IReadStream rangeCoded, long outSize)
    {
        _main = new ByteInput(main);
        _call = new ByteInput(call);
        _jump = new ByteInput(jump);
        _rc = new ByteInput(rangeCoded);
        _remaining = outSize;
    }

    bool DecodeBit(int i)
    {
        uint bound = (_range >> 11) * _probs[i];
        bool bit;
        if (_code < bound)
        {
            _range = bound;
            _probs[i] += (ushort)((2048 - _probs[i]) >> 5);
            bit = false;
        }
        else
        {
            _range -= bound;
            _code -= bound;
            _probs[i] -= (ushort)(_probs[i] >> 5);
            bit = true;
        }
        if (_range < (1u << 24))
        {
            _range <<= 8;
            _code = (_code << 8) | _rc.Byte();
        }
        return bit;
    }

    public int Read(Span<byte> out_)
    {
        if (!_started)
        {
            _started = true;
            for (int i = 0; i < 5; i++) _code = (_code << 8) | _rc.Byte();
        }
        int n = 0;
        while (n < out_.Length && _remaining > 0)
        {
            if (_pendingPos < 4)
            {
                out_[n++] = _pending[_pendingPos++];
                _remaining--;
                continue;
            }
            byte b;
            try { b = _main.Byte(); }
            catch (ArchiveException) { if (n > 0) break; throw; }
            out_[n++] = b;
            _remaining--;
            _outPos = unchecked(_outPos + 1);
            bool isJ = (b & 0xFE) == 0xE8 || (_prevByte == 0x0F && (b & 0xF0) == 0x80);
            if (!isJ)
            {
                _prevByte = b;
                continue;
            }
            int probIndex = b == 0xE8 ? _prevByte : (b == 0xE9 ? 256 : 257);
            if (DecodeBit(probIndex))
            {
                var s = b == 0xE8 ? _call : _jump;
                uint src = ((uint)s.Byte() << 24) | ((uint)s.Byte() << 16) | ((uint)s.Byte() << 8) | s.Byte();
                uint dest = unchecked(src - (_outPos + 4));
                _pending[0] = (byte)dest; _pending[1] = (byte)(dest >> 8); _pending[2] = (byte)(dest >> 16); _pending[3] = (byte)(dest >> 24);
                _pendingPos = 0;
                _outPos = unchecked(_outPos + 4);
                _prevByte = (byte)(dest >> 24);
            }
            else _prevByte = b;
        }
        return n;
    }
}
