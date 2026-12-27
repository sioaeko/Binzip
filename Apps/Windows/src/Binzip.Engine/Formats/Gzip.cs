// SPDX-License-Identifier: MIT
// BinzipEngine - gzip (RFC 1952) reader and writer, including multi-member files.

namespace Binzip.Engine;

public sealed class GzipDecodeStream : IReadStream
{
    readonly PushbackReadStream _input;
    InflateStream? _inflater;
    Crc32 _crc;
    uint _size;
    bool _finished;
    public string? OriginalName { get; private set; }
    public DateTime? Modified { get; private set; }

    public GzipDecodeStream(IReadStream stream)
    {
        _input = new PushbackReadStream(stream);
        ReadHeader(true);
    }

    public static bool Probe(ReadOnlySpan<byte> head) => head.Length >= 3 && head[0] == 0x1F && head[1] == 0x8B && head[2] == 8;

    byte[] ZString()
    {
        var s = new List<byte>();
        while (true)
        {
            byte b = _input.ReadExactly(1)[0];
            if (b == 0) break;
            s.Add(b);
            if (s.Count > 65536) throw ArchiveException.Corrupt("gzip header string");
        }
        return s.ToArray();
    }

    void ReadHeader(bool first)
    {
        var h = _input.ReadExactly(10);
        if (!Probe(h)) throw ArchiveException.Corrupt("not a gzip member");
        byte flags = h[3];
        uint mtime = LE.U32(h, 4);
        if (first && mtime != 0) Modified = DosDateTime.FromUnix(mtime);
        if ((flags & 0x04) != 0)
        {
            var x = _input.ReadExactly(2);
            _input.ReadExactly(LE.U16(x, 0));
        }
        if ((flags & 0x08) != 0)
        {
            var n = ZString();
            if (first) OriginalName = TextDecoding.Decode(n, 0);
        }
        if ((flags & 0x10) != 0) ZString();
        if ((flags & 0x02) != 0) _input.ReadExactly(2);
        _inflater = new InflateStream(_input);
        _crc = new Crc32();
        _size = 0;
    }

    public int Read(Span<byte> buffer)
    {
        if (buffer.Length == 0) return 0;
        while (!_finished)
        {
            var inf = _inflater;
            if (inf == null) break;
            int n = inf.Read(buffer);
            if (n > 0)
            {
                _crc.Update(buffer[..n]);
                _size = unchecked(_size + (uint)n);
                return n;
            }
            _input.Unread(inf.TakeUnusedInput());
            var trailer = _input.ReadExactly(8);
            if (LE.U32(trailer, 0) != _crc.Value) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "gzip CRC");
            if (LE.U32(trailer, 4) != _size) throw ArchiveException.Corrupt("gzip size mismatch");
            // another member?
            var next = _input.ReadUpTo(3);
            if (next.Length == 3 && Probe(next))
            {
                _input.Unread(next);
                ReadHeader(false);
            }
            else _finished = true;
        }
        return 0;
    }
}

/// <summary>gzip writer: wraps deflate output with header and trailer.</summary>
public sealed class GzipWriteStream : IWriteStream, IDisposable
{
    readonly IWriteStream _output;
    readonly DeflateWriteStream _deflate;
    Crc32 _crc;
    uint _size;

    public GzipWriteStream(IWriteStream output, int level, string? name = null, DateTime? modified = null)
    {
        _output = output;
        var h = new ByteBuilder();
        h.Add([0x1F, 0x8B, 8, (byte)(name == null ? 0 : 0x08)]);
        h.LE32(modified is DateTime m ? unchecked((uint)DosDateTime.ToUnix(m)) : 0);
        h.Add((byte)(level >= 9 ? 2 : (level <= 1 ? 4 : 0)));
        h.Add(11); // NTFS
        if (name != null)
        {
            h.Add(System.Text.Encoding.UTF8.GetBytes(name));
            h.Add(0);
        }
        output.Write(h.Span);
        _deflate = new DeflateWriteStream(level, output);
    }

    public void Write(ReadOnlySpan<byte> buffer)
    {
        _crc.Update(buffer);
        _size = unchecked(_size + (uint)buffer.Length);
        _deflate.Write(buffer);
    }

    public void Dispose() => _deflate.Dispose();

    public void Finish()
    {
        _deflate.Finish();
        var t = new ByteBuilder(8);
        t.LE32(_crc.Value);
        t.LE32(_size);
        _output.Write(t.Span);
    }
}
