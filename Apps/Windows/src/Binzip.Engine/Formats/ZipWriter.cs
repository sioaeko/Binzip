// SPDX-License-Identifier: MIT
// BinzipEngine - ZIP writer: Deflate/Store, ZIP64, UTF-8 names, timestamps, ZipCrypto or
// WinZip AES-256, and WinZip-style split volumes (.z01 ... .zip).

using System.Text;

namespace Binzip.Engine;

public enum ZipEncryption { Aes256, Aes128, ZipCrypto }

public sealed class ZipWriteOptions
{
    /// <summary>0 = store.</summary>
    public int Level { get; set; } = 6;
    public string? Password { get; set; }
    public ZipEncryption Encryption { get; set; } = ZipEncryption.Aes256;
    public long SplitSize { get; set; }
    public string? Comment { get; set; }
}

public sealed class ZipWriter
{
    sealed record CdRecord(byte[] Name, ushort Flags, ushort Method, ushort DosTime, ushort DosDate, uint Crc,
                           long CompressedSize, long Size, int Disk, long Offset, uint ExternalAttributes, bool Unix,
                           DateTime MTime, int AesStrength, ushort ActualMethod, byte[] Comment);

    readonly VolumeWriter _out;
    readonly ZipWriteOptions _options;
    readonly List<CdRecord> _records = [];
    readonly HashSet<string> _names = [];
    internal byte[]? PreservedComment { get; set; }

    public ZipWriter(string path, ZipWriteOptions? options = null)
    {
        _options = options ?? new ZipWriteOptions();
        _out = new VolumeWriter(path, _options.SplitSize, VolumeNaming.ZipSpanned);
        if (_out.IsSplit) _out.Write([0x50, 0x4B, 0x07, 0x08]); // spanning signature
    }

    public void Abort() => _out.Abort();

    // MARK: adding entries

    public void AddDirectory(string path, DateTime modified, uint attributes = 0x10)
    {
        var p = ArchivePaths.Normalize(path);
        if (p.Length == 0) return;
        WriteEntry(p + "/", 0, modified, attributes | 0x10, true, null, null);
    }

    public void AddSymlink(string path, string target, DateTime modified)
    {
        var data = Encoding.UTF8.GetBytes(target);
        WriteEntry(ArchivePaths.Normalize(path), data.Length, modified, 0x20, false, () => new MemoryReadStream(data), null, true);
    }

    /// <summary>Adds a file from disk.</summary>
    public void AddFile(string filePath, string path, Action<int>? progress = null)
    {
        FileInfo info;
        try { info = new FileInfo(filePath); _ = info.Length; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new ArchiveException(ArchiveErrorCode.Io, $"cannot open {filePath}");
        }
        uint attrs = (uint)info.Attributes & 0x27;
        WriteEntry(ArchivePaths.Normalize(path), info.Length, info.LastWriteTime, attrs == 0 ? 0x20 : attrs, false,
                   () => SourceStream.OpenFile(filePath), progress);
    }

    /// <summary>Adds data from a re-openable stream (used when rewriting archives).</summary>
    public void AddStream(string path, long size, DateTime modified, Func<IReadStream> open, Action<int>? progress = null, uint attributes = 0x20)
        => WriteEntry(ArchivePaths.Normalize(path), size, modified, attributes, false, open, progress);

    // Workers never write to the ZIP or call UI callbacks. The owner drains
    // the prepared entries in archive order, before any normal streaming entry.
    readonly record struct PreparedFile(SourceItem Source, byte[]? Payload, uint Crc,
                                        byte[]? RawBlock = null, bool Last = true);

    static PreparedFile Prepare(SourceItem item, int level)
    {
        using var file = new FileSource(item.Path);
        // A file may have changed since enumeration. Recheck its metadata on
        // the streaming path rather than clipping it or exceeding our budget.
        if (file.Size != item.Size) return new(item, null, 0);
        byte[] raw = file.Bytes(0, (int)file.Size);
        uint crc = Crc32.Checksum(raw);
        byte[] packed = level == 0 || raw.Length <= 4 ? raw : Deflate.Compress(raw, level);
        return new(item, packed.Length < raw.Length ? packed : raw, crc);
    }

    internal void AddSources(List<SourceItem> items, JobCallbacks callbacks, Func<string, Action<int>> progress)
    {
        int level = Math.Clamp(_options.Level, 0, 9);
        bool batch = items.Count > 1 && !_out.IsSplit && string.IsNullOrEmpty(_options.Password);
        var parts = new List<(byte[] Raw, byte[] Packed, uint Crc)>();
        using var jobs = new OrderedPipeline<PreparedFile>(Commit, Math.Min(16, EngineThreads.Count * 2));
        foreach (var item in items)
        {
            if (callbacks.IsCancelled()) throw new JobCancelledException();
            if (batch && item.IsDirectory)
            {
                jobs.Submit(() => new(item, null, 0));
                continue;
            }
            if (batch && !item.IsDirectory && !item.IsSymlink && item.Size is >= 0 and <= DeflateEncoder.Unit)
            {
                jobs.Submit(() => Prepare(item, level));
                continue;
            }
            // Use one queue across file boundaries. Retain at most one 8 MiB
            // member's completed parts until we can decide Deflate vs Store.
            // Larger files keep the bounded streaming path.
            if (batch && !jobs.IsInline && !item.IsSymlink && level > 0 &&
                item.Size is > DeflateEncoder.Unit and <= (8 << 20))
            {
                using var source = new FileSource(item.Path);
                if (source.Size == item.Size)
                {
                    byte[][] history = [];
                    for (int offset = 0; offset < item.Size; offset += DeflateEncoder.Unit)
                    {
                        if (callbacks.IsCancelled()) throw new JobCancelledException();
                        int count = Math.Min(DeflateEncoder.Unit, (int)item.Size - offset);
                        byte[] raw = GC.AllocateUninitializedArray<byte>(count);
                        source.ReadExact(offset, raw);
                        bool last = offset + count == item.Size;
                        var block = new BlockEncoder.Block(raw, count, history, last);
                        if (!last) history = [raw[^32768..]];
                        jobs.Submit(() => new(item, DeflateBlock.Encode(block, level), Crc32.Checksum(raw), raw, last));
                    }
                    continue;
                }
            }
            jobs.Drain();
            if (item.IsDirectory) AddDirectory(item.ArchivePath, item.Modified, item.Attributes);
            else if (item.IsSymlink) AddSymlink(item.ArchivePath, new FileInfo(item.Path).LinkTarget ?? "", item.Modified);
            else Commit(new(item, null, 0));
        }
        jobs.Drain();

        void Commit(PreparedFile file)
        {
            var item = file.Source;
            if (item.IsDirectory)
            {
                AddDirectory(item.ArchivePath, item.Modified, item.Attributes);
                return;
            }
            if (file.Payload is not { } bytes)
            {
                var streamingProgress = progress(item.ArchivePath);
                streamingProgress(0);
                AddFile(item.Path, item.ArchivePath, streamingProgress);
                return;
            }
            if (file.RawBlock is { } raw)
            {
                parts.Add((raw, bytes, file.Crc));
                if (!file.Last) return;
            }
            var report = progress(item.ArchivePath);
            report(0);
            uint attrs = item.Attributes & 0x27;
            bool store = parts.Count == 0 ? bytes.Length == item.Size : parts.Sum(p => p.Packed.Length) >= item.Size;
            WriteEntry(ArchivePaths.Normalize(item.ArchivePath), item.Size, item.Modified, attrs == 0 ? 0x20 : attrs,
                       false, null, null, store, sink =>
                       {
                           if (parts.Count == 0)
                           {
                               sink.Write(bytes);
                               report((int)item.Size);
                               return file.Crc;
                           }
                           uint crc = 0;
                           foreach (var part in parts)
                           {
                               sink.Write(store ? part.Raw : part.Packed);
                               crc = Crc32.Combine(crc, part.Crc, part.Raw.Length);
                               report(part.Raw.Length);
                           }
                           return crc;
                       });
            parts.Clear();
        }
    }

    // Preserve the original file type, Unix permissions and entry comment when
    // editing a ZIP on Windows, including entries that must be recompressed.
    internal void AddExisting(Archive archive, ArchiveEntry entry, Action<int> progress)
    {
        bool dir = entry.IsDirectory;
        uint attrs = entry.WindowsAttributes ?? (dir ? 0x10u : 0x20u);
        if (entry.PosixPermissions is ushort perms)
        {
            uint type = dir ? 0x4000u : entry.IsSymlink ? 0xA000u : 0x8000u;
            attrs = ((type | (uint)(perms & 0xFFF)) << 16) | (dir ? 0x10u : 0u);
        }
        Func<IWriteStream, uint>? copy = null;
        if (_options.Level == 6 && string.IsNullOrEmpty(_options.Password)
            && archive.Reader is ZipReader zip && zip.CanCopyDeflate(entry))
            copy = sink => zip.CopyDeflate(entry, sink, progress);

        var name = ArchivePaths.Normalize(entry.Path);
        if (name.Length == 0) return;
        WriteEntry(dir ? name + "/" : name, dir ? 0 : entry.Size, entry.Modified ?? DateTime.Now, attrs, dir,
                   dir || copy != null ? null : () => archive.Reader.OpenEntry(entry, archive.Password),
                   progress, entry.IsSymlink, copy, entry.Comment, entry.PosixPermissions != null);
    }

    void WriteEntry(string path, long size, DateTime modified, uint attributes, bool isDir,
                    Func<IReadStream>? content, Action<int>? progress, bool forceStore = false,
                    Func<IWriteStream, uint>? copy = null, string? comment = null, bool unix = false)
    {
        if (path.Length == 0 || !_names.Add(path)) return;

        var name = Encoding.UTF8.GetBytes(path);
        byte[] entryComment = string.IsNullOrEmpty(comment) ? [] : Encoding.UTF8.GetBytes(comment);
        if (name.Length > ushort.MaxValue || entryComment.Length > ushort.MaxValue)
            throw new ArchiveException(ArchiveErrorCode.InvalidArgument, "ZIP name or entry comment exceeds 65535 bytes");
        ushort utf8Flag = (ushort)(name.All(b => b < 0x80) && entryComment.All(b => b < 0x80) ? 0 : 0x0800);
        bool encrypted = !isDir && !string.IsNullOrEmpty(_options.Password);
        bool useAes = encrypted && _options.Encryption != ZipEncryption.ZipCrypto;
        int aesStrength = useAes ? (_options.Encryption == ZipEncryption.Aes128 ? 1 : 3) : 0;
        ushort method = (ushort)((isDir || _options.Level == 0 || forceStore || size == 0) ? 0 : 8);
        bool zip64 = size >= 0xFFFF0000 || _out.TotalWritten >= 0xFFFF0000;
        var (dosTime, dosDate) = DosDateTime.Encode(modified);
        uint unixTime = unchecked((uint)DosDateTime.ToUnix(modified));

        ushort flags = utf8Flag;
        if (encrypted) flags |= 1;
        if (encrypted && !useAes) flags |= 0x08; // ZipCrypto: check byte from DOS time, sizes in descriptor

        byte[] LocalExtra()
        {
            var e = new ByteBuilder();
            if (zip64) { e.LE16(0x0001); e.LE16(16); e.LE64(0); e.LE64(0); }
            if (useAes) { e.LE16(0x9901); e.LE16(7); e.LE16(1); e.Add([0x41, 0x45]); e.Add((byte)aesStrength); e.LE16(method); }
            e.LE16(0x5455); e.LE16(5); e.Add(1); e.LE32(unixTime);
            return e.ToArray();
        }

        // One unit fits in the encoder's normal working set. Choose the ZIP method
        // before emitting its header, so a stored fallback never reopens a small file.
        byte[]? prepared = null;
        uint preparedCrc = 0;
        if (method == 8 && !encrypted && !_out.IsSplit && content != null && size > 0 && size <= DeflateEncoder.Unit)
        {
            var input = content();
            try
            {
                byte[] raw = input.ReadUpTo((int)size);
                // The extra read also lets a CRC-checking source verify EOF. If a file
                // grew, reopen it on the streaming path instead of losing its tail.
                if (input.Read(stackalloc byte[1]) == 0)
                {
                    progress?.Invoke(raw.Length);
                    byte[] packed = raw.Length <= 4 ? raw : Deflate.Compress(raw, _options.Level);
                    if (packed.Length >= raw.Length) method = 0;
                    prepared = method == 0 ? raw : packed;
                    preparedCrc = Crc32.Checksum(raw);
                    size = raw.Length;
                }
            }
            finally { (input as IDisposable)?.Dispose(); }
        }

        int attempt = 0;
        while (true)
        {
            var extra = LocalExtra();
            _out.EnsureContiguous(30 + name.Length + extra.Length);
            int headerDisk = _out.Disk;
            long headerOffset = _out.Position;
            var header = new ByteBuilder(30 + name.Length + extra.Length);
            header.LE32(0x04034B50);
            header.LE16((ushort)(useAes ? 51 : (zip64 ? 45 : 20)));
            header.LE16(flags);
            header.LE16(useAes ? (ushort)99 : method);
            header.LE16(dosTime);
            header.LE16(dosDate);
            header.LE32(0);
            header.LE32(zip64 ? 0xFFFFFFFF : 0);
            header.LE32(zip64 ? 0xFFFFFFFF : 0);
            header.LE16((ushort)name.Length);
            header.LE16((ushort)extra.Length);
            header.Add(name);
            header.Add(extra);
            _out.Write(header.Span);

            // pipeline: source -> CRC -> compressor -> encryptor -> counter -> output
            var counter = new CountingWriteStream(_out);
            WinZipAesEncryptStream? aesEnc = null;
            IWriteStream sink = counter;
            if (encrypted)
            {
                var pw = Encoding.UTF8.GetBytes(_options.Password!);
                if (useAes)
                {
                    aesEnc = new WinZipAesEncryptStream(counter, pw, aesStrength);
                    sink = aesEnc;
                }
                else sink = new ZipCryptoEncryptStream(counter, pw, (byte)(dosTime >> 8));
            }
            using var deflater = method == 8 && prepared == null && copy == null ? new DeflateWriteStream(_options.Level, sink) : null;
            if (deflater != null) sink = deflater;
            var crc = new Crc32();
            long total = 0;
            if (copy != null)
            {
                preparedCrc = copy(sink);
                total = size;
            }
            else if (prepared != null)
            {
                sink.Write(prepared);
                total = size;
            }
            else if (content != null)
            {
                var input = content();
                try
                {
                    var final = sink;
                    input.CopyTo(new DelegateWriteStream(buf =>
                    {
                        crc.Update(buf);
                        total += buf.Length;
                        final.Write(buf);
                    }), progress: attempt == 0 ? progress : null);
                }
                finally { (input as IDisposable)?.Dispose(); }
            }
            deflater?.Finish();
            aesEnc?.Finish();
            long compressed = counter.Count;

            // Incompressible data: rewrite stored (only possible when nothing spilled into another volume).
            if (copy == null && method == 8 && compressed >= total && attempt == 0 && _out.Disk == headerDisk && !_out.IsSplit)
            {
                _out.Truncate(headerOffset);
                method = 0;
                attempt = 1;
                continue;
            }

            uint crcValue = prepared == null && copy == null ? crc.Value : preparedCrc;
            if ((flags & 0x08) != 0)
            {
                var dd = new ByteBuilder();
                dd.LE32(0x08074B50);
                dd.LE32(crcValue);
                if (zip64) { dd.LE64((ulong)compressed); dd.LE64((ulong)total); }
                else { dd.LE32((uint)compressed); dd.LE32((uint)total); }
                _out.Write(dd.Span);
            }
            else
            {
                // patch CRC and sizes in the local header
                var p = new ByteBuilder();
                p.LE32(crcValue);
                p.LE32(zip64 ? 0xFFFFFFFF : (uint)compressed);
                p.LE32(zip64 ? 0xFFFFFFFF : (uint)total);
                _out.Patch(headerDisk, headerOffset + 14, p.Span);
                if (zip64)
                {
                    var z = new ByteBuilder();
                    z.LE64((ulong)total); z.LE64((ulong)compressed);
                    _out.Patch(headerDisk, headerOffset + 30 + name.Length + 4, z.Span);
                }
            }

            _records.Add(new CdRecord(name, flags, useAes ? (ushort)99 : method, dosTime, dosDate, crcValue, compressed, total,
                                      headerDisk, headerOffset, attributes, unix, modified, aesStrength, method, entryComment));
            return;
        }
    }

    // MARK: central directory

    public void Finish()
    {
        int cdDisk = _out.Disk;
        long cdOffset = _out.Position;
        long cdStartTotal = _out.TotalWritten;
        bool needZip64 = _records.Count >= 0xFFFF;
        foreach (var r in _records)
        {
            var extra = new ByteBuilder();
            var z64 = new ByteBuilder();
            if (r.Size >= 0xFFFFFFFF) z64.LE64((ulong)r.Size);
            if (r.CompressedSize >= 0xFFFFFFFF) z64.LE64((ulong)r.CompressedSize);
            if (r.Offset >= 0xFFFFFFFF) z64.LE64((ulong)r.Offset);
            if (z64.Count > 0)
            {
                needZip64 = true;
                extra.LE16(0x0001); extra.LE16((ushort)z64.Count); extra.Add(z64.Span);
            }
            if (r.AesStrength > 0)
            {
                extra.LE16(0x9901); extra.LE16(7); extra.LE16(1); extra.Add([0x41, 0x45]);
                extra.Add((byte)r.AesStrength); extra.LE16(r.ActualMethod);
            }
            extra.LE16(0x5455); extra.LE16(5); extra.Add(1);
            extra.LE32(unchecked((uint)DosDateTime.ToUnix(r.MTime)));

            var h = new ByteBuilder(46 + r.Name.Length + extra.Count + r.Comment.Length);
            h.LE32(0x02014B50);
            // macOS UnZip 6 recodes FAT names as OEM even when bit 11 is set.
            // For UTF-8 entries use the Windows host ID with the same DOS attributes.
            h.LE16((ushort)(r.Unix ? 0x033F : (r.Flags & 0x0800) != 0 ? 0x0A3F : 0x003F));
            h.LE16((ushort)(r.AesStrength > 0 ? 51 : (z64.Count == 0 ? 20 : 45)));
            h.LE16(r.Flags);
            h.LE16(r.Method);
            h.LE16(r.DosTime);
            h.LE16(r.DosDate);
            h.LE32(r.Crc);
            h.LE32(r.CompressedSize >= 0xFFFFFFFF ? 0xFFFFFFFF : (uint)r.CompressedSize);
            h.LE32(r.Size >= 0xFFFFFFFF ? 0xFFFFFFFF : (uint)r.Size);
            h.LE16((ushort)r.Name.Length);
            h.LE16((ushort)extra.Count);
            h.LE16((ushort)r.Comment.Length);
            h.LE16((ushort)Math.Min(r.Disk, 0xFFFF));
            h.LE16(0);
            h.LE32(r.ExternalAttributes);
            h.LE32(r.Offset >= 0xFFFFFFFF ? 0xFFFFFFFF : (uint)r.Offset);
            h.Add(r.Name);
            h.Add(extra.Span);
            h.Add(r.Comment);
            _out.Write(h.Span);
        }
        long cdSize = _out.TotalWritten - cdStartTotal;
        var comment = _options.Comment == null ? (PreservedComment ?? []) : Encoding.UTF8.GetBytes(_options.Comment);
        if (comment.Length > ushort.MaxValue)
        {
            int end = ushort.MaxValue;
            while ((comment[end] & 0xC0) == 0x80) end--;
            comment = comment[..end];
        }
        if (cdOffset >= 0xFFFFFFFF || cdSize >= 0xFFFFFFFF) needZip64 = true;

        if (needZip64)
        {
            _out.EnsureContiguous(56 + 20 + 22 + comment.Length);
            int z64Disk = _out.Disk;
            long z64Offset = _out.Position;
            var z = new ByteBuilder();
            z.LE32(0x06064B50);
            z.LE64(44);
            z.LE16(45); z.LE16(45);
            z.LE32((uint)_out.Disk); z.LE32((uint)cdDisk);
            z.LE64((ulong)_records.Count(r => r.Disk == _out.Disk));
            z.LE64((ulong)_records.Count);
            z.LE64((ulong)cdSize);
            z.LE64((ulong)cdOffset);
            z.LE32(0x07064B50);
            z.LE32((uint)z64Disk);
            z.LE64((ulong)z64Offset);
            z.LE32((uint)(_out.Disk + 1));
            _out.Write(z.Span);
        }
        else _out.EnsureContiguous(22 + comment.Length);
        var e = new ByteBuilder();
        e.LE32(0x06054B50);
        e.LE16((ushort)Math.Min(_out.Disk, 0xFFFF));
        e.LE16((ushort)Math.Min(cdDisk, 0xFFFF));
        int onDisk = _records.Count(r => r.Disk == cdDisk);
        e.LE16((ushort)Math.Min(_out.IsSplit ? onDisk : _records.Count, 0xFFFF));
        e.LE16((ushort)Math.Min(_records.Count, 0xFFFF));
        e.LE32(cdSize >= 0xFFFFFFFF ? 0xFFFFFFFF : (uint)cdSize);
        e.LE32(cdOffset >= 0xFFFFFFFF ? 0xFFFFFFFF : (uint)cdOffset);
        e.LE16((ushort)comment.Length);
        e.Add(comment);
        _out.Write(e.Span);
        _out.Finish();
    }

    public IReadOnlyList<string> VolumePaths => _out.VolumePaths;
}
