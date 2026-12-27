// SPDX-License-Identifier: MIT
// BinzipEngine - pull based byte streams used to chain sources, decryptors and decoders.

using System.Buffers;

namespace Binzip.Engine;

/// <summary>A sequential byte source. <c>Read</c> returns 0 only at the end of the stream.</summary>
public interface IReadStream
{
    int Read(Span<byte> buffer);
}

/// <summary>A sequential byte sink.</summary>
public interface IWriteStream
{
    void Write(ReadOnlySpan<byte> buffer);
}

public static class StreamExtensions
{
    /// <summary>Reads exactly <paramref name="count"/> bytes or throws Truncated.</summary>
    public static byte[] ReadExactly(this IReadStream s, int count)
    {
        var out_ = new byte[count];
        s.ReadFully(out_);
        return out_;
    }

    public static void ReadFully(this IReadStream s, Span<byte> buffer)
    {
        int done = 0;
        while (done < buffer.Length)
        {
            int n = s.Read(buffer[done..]);
            if (n == 0) throw new ArchiveException(ArchiveErrorCode.Truncated);
            done += n;
        }
    }

    /// <summary>Reads up to <paramref name="count"/> bytes (fewer only at end of stream).</summary>
    public static byte[] ReadUpTo(this IReadStream s, int count)
    {
        var out_ = new byte[count];
        int done = 0;
        while (done < count)
        {
            int n = s.Read(out_.AsSpan(done));
            if (n == 0) break;
            done += n;
        }
        if (done < count) Array.Resize(ref out_, done);
        return out_;
    }

    /// <summary>Discards <paramref name="count"/> bytes. Returns how many were actually skipped.</summary>
    public static long Skip(this IReadStream s, long count)
    {
        long left = count;
        var scratch = ArrayPool<byte>.Shared.Rent(64 * 1024);
        try
        {
            while (left > 0)
            {
                int want = (int)Math.Min(scratch.Length, left);
                int n = s.Read(scratch.AsSpan(0, want));
                if (n == 0) break;
                left -= n;
            }
        }
        finally { ArrayPool<byte>.Shared.Return(scratch); }
        return count - left;
    }

    /// <summary>Reads everything that is left.</summary>
    public static byte[] ReadAll(this IReadStream s, int limit = int.MaxValue)
    {
        if (limit <= 0) return [];
        var ms = new MemoryStream();
        var chunk = new byte[Math.Min(limit, 64 * 1024)];
        while (ms.Length < limit)
        {
            int want = (int)Math.Min(chunk.Length, limit - ms.Length);
            int n = s.Read(chunk.AsSpan(0, want));
            if (n == 0) break;
            ms.Write(chunk, 0, n);
        }
        return ms.ToArray();
    }

    /// <summary>Pumps the whole stream into <paramref name="sink"/>, calling <paramref name="progress"/> with each chunk size.</summary>
    public static void CopyTo(this IReadStream s, IWriteStream sink, int bufferSize = 256 * 1024, Action<int>? progress = null)
    {
        var buf = ArrayPool<byte>.Shared.Rent(bufferSize);
        try
        {
            while (true)
            {
                int n = s.Read(buf.AsSpan(0, bufferSize));
                if (n == 0) break;
                sink.Write(buf.AsSpan(0, n));
                progress?.Invoke(n);
            }
        }
        finally { ArrayPool<byte>.Shared.Return(buf); }
    }

    public static void Write(this IWriteStream s, byte[] bytes) => s.Write(bytes.AsSpan());
}

/// <summary>Stream over an in-memory byte array.</summary>
public sealed class MemoryReadStream : IReadStream
{
    readonly byte[] _data;
    readonly int _end;
    int _pos;

    public MemoryReadStream(byte[] data) : this(data, 0, data.Length) { }

    public MemoryReadStream(byte[] data, int offset, int count)
    {
        _data = data;
        _pos = offset;
        _end = offset + count;
    }

    public int Read(Span<byte> buffer)
    {
        int n = Math.Min(buffer.Length, _end - _pos);
        if (n <= 0) return 0;
        _data.AsSpan(_pos, n).CopyTo(buffer);
        _pos += n;
        return n;
    }
}

/// <summary>Collects written bytes in memory.</summary>
public sealed class MemoryWriteStream : IWriteStream
{
    readonly MemoryStream _ms = new();
    public void Write(ReadOnlySpan<byte> buffer) => _ms.Write(buffer);
    public byte[] Data => _ms.ToArray();
    public long Count => _ms.Length;
}

/// <summary>Discards everything (used by "test archive").</summary>
public sealed class NullWriteStream : IWriteStream
{
    public void Write(ReadOnlySpan<byte> buffer) { }
}

/// <summary>Limits another stream to <c>count</c> bytes.</summary>
public sealed class LimitedReadStream : IReadStream
{
    readonly IReadStream _base;
    public long Remaining { get; private set; }

    public LimitedReadStream(IReadStream b, long count)
    {
        _base = b;
        Remaining = count;
    }

    public int Read(Span<byte> buffer)
    {
        if (Remaining <= 0 || buffer.Length == 0) return 0;
        int want = (int)Math.Min(buffer.Length, Remaining);
        int n = _base.Read(buffer[..want]);
        if (n == 0) throw new ArchiveException(ArchiveErrorCode.Truncated);
        Remaining -= n;
        return n;
    }
}

/// <summary>Computes CRC32 of everything read and verifies it at the end of the stream.</summary>
public sealed class CrcCheckingStream : IReadStream
{
    readonly IReadStream _base;
    readonly uint? _expected;
    readonly long? _expectedSize;
    Crc32 _crc = new();
    public long Count { get; private set; }

    public CrcCheckingStream(IReadStream b, uint? expectedCrc, long? expectedSize = null)
    {
        _base = b;
        _expected = expectedCrc;
        _expectedSize = expectedSize;
    }

    public uint Value => _crc.Value;

    public int Read(Span<byte> buffer)
    {
        int n = _base.Read(buffer);
        if (n > 0)
        {
            _crc.Update(buffer[..n]);
            Count += n;
        }
        else if (buffer.Length > 0)
        {
            if (_expectedSize is long size && size >= 0 && size != Count)
                throw new ArchiveException(ArchiveErrorCode.Corrupted, $"size mismatch (expected {size}, got {Count})");
            if (_expected is uint e && e != _crc.Value)
                throw new ArchiveException(ArchiveErrorCode.CrcMismatch);
        }
        return n;
    }
}

/// <summary>Write stream that forwards to a delegate.</summary>
public sealed class DelegateWriteStream : IWriteStream
{
    public delegate void SpanAction(ReadOnlySpan<byte> data);
    readonly SpanAction _body;
    public DelegateWriteStream(SpanAction body) => _body = body;
    public void Write(ReadOnlySpan<byte> buffer) => _body(buffer);
}

/// <summary>Stream that concatenates several streams.</summary>
public sealed class ConcatReadStream : IReadStream
{
    readonly IReadStream?[] _streams;
    int _index;

    public ConcatReadStream(IEnumerable<IReadStream> streams) => _streams = streams.ToArray();

    public int Read(Span<byte> buffer)
    {
        if (buffer.Length == 0) return 0;
        while (_index < _streams.Length)
        {
            int n = _streams[_index]!.Read(buffer);
            if (n > 0) return n;
            _streams[_index] = null;
            _index++;
        }
        return 0;
    }
}

/// <summary>Stream that can push bytes back in front of what is still unread.</summary>
public sealed class PushbackReadStream : IReadStream
{
    readonly IReadStream _base;
    byte[] _pending = [];
    int _pendingPos;
    public long Consumed { get; private set; }

    public PushbackReadStream(IReadStream b) => _base = b;

    public void Unread(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length == 0) return;
        var rest = _pending.AsSpan(_pendingPos);
        var merged = new byte[bytes.Length + rest.Length];
        bytes.CopyTo(merged);
        rest.CopyTo(merged.AsSpan(bytes.Length));
        _pending = merged;
        _pendingPos = 0;
        Consumed -= bytes.Length;
    }

    public int Read(Span<byte> buffer)
    {
        if (_pendingPos < _pending.Length)
        {
            int n = Math.Min(buffer.Length, _pending.Length - _pendingPos);
            _pending.AsSpan(_pendingPos, n).CopyTo(buffer);
            _pendingPos += n;
            Consumed += n;
            return n;
        }
        int r = _base.Read(buffer);
        Consumed += r;
        return r;
    }
}

/// <summary>Counts bytes passing through to another stream.</summary>
public sealed class CountingWriteStream : IWriteStream
{
    readonly IWriteStream _base;
    public long Count { get; private set; }
    public CountingWriteStream(IWriteStream b) => _base = b;
    public void Write(ReadOnlySpan<byte> buffer)
    {
        Count += buffer.Length;
        _base.Write(buffer);
    }
}

/// <summary>Adapts a .NET Stream for writing.</summary>
public sealed class StreamWriteAdapter : IWriteStream
{
    readonly Stream _s;
    public StreamWriteAdapter(Stream s) => _s = s;
    public void Write(ReadOnlySpan<byte> buffer)
    {
        try { _s.Write(buffer); }
        catch (IOException e) { throw new ArchiveException(ArchiveErrorCode.Io, e.Message); }
    }
}

/// <summary>Adapts a .NET Stream for reading.</summary>
public sealed class StreamReadAdapter : IReadStream
{
    readonly Stream _s;
    public StreamReadAdapter(Stream s) => _s = s;
    public int Read(Span<byte> buffer)
    {
        try { return _s.Read(buffer); }
        catch (IOException e) { throw new ArchiveException(ArchiveErrorCode.Io, e.Message); }
    }
}
