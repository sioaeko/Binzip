// SPDX-License-Identifier: MIT
// BinzipEngine - random access byte sources (files, split volumes, memory).

using System.Buffers.Binary;
using Microsoft.Win32.SafeHandles;

namespace Binzip.Engine;

public interface IRandomAccessSource
{
    long Size { get; }
    /// <summary>Reads up to buffer.Length bytes at <paramref name="offset"/>. Returns 0 at/after the end.</summary>
    int Read(long offset, Span<byte> buffer);
}

public static class SourceExtensions
{
    public static byte[] Bytes(this IRandomAccessSource s, long offset, int count)
    {
        var out_ = new byte[count];
        s.ReadExact(offset, out_);
        return out_;
    }

    public static void ReadExact(this IRandomAccessSource s, long offset, Span<byte> buffer)
    {
        int done = 0;
        while (done < buffer.Length)
        {
            int n = s.Read(offset + done, buffer[done..]);
            if (n == 0) throw new ArchiveException(ArchiveErrorCode.Truncated);
            done += n;
        }
    }

    /// <summary>Like <see cref="Bytes"/> but returns fewer bytes at the end of the source.</summary>
    public static byte[] BytesUpTo(this IRandomAccessSource s, long offset, int count)
    {
        int n = (int)Math.Max(0, Math.Min(count, s.Size - offset));
        return n == 0 ? [] : s.Bytes(offset, n);
    }

    public static SourceStream Stream(this IRandomAccessSource s, long offset, long? length = null)
        => new(s, offset, length ?? (s.Size - offset));
}

/// <summary>A file opened for reading.</summary>
public sealed class FileSource : IRandomAccessSource, IDisposable
{
    readonly SafeFileHandle _handle;
    public string Path { get; }
    public long Size { get; }

    public FileSource(string path)
    {
        Path = path;
        try
        {
            _handle = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            Size = RandomAccess.GetLength(_handle);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new ArchiveException(ArchiveErrorCode.Io, $"cannot open {path} ({e.Message})");
        }
    }

    public int Read(long offset, Span<byte> buffer)
    {
        if (offset >= Size || buffer.Length == 0) return 0;
        try { return RandomAccess.Read(_handle, buffer, offset); }
        catch (IOException e) { throw new ArchiveException(ArchiveErrorCode.Io, $"cannot read ({e.Message})"); }
    }

    public void Dispose() => _handle.Dispose();
}

/// <summary>Several files read as one continuous source (split archives: .001/.002, .z01..., etc.).</summary>
public sealed class MultiFileSource : IRandomAccessSource, IDisposable
{
    public IReadOnlyList<IRandomAccessSource> Parts { get; }
    readonly long[] _starts;
    public long Size { get; }

    public MultiFileSource(IReadOnlyList<IRandomAccessSource> parts)
    {
        Parts = parts;
        _starts = new long[parts.Count];
        long total = 0;
        for (int i = 0; i < parts.Count; i++)
        {
            _starts[i] = total;
            total += parts[i].Size;
        }
        Size = total;
    }

    public int Read(long offset, Span<byte> buffer)
    {
        if (offset >= Size || buffer.Length == 0) return 0;
        int lo = PartIndex(offset);
        long local = offset - _starts[lo];
        int avail = (int)Math.Min(buffer.Length, Parts[lo].Size - local);
        return Parts[lo].Read(local, buffer[..avail]);
    }

    /// <summary>Index of the part that contains <paramref name="offset"/>.</summary>
    public int PartIndex(long offset)
    {
        int lo = 0, hi = Math.Max(0, _starts.Length - 1);
        while (lo < hi)
        {
            int mid = lo + (hi - lo + 1) / 2;
            if (_starts[mid] <= offset) lo = mid; else hi = mid - 1;
        }
        return lo;
    }

    public void Dispose()
    {
        foreach (var p in Parts) (p as IDisposable)?.Dispose();
    }
}

public sealed class MemorySource : IRandomAccessSource
{
    public byte[] Data { get; }
    public MemorySource(byte[] data) => Data = data;
    public long Size => Data.Length;
    public int Read(long offset, Span<byte> buffer)
    {
        if (offset >= Size || buffer.Length == 0) return 0;
        int n = Math.Min(buffer.Length, Data.Length - (int)offset);
        Data.AsSpan((int)offset, n).CopyTo(buffer);
        return n;
    }
}

/// <summary>Window of a source exposed as a random access source (e.g. data after an SFX stub).</summary>
public sealed class SubSource : IRandomAccessSource
{
    readonly IRandomAccessSource _base;
    readonly long _start;
    public long Size { get; }

    public SubSource(IRandomAccessSource b, long start, long? size = null)
    {
        _base = b;
        _start = start;
        Size = size ?? (b.Size - start);
    }

    public int Read(long offset, Span<byte> buffer)
    {
        if (offset >= Size) return 0;
        int avail = (int)Math.Min(buffer.Length, Size - offset);
        return _base.Read(_start + offset, buffer[..avail]);
    }
}

/// <summary>Buffered sequential reader over a range of a random access source.</summary>
public sealed class SourceStream : IReadStream, IDisposable
{
    readonly IRandomAccessSource _source;
    readonly long _end;
    readonly byte[] _buffer;
    long _bufStart;
    int _bufCount;
    readonly bool _ownsSource;
    public long Position { get; private set; }

    /// <summary>Opens a whole file as a stream that closes the file when disposed.</summary>
    public static SourceStream OpenFile(string path)
    {
        var f = new FileSource(path);
        return new SourceStream(f, 0, f.Size, ownsSource: true);
    }

    public void Dispose()
    {
        if (_ownsSource) (_source as IDisposable)?.Dispose();
    }

    public SourceStream(IRandomAccessSource source, long offset, long length, int bufferSize = 128 * 1024, bool ownsSource = false)
    {
        _source = source;
        _ownsSource = ownsSource;
        Position = offset;
        _end = offset + Math.Max(0, length);
        // Tiny archive entries should not allocate a full read-ahead buffer.
        int capacity = (int)Math.Min(Math.Max(1, bufferSize), Math.Max(1, length));
        _buffer = new byte[capacity];
    }

    public long Remaining => _end - Position;

    bool InBuffer => Position >= _bufStart && Position < _bufStart + _bufCount;

    public int Read(Span<byte> out_)
    {
        if (Position >= _end || out_.Length == 0) return 0;
        int want = (int)Math.Min(out_.Length, _end - Position);
        // Large reads bypass the buffer.
        if (want >= _buffer.Length && !InBuffer)
        {
            int r = _source.Read(Position, out_[..want]);
            if (r == 0) throw new ArchiveException(ArchiveErrorCode.Truncated);
            Position += r;
            return r;
        }
        if (!InBuffer)
        {
            int fill = (int)Math.Min(_buffer.Length, _end - Position);
            int r = _source.Read(Position, _buffer.AsSpan(0, fill));
            if (r == 0) throw new ArchiveException(ArchiveErrorCode.Truncated);
            _bufStart = Position;
            _bufCount = r;
        }
        int offsetInBuf = (int)(Position - _bufStart);
        int n = Math.Min(want, _bufCount - offsetInBuf);
        _buffer.AsSpan(offsetInBuf, n).CopyTo(out_);
        Position += n;
        return n;
    }

    public void Seek(long offset) => Position = offset;
}

/// <summary>Little endian cursor over a byte array (header parsing).</summary>
public sealed class ByteCursor
{
    public byte[] Bytes { get; }
    public int Pos;

    public ByteCursor(byte[] bytes, int pos = 0)
    {
        Bytes = bytes;
        Pos = pos;
    }

    public int Remaining => Bytes.Length - Pos;
    public bool AtEnd => Pos >= Bytes.Length;

    void Need(int n)
    {
        if (n < 0 || Pos + n > Bytes.Length) throw new ArchiveException(ArchiveErrorCode.Truncated, "header");
    }

    public byte U8()
    {
        Need(1);
        return Bytes[Pos++];
    }

    public ushort U16()
    {
        Need(2);
        var v = BinaryPrimitives.ReadUInt16LittleEndian(Bytes.AsSpan(Pos));
        Pos += 2;
        return v;
    }

    public uint U32()
    {
        Need(4);
        var v = BinaryPrimitives.ReadUInt32LittleEndian(Bytes.AsSpan(Pos));
        Pos += 4;
        return v;
    }

    public ulong U64()
    {
        Need(8);
        var v = BinaryPrimitives.ReadUInt64LittleEndian(Bytes.AsSpan(Pos));
        Pos += 8;
        return v;
    }

    public byte[] Take(int n)
    {
        Need(n);
        var r = Bytes.AsSpan(Pos, n).ToArray();
        Pos += n;
        return r;
    }

    public void Skip(int n)
    {
        Need(n);
        Pos += n;
    }
}

internal static class LE
{
    public static ushort U16(ReadOnlySpan<byte> b, int i) => BinaryPrimitives.ReadUInt16LittleEndian(b[i..]);
    public static uint U32(ReadOnlySpan<byte> b, int i) => BinaryPrimitives.ReadUInt32LittleEndian(b[i..]);
    public static ulong U64(ReadOnlySpan<byte> b, int i) => BinaryPrimitives.ReadUInt64LittleEndian(b[i..]);
}

/// <summary>Growable byte buffer with little endian append helpers (header building).</summary>
public sealed class ByteBuilder
{
    byte[] _buf;
    public int Count { get; private set; }

    public ByteBuilder(int capacity = 64) => _buf = new byte[Math.Max(16, capacity)];

    void Grow(int extra)
    {
        if (Count + extra <= _buf.Length) return;
        Array.Resize(ref _buf, Math.Max(_buf.Length * 2, Count + extra));
    }

    public void Add(byte b)
    {
        Grow(1);
        _buf[Count++] = b;
    }

    public void Add(ReadOnlySpan<byte> bytes)
    {
        Grow(bytes.Length);
        bytes.CopyTo(_buf.AsSpan(Count));
        Count += bytes.Length;
    }

    public void LE16(ushort v)
    {
        Grow(2);
        BinaryPrimitives.WriteUInt16LittleEndian(_buf.AsSpan(Count), v);
        Count += 2;
    }

    public void LE32(uint v)
    {
        Grow(4);
        BinaryPrimitives.WriteUInt32LittleEndian(_buf.AsSpan(Count), v);
        Count += 4;
    }

    public void LE64(ulong v)
    {
        Grow(8);
        BinaryPrimitives.WriteUInt64LittleEndian(_buf.AsSpan(Count), v);
        Count += 8;
    }

    public void Zeros(int n)
    {
        Grow(n);
        _buf.AsSpan(Count, n).Clear();
        Count += n;
    }

    public byte this[int i]
    {
        get => _buf[i];
        set => _buf[i] = value;
    }

    public Span<byte> Span => _buf.AsSpan(0, Count);
    public byte[] ToArray() => _buf.AsSpan(0, Count).ToArray();
}
