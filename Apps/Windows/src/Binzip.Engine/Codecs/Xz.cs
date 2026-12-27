// SPDX-License-Identifier: MIT
// BinzipEngine - .xz container decoder (stream header, blocks with filter chains, checks,
// index skipping, concatenated streams) and writer (one LZMA2 block, CRC64 check).

using System.Security.Cryptography;

namespace Binzip.Engine;

/// <summary>Reads only as much from the base as requested, one call at a time (no read-ahead).</summary>
internal sealed class ExactReadStream : IReadStream
{
    readonly PushbackReadStream _base;
    public ExactReadStream(PushbackReadStream b) => _base = b;
    public int Read(Span<byte> buffer) => _base.Read(buffer);
}

public sealed class XzDecodeStream : IReadStream
{
    readonly PushbackReadStream _input;
    int _checkType;
    IReadStream? _block;
    Lzma2DecodeStream? _lzma2;
    long _blockStart;
    Crc32 _crc32;
    Crc64 _crc64;
    IncrementalHash? _sha;
    bool _finished;
    bool _inStream;

    public XzDecodeStream(IReadStream stream)
    {
        _input = new PushbackReadStream(stream);
        ReadStreamHeader();
    }

    public static bool Probe(ReadOnlySpan<byte> head)
        => head.Length >= 6 && head[0] == 0xFD && head[1] == 0x37 && head[2] == 0x7A && head[3] == 0x58 && head[4] == 0x5A && head[5] == 0;

    void ReadStreamHeader()
    {
        var h = _input.ReadExactly(12);
        if (!Probe(h)) throw ArchiveException.Corrupt("not an xz stream");
        if (h[6] != 0 || (h[7] & 0xF0) != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedFormat, "xz stream flags");
        if (Crc32.Checksum(h.AsSpan(6, 2)) != LE.U32(h, 8)) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "xz stream header");
        _checkType = h[7] & 0x0F;
        _inStream = true;
    }

    static readonly int[] CheckSizes = [0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64];
    int CheckSize => CheckSizes[_checkType];

    static ulong Varint(ByteCursor c)
    {
        ulong v = 0;
        for (int i = 0; i < 9; i++)
        {
            byte b = c.U8();
            v |= (ulong)(b & 0x7F) << (7 * i);
            if ((b & 0x80) == 0) return v;
        }
        throw ArchiveException.Corrupt("xz varint");
    }

    /// <summary>Starts the next block; returns false when the index (end of stream) is reached.</summary>
    bool StartBlock()
    {
        byte first = _input.ReadExactly(1)[0];
        if (first == 0)
        {
            SkipIndexAndFooter();
            return false;
        }
        int headerSize = (first + 1) * 4;
        var header = new byte[headerSize];
        header[0] = first;
        _input.ReadFully(header.AsSpan(1));
        if (Crc32.Checksum(header.AsSpan(0, headerSize - 4)) != LE.U32(header, headerSize - 4))
            throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "xz block header");
        var c = new ByteCursor(header[..(headerSize - 4)], 1);
        byte flags = c.U8();
        int filterCount = (flags & 3) + 1;
        if ((flags & 0x40) != 0) Varint(c);
        if ((flags & 0x80) != 0) Varint(c);
        var filters = new List<(ulong Id, byte[] Props)>();
        for (int i = 0; i < filterCount; i++)
        {
            ulong id = Varint(c);
            int size = (int)Varint(c);
            filters.Add((id, c.Take(size)));
        }
        var last = filters[^1];
        if (last.Id != 0x21 || last.Props.Length != 1)
            throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, "xz filter chain must end with LZMA2");
        _blockStart = _input.Consumed;
        var l2 = new Lzma2DecodeStream(new ExactReadStream(_input), Lzma2DecodeStream.DictionarySize(last.Props[0]));
        _lzma2 = l2;
        IReadStream s = l2;
        for (int i = filters.Count - 2; i >= 0; i--)
        {
            var (id, props) = filters[i];
            s = id switch
            {
                0x03 when props.Length == 1 => new DeltaDecodeStream(s, props[0] + 1),
                0x03 => throw ArchiveException.Corrupt("xz delta props"),
                0x04 => new BcjX86DecodeStream(s, props.Length == 4 ? LE.U32(props, 0) : 0),
                0x07 => new BcjArmDecodeStream(s),
                0x0A => new BcjArm64DecodeStream(s),
                _ => throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"xz filter 0x{id:x}"),
            };
        }
        _block = s;
        _crc32 = new Crc32();
        _crc64 = new Crc64();
        _sha?.Dispose();
        _sha = _checkType == 10 ? IncrementalHash.CreateHash(HashAlgorithmName.SHA256) : null;
        return true;
    }

    void FinishBlock()
    {
        // give back LZMA2 read-ahead, then skip padding and read the check
        if (_lzma2 != null) _input.Unread(_lzma2.RemainingBuffered());
        long compressed = _input.Consumed - _blockStart;
        int pad = (int)((4 - compressed % 4) % 4);
        var padding = _input.ReadExactly(pad);
        if (padding.Any(b => b != 0)) throw ArchiveException.Corrupt("xz block padding");
        var check = _input.ReadExactly(CheckSize);
        switch (_checkType)
        {
            case 1:
                if (LE.U32(check, 0) != _crc32.Value) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "xz CRC32");
                break;
            case 4:
                if (LE.U64(check, 0) != _crc64.Value) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "xz CRC64");
                break;
            case 10:
                if (!check.AsSpan().SequenceEqual(_sha!.GetHashAndReset())) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "xz SHA-256");
                break;
        }
        _block = null;
        _lzma2 = null;
    }

    void SkipIndexAndFooter()
    {
        // Index: count records, then each record (unpadded size, uncompressed size), padding, CRC32.
        var raw = new List<byte> { 0 };
        ulong Vli()
        {
            ulong v = 0;
            for (int i = 0; i < 9; i++)
            {
                byte b = _input.ReadExactly(1)[0];
                raw.Add(b);
                v |= (ulong)(b & 0x7F) << (7 * i);
                if ((b & 0x80) == 0) return v;
            }
            throw ArchiveException.Corrupt("xz index");
        }
        ulong records = Vli();
        for (ulong i = 0; i < records; i++) { Vli(); Vli(); }
        int pad = (4 - raw.Count % 4) % 4;
        raw.AddRange(_input.ReadExactly(pad));
        var crc = _input.ReadExactly(4);
        if (Crc32.Checksum(raw.ToArray()) != LE.U32(crc, 0)) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "xz index");
        var footer = _input.ReadExactly(12);
        if (footer[10] != 0x59 || footer[11] != 0x5A) throw ArchiveException.Corrupt("xz footer");
        _inStream = false;
    }

    public int Read(Span<byte> buffer)
    {
        if (buffer.Length == 0) return 0;
        while (!_finished)
        {
            if (!_inStream)
            {
                // stream padding (zeros) or another stream
                var b = new byte[4];
                int n0 = _input.Read(b);
                if (n0 == 0) { _finished = true; break; }
                if (n0 < 4) _input.ReadFully(b.AsSpan(n0));
                if (b[0] == 0 && b[1] == 0 && b[2] == 0 && b[3] == 0) continue;
                _input.Unread(b);
                ReadStreamHeader();
                continue;
            }
            if (_block == null)
            {
                if (!StartBlock()) continue;
            }
            int n = _block!.Read(buffer);
            if (n > 0)
            {
                var chunk = buffer[..n];
                switch (_checkType)
                {
                    case 1: _crc32.Update(chunk); break;
                    case 4: _crc64.Update(chunk); break;
                    case 10: _sha!.AppendData(chunk); break;
                }
                return n;
            }
            FinishBlock();
        }
        return 0;
    }
}

public sealed class XzWriteStream : IWriteStream, IDisposable
{
    readonly IWriteStream _output;
    readonly LzmaEncoderOptions _options;
    CountingWriteStream? _counter;
    Lzma2EncodeStream? _encoder;
    Crc64 _crc64;
    long _uncompressed;
    int _headerSize;
    bool _finished;

    /// <summary>Stream flags: check type 4 = CRC64.</summary>
    static readonly byte[] Flags = [0x00, 0x04];

    public XzWriteStream(IWriteStream output, LzmaEncoderOptions? options = null)
    {
        _output = output;
        _options = options ?? new LzmaEncoderOptions(6);
        var h = new ByteBuilder();
        h.Add([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]);
        h.Add(Flags);
        h.LE32(Crc32.Checksum(Flags));
        output.Write(h.Span);
    }

    internal static void Varint(ByteBuilder b, ulong v)
    {
        while (v >= 0x80)
        {
            b.Add((byte)((v & 0x7F) | 0x80));
            v >>= 7;
        }
        b.Add((byte)v);
    }

    /// <summary>The block starts with the first byte, so an empty input gives a stream without blocks (like xz).</summary>
    void StartBlock()
    {
        var c = new CountingWriteStream(_output);
        var enc = new Lzma2EncodeStream(c, _options);
        // block header: size, flags (one filter, no sizes), LZMA2 filter with its property
        var h = new ByteBuilder();
        h.Add([0, 0x00, 0x21, 0x01, enc.DictionaryProperty]);
        while ((h.Count + 4) % 4 != 0) h.Add(0);
        h[0] = (byte)((h.Count + 4) / 4 - 1);
        h.LE32(Crc32.Checksum(h.Span));
        _output.Write(h.Span);
        _headerSize = h.Count;
        _counter = c;
        _encoder = enc;
    }

    public void Write(ReadOnlySpan<byte> buffer)
    {
        if (buffer.Length == 0) return;
        if (_encoder == null) StartBlock();
        _crc64.Update(buffer);
        _uncompressed += buffer.Length;
        _encoder!.Write(buffer);
    }

    public void Dispose() => _encoder?.Dispose();

    public void Finish()
    {
        if (_finished) return;
        _finished = true;
        var index = new ByteBuilder();
        index.Add(0x00);
        if (_encoder != null && _counter != null)
        {
            _encoder.Finish();
            _encoder.Dispose();
            long compressed = _counter.Count;
            int pad = (int)((4 - compressed % 4) % 4);
            var tail = new ByteBuilder();
            tail.Zeros(pad);
            tail.LE64(_crc64.Value);
            _output.Write(tail.Span);
            Varint(index, 1);
            Varint(index, (ulong)(_headerSize + compressed + 8));
            Varint(index, (ulong)_uncompressed);
        }
        else Varint(index, 0);
        while (index.Count % 4 != 0) index.Add(0);
        index.LE32(Crc32.Checksum(index.Span));
        _output.Write(index.Span);

        var footerBody = new ByteBuilder();
        footerBody.LE32((uint)(index.Count / 4 - 1));
        footerBody.Add(Flags);
        var footer = new ByteBuilder();
        footer.LE32(Crc32.Checksum(footerBody.Span));
        footer.Add(footerBody.Span);
        footer.Add([0x59, 0x5A]);
        _output.Write(footer.Span);
    }
}
