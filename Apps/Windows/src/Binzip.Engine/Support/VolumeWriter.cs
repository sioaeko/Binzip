// SPDX-License-Identifier: MIT
// BinzipEngine - buffered, seekable archive output with optional splitting into volumes.

namespace Binzip.Engine;

public enum VolumeNaming
{
    /// <summary>One file, written to a temp name and renamed on success.</summary>
    Single,
    /// <summary>name.z01, name.z02, ..., last volume renamed to name.zip.</summary>
    ZipSpanned,
    /// <summary>name.001, name.002, ...</summary>
    Numbered,
}

public sealed class VolumeWriter : IWriteStream, IDisposable
{
    public string Path { get; }
    public long SplitSize { get; }
    public VolumeNaming Naming { get; }

    /// <summary>Current volume index.</summary>
    public int Disk { get; private set; }
    /// <summary>Offset inside the current volume.</summary>
    public long Position { get; private set; }
    public long TotalWritten { get; private set; }
    public List<string> VolumePaths { get; } = [];
    readonly List<long> _closedSizes = [];

    FileStream? _handle;
    readonly byte[] _buffer = new byte[1 << 20];
    int _bufferCount;
    bool _finished;

    public VolumeWriter(string path, long splitSize = 0, VolumeNaming naming = VolumeNaming.Single)
    {
        Path = path;
        SplitSize = splitSize > 0 ? Math.Max(splitSize, 64 * 1024) : 0;
        Naming = splitSize > 0 ? naming : VolumeNaming.Single;
        OpenVolume();
    }

    public bool IsSplit => SplitSize > 0;

    string VolumePath(int index)
    {
        var dir = System.IO.Path.GetDirectoryName(Path) ?? "";
        var name = System.IO.Path.GetFileName(Path);
        return Naming switch
        {
            VolumeNaming.Single => System.IO.Path.Combine(dir, name + ".binzip-tmp"),
            VolumeNaming.ZipSpanned => System.IO.Path.Combine(dir, System.IO.Path.GetFileNameWithoutExtension(Path) + $".z{index + 1:00}"),
            _ => System.IO.Path.Combine(dir, name + $".{index + 1:000}"),
        };
    }

    void CloseVolume()
    {
        FlushBuffer();
        _handle?.Dispose();
        _handle = null;
        _closedSizes.Add(Position);
    }

    void OpenVolume()
    {
        var u = VolumePath(VolumePaths.Count);
        try
        {
            _handle = new FileStream(u, FileMode.Create, FileAccess.ReadWrite, FileShare.Read, 1, FileOptions.None);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new ArchiveException(ArchiveErrorCode.Io, $"cannot create {u}");
        }
        VolumePaths.Add(u);
        Disk = VolumePaths.Count - 1;
        Position = 0;
    }

    void FlushBuffer()
    {
        if (_bufferCount == 0 || _handle == null) return;
        try { _handle.Write(_buffer, 0, _bufferCount); }
        catch (IOException e) { throw new ArchiveException(ArchiveErrorCode.Io, $"write failed: {e.Message}"); }
        _bufferCount = 0;
    }

    public void Write(ReadOnlySpan<byte> data)
    {
        if (_finished || _handle == null) throw new ArchiveException(ArchiveErrorCode.InvalidArgument, "archive output is closed");
        int off = 0;
        while (off < data.Length)
        {
            if (IsSplit && Position >= SplitSize)
            {
                CloseVolume();
                OpenVolume();
            }
            int n = Math.Min(data.Length - off, _buffer.Length - _bufferCount);
            if (IsSplit) n = (int)Math.Min(n, SplitSize - Position);
            data.Slice(off, n).CopyTo(_buffer.AsSpan(_bufferCount));
            _bufferCount += n;
            Position += n;
            TotalWritten += n;
            off += n;
            if (_bufferCount >= _buffer.Length) FlushBuffer();
        }
    }

    /// <summary>Starts a new volume if fewer than <paramref name="count"/> bytes fit in the current one (keeps headers whole).</summary>
    public void EnsureContiguous(int count)
    {
        if (!IsSplit || SplitSize - Position >= count || Position <= 0) return;
        CloseVolume();
        OpenVolume();
    }

    /// <summary>Overwrites bytes previously written at (disk, offset).</summary>
    public void Patch(int disk, long offset, ReadOnlySpan<byte> bytes)
    {
        // Most local ZIP headers are still in the pending output buffer.
        long start = Position - _bufferCount;
        if (disk == Disk && offset >= start && offset <= Position - bytes.Length)
        {
            bytes.CopyTo(_buffer.AsSpan((int)(offset - start)));
            return;
        }
        FlushBuffer();
        int d = disk;
        long off = offset;
        var remaining = bytes;
        while (remaining.Length > 0)
        {
            FileStream h;
            FileStream? temp = null;
            if (d == Disk && _handle != null) h = _handle;
            else
            {
                if (d >= VolumePaths.Count) throw new ArchiveException(ArchiveErrorCode.Io, $"cannot reopen volume {d + 1}");
                try { temp = new FileStream(VolumePaths[d], FileMode.Open, FileAccess.ReadWrite); }
                catch (IOException) { throw new ArchiveException(ArchiveErrorCode.Io, $"cannot reopen volume {d + 1}"); }
                h = temp;
            }
            long volSize = d == Disk ? Position : _closedSizes[d];
            int n = (int)Math.Min(remaining.Length, volSize - off);
            h.Seek(off, SeekOrigin.Begin);
            h.Write(remaining[..n]);
            if (d == Disk) h.Seek(0, SeekOrigin.End);
            temp?.Dispose();
            remaining = remaining[n..];
            d++;
            off = 0;
        }
    }

    /// <summary>Discards everything after offset — only supported within the current volume.</summary>
    public void Truncate(long offset)
    {
        if (offset >= Position - _bufferCount && offset <= Position)
        {
            _bufferCount -= (int)(Position - offset);
            TotalWritten -= Position - offset;
            Position = offset;
            return;
        }
        FlushBuffer();
        if (_handle == null) return;
        _handle.SetLength(offset);
        _handle.Seek(0, SeekOrigin.End);
        TotalWritten -= Position - offset;
        Position = offset;
    }

    /// <summary>Completes the output and returns the final file paths.</summary>
    public List<string> Finish()
    {
        FlushBuffer();
        _handle?.Flush(true);
        _handle?.Dispose();
        _handle = null;
        _finished = true;
        switch (Naming)
        {
            case VolumeNaming.Single:
                File.Move(VolumePaths[0], Path, overwrite: true);
                VolumePaths[0] = Path;
                break;
            case VolumeNaming.ZipSpanned:
                File.Move(VolumePaths[^1], Path, overwrite: true);
                VolumePaths[^1] = Path;
                break;
        }
        return VolumePaths;
    }

    public void Abort()
    {
        try { _handle?.Dispose(); } catch { }
        _handle = null;
        _finished = true;
        foreach (var u in VolumePaths)
        {
            try { File.Delete(u); } catch { }
        }
        VolumePaths.Clear();
    }

    public void Dispose()
    {
        if (!_finished) Abort();
    }
}
