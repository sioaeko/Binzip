// SPDX-License-Identifier: MIT
// BinzipEngine - ZIP reader (PKWARE APPNOTE): ZIP64, split/spanned archives, UTF-8 and legacy
// code page names, Info-ZIP Unicode path, NTFS / Unix timestamps, ZipCrypto and WinZip AES.

using System.Text;

namespace Binzip.Engine;

public sealed class ZipReader : IArchiveFormatReader
{
    sealed class Record
    {
        public ushort VersionMadeBy, Flags, Method, DosTime, DosDate;
        public uint Crc;
        public long CompressedSize, Size;
        public int DiskStart;
        public uint ExternalAttributes;
        public long LocalHeaderOffset;
        public byte[] RawName = [];
        public string? UnicodeName;
        public byte[] Comment = [];
        public DateTime? MTime;
        public int AesStrength, AesVersion;
        public ushort AesMethod;
    }

    public string FormatName => "ZIP";
    List<ArchiveEntry> _entries = [];
    public IReadOnlyList<ArchiveEntry> Entries => _entries;
    public string? Comment { get; private set; }
    public int CodePage { get; private set; }

    readonly IRandomAccessSource _source;
    readonly long[] _diskStarts;   // absolute offset of each disk in source
    readonly List<Record> _records = [];
    byte[] _rawComment = [];
    internal byte[] RawComment => _rawComment;

    /// <summary><paramref name="volumeSizes"/> lists the size of each disk when the archive is split (.z01, .z02, ..., .zip).</summary>
    public ZipReader(IRandomAccessSource source, IReadOnlyList<long>? volumeSizes = null, int codePage = 0)
    {
        _source = source;
        if (volumeSizes is { Count: > 1 })
        {
            _diskStarts = new long[volumeSizes.Count];
            long acc = 0;
            for (int i = 0; i < volumeSizes.Count; i++) { _diskStarts[i] = acc; acc += volumeSizes[i]; }
        }
        else _diskStarts = [0];
        ParseCentralDirectory();
        BuildEntries(codePage);
    }

    public static bool Probe(ReadOnlySpan<byte> head)
        => head.Length >= 4 && head[0] == 0x50 && head[1] == 0x4B
           && ((head[2] == 3 && head[3] == 4) || (head[2] == 5 && head[3] == 6) || (head[2] == 7 && head[3] == 8));

    long Absolute(int disk, long offset)
    {
        if (_diskStarts.Length <= 1) return offset;
        return (disk < _diskStarts.Length ? _diskStarts[disk] : _diskStarts[^1]) + offset;
    }

    // MARK: parsing

    void ParseCentralDirectory()
    {
        long size = _source.Size;
        int tailLen = (int)Math.Min(size, 65_557);
        var tail = _source.Bytes(size - tailLen, tailLen);
        int eocd = -1;
        for (int i = tail.Length - 22; i >= 0; i--)
        {
            if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 5 && tail[i + 3] == 6)
            {
                int cl = LE.U16(tail, i + 20);
                if (i + 22 + cl <= tail.Length) { eocd = i; break; }
            }
        }
        if (eocd < 0) throw new ArchiveException(ArchiveErrorCode.NotArchive, "ZIP end of central directory not found");
        long eocdAbs = size - tailLen + eocd;

        int cdDisk = LE.U16(tail, eocd + 6);
        long count = LE.U16(tail, eocd + 10);
        long cdSize = LE.U32(tail, eocd + 12);
        long cdOffset = LE.U32(tail, eocd + 16);
        int commentLen = LE.U16(tail, eocd + 20);
        _rawComment = tail.AsSpan(eocd + 22, Math.Min(commentLen, tail.Length - eocd - 22)).ToArray();

        // ZIP64 locator right before the EOCD
        bool hasLocator = false;
        if (eocdAbs >= 20)
        {
            var loc = _source.Bytes(eocdAbs - 20, 20);
            if (LE.U32(loc, 0) == 0x07064B50)
            {
                hasLocator = true;
                int z64Disk = (int)LE.U32(loc, 4);
                long z64Off = Absolute(z64Disk, (long)LE.U64(loc, 8));
                var rec = _source.BytesUpTo(z64Off, 56);
                if (rec.Length >= 56 && LE.U32(rec, 0) == 0x06064B50)
                {
                    cdDisk = (int)LE.U32(rec, 20);
                    count = (long)LE.U64(rec, 32);
                    cdSize = (long)LE.U64(rec, 40);
                    cdOffset = (long)LE.U64(rec, 48);
                }
            }
        }

        long cdStart = Absolute(cdDisk, cdOffset);
        // Archives with junk prepended (self-extractors) have shifted offsets.
        long shift = 0;
        if (_diskStarts.Length <= 1)
        {
            long expectedEnd = cdStart + cdSize;
            long actualEnd = eocdAbs - (hasLocator ? 76 : 0);
            if (expectedEnd < actualEnd && cdSize > 0)
            {
                shift = actualEnd - expectedEnd;
                cdStart += shift;
            }
        }

        if (cdSize < 0 || cdSize > _source.Size) throw ArchiveException.Corrupt("central directory size");
        var cd = _source.Bytes(cdStart, (int)cdSize);
        var c = new ByteCursor(cd);
        while (c.Remaining >= 46)
        {
            uint sig = c.U32();
            if (sig != 0x02014B50) break;
            var rec = new Record();
            rec.VersionMadeBy = c.U16();
            c.U16(); // version needed
            rec.Flags = c.U16();
            rec.Method = c.U16();
            rec.DosTime = c.U16();
            rec.DosDate = c.U16();
            rec.Crc = c.U32();
            long csize = c.U32();
            long usize = c.U32();
            int nameLen = c.U16();
            int extraLen = c.U16();
            int cmtLen = c.U16();
            int disk = c.U16();
            c.U16(); // internal attributes
            rec.ExternalAttributes = c.U32();
            long offset = c.U32();
            rec.RawName = c.Take(nameLen);
            var extra = c.Take(extraLen);
            rec.Comment = c.Take(cmtLen);
            rec.CompressedSize = csize;
            rec.Size = usize;
            rec.DiskStart = disk;
            rec.LocalHeaderOffset = offset;

            var e = new ByteCursor(extra);
            while (e.Remaining >= 4)
            {
                ushort id = e.U16();
                int len = e.U16();
                if (e.Remaining < len) break;
                var b = new ByteCursor(e.Take(len));
                switch (id)
                {
                    case 0x0001: // ZIP64
                        if (usize == 0xFFFFFFFF && b.Remaining >= 8) usize = (long)b.U64();
                        if (csize == 0xFFFFFFFF && b.Remaining >= 8) csize = (long)b.U64();
                        if (offset == 0xFFFFFFFF && b.Remaining >= 8) offset = (long)b.U64();
                        if (disk == 0xFFFF && b.Remaining >= 4) disk = (int)b.U32();
                        rec.Size = usize; rec.CompressedSize = csize; rec.LocalHeaderOffset = offset; rec.DiskStart = disk;
                        break;
                    case 0x000A: // NTFS
                        if (b.Remaining < 4) break;
                        b.Skip(4);
                        while (b.Remaining >= 4)
                        {
                            ushort tag = b.U16();
                            int sz = b.U16();
                            if (tag == 1 && sz >= 24 && b.Remaining >= 24)
                            {
                                rec.MTime = DosDateTime.FromFileTime(b.U64());
                                b.Skip(Math.Min(sz - 8, b.Remaining));
                            }
                            else b.Skip(Math.Min(sz, b.Remaining));
                        }
                        break;
                    case 0x5455: // extended timestamp
                        if (b.Remaining >= 5)
                        {
                            byte fl = b.U8();
                            if ((fl & 1) != 0) rec.MTime = DosDateTime.FromUnix((int)b.U32());
                        }
                        break;
                    case 0x7075: // Info-ZIP Unicode path
                        if (b.Remaining >= 5)
                        {
                            b.U8();
                            uint nameCrc = b.U32();
                            var utf8 = b.Take(b.Remaining);
                            if (nameCrc == Crc32.Checksum(rec.RawName)) rec.UnicodeName = Encoding.UTF8.GetString(utf8);
                        }
                        break;
                    case 0x9901: // WinZip AES
                        if (b.Remaining >= 7)
                        {
                            rec.AesVersion = b.U16();
                            b.U16(); // vendor "AE"
                            rec.AesStrength = b.U8();
                            rec.AesMethod = b.U16();
                        }
                        break;
                }
            }
            if (shift != 0) rec.LocalHeaderOffset += shift;
            _records.Add(rec);
        }
        if (_records.Count == 0 && count > 0) throw ArchiveException.Corrupt("central directory is empty");
    }

    void BuildEntries(int requested)
    {
        int cp = requested;
        if (cp == 0)
        {
            var legacy = _records.Where(r => (r.Flags & 0x0800) == 0 && r.UnicodeName == null).Select(r => r.RawName);
            cp = TextDecoding.DetectCodePage(legacy);
        }
        CodePage = cp;
        var list = new List<ArchiveEntry>(_records.Count);
        for (int idx = 0; idx < _records.Count; idx++)
        {
            var r = _records[idx];
            string name;
            if ((r.Flags & 0x0800) != 0) name = Encoding.UTF8.GetString(r.RawName);
            else if (r.UnicodeName != null) name = r.UnicodeName;
            // ditto writes UTF-8 without bit 11. Preserve the detector's zero
            // when all unflagged names are ASCII or valid UTF-8.
            else name = TextDecoding.Decode(r.RawName, cp);
            int host = r.VersionMadeBy >> 8;
            ushort unixMode = (ushort)(r.ExternalAttributes >> 16);
            bool isUnix = host is 3 or 19;
            bool isDir = name.EndsWith('/') || name.EndsWith('\\') || (r.ExternalAttributes & 0x10) != 0;
            if (isUnix && (unixMode & 0xF000) == 0x4000) isDir = true;
            var e = new ArchiveEntry(idx, ArchivePaths.Normalize(name), isDir, isDir ? 0 : r.Size, r.CompressedSize)
            {
                RawName = r.RawName,
                Modified = r.MTime ?? DosDateTime.ToDate(r.DosTime, r.DosDate),
                Crc32 = r.AesVersion == 2 ? null : r.Crc,
                IsEncrypted = (r.Flags & 1) != 0,
            };
            e.Method = MethodName(r.Method == 99 ? r.AesMethod : r.Method)
                + (r.AesStrength > 0 ? $" AES-{WinZipAes.KeyLength(r.AesStrength) * 8}" : (e.IsEncrypted ? " ZipCrypto" : ""));
            if (isUnix)
            {
                e.PosixPermissions = (ushort)(unixMode & 0xFFF);
                if ((unixMode & 0xF000) == 0xA000) e.IsSymlink = true;
            }
            else if (host is 0 or 10 or 11 or 14) e.WindowsAttributes = r.ExternalAttributes & 0xFF;
            if (r.Comment.Length > 0) e.Comment = TextDecoding.Decode(r.Comment, (r.Flags & 0x0800) != 0 ? 65001 : cp);
            list.Add(e);
        }
        _entries = list;
        Comment = _rawComment.Length == 0 ? null : TextDecoding.Decode(_rawComment, cp);
    }

    public void SetCodePage(int codePage) => BuildEntries(codePage);

    internal static string MethodName(ushort m) => m switch
    {
        0 => "Store",
        1 => "Shrink",
        6 => "Implode",
        8 => "Deflate",
        9 => "Deflate64",
        12 => "BZip2",
        14 => "LZMA",
        93 => "Zstandard",
        95 => "XZ",
        96 => "JPEG",
        97 => "WavPack",
        98 => "PPMd",
        _ => $"Method {m}",
    };

    // MARK: content

    SourceStream PackedStream(Record r, string path)
    {
        long headerPos = Absolute(r.DiskStart, r.LocalHeaderOffset);
        var lh = _source.Bytes(headerPos, 30);
        if (LE.U32(lh, 0) != 0x04034B50) throw ArchiveException.Corrupt($"bad local header for {path}");
        long dataPos = headerPos + 30 + LE.U16(lh, 26) + LE.U16(lh, 28);
        if (dataPos < 0 || dataPos > _source.Size || r.CompressedSize < 0 || r.CompressedSize > _source.Size - dataPos)
            throw new ArchiveException(ArchiveErrorCode.Truncated, path);
        // Inflate already reads 64 KiB at a time into its own input buffer.
        if ((r.Flags & 1) == 0 && r.Method is 8 or 9)
            return new SourceStream(_source, dataPos, r.CompressedSize, bufferSize: 1);
        return _source.Stream(dataPos, r.CompressedSize);
    }

    // An edit can retain an ordinary Deflate payload. Decode in parallel with
    // copying the packed bytes to verify the stream, original size and CRC.
    internal bool CanCopyDeflate(ArchiveEntry entry)
    {
        var r = _records[entry.Index];
        return r.Method == 8 && (r.Flags & ~0x080E) == 0 && r.Size == entry.Size && r.Size > 0
               && r.CompressedSize > 0 && r.CompressedSize < r.Size && !entry.IsDirectory && !entry.IsSymlink;
    }

    // FileSource supports concurrent reads at absolute offsets. Other callers
    // may provide an arbitrary IRandomAccessSource with a shared seek pointer.
    internal bool CanReadAhead(ArchiveEntry entry) =>
        _source is FileSource && entry.Size is >= 4096 and <= (32 << 20)
        && (uint)entry.Index < (uint)_records.Count && CanCopyDeflate(entry);

    sealed class Forward(SourceStream packed, IWriteStream destination) : IReadStream
    {
        public int Read(Span<byte> buffer)
        {
            int n = packed.Read(buffer);
            if (n != 0) destination.Write(buffer[..n]);
            return n;
        }
    }

    internal uint CopyDeflate(ArchiveEntry entry, IWriteStream destination, Action<int> progress)
    {
        var r = _records[entry.Index];
        using var packed = PackedStream(r, entry.Path);
        var decoder = new InflateStream(new Forward(packed, destination));
        var checkedInput = new CrcCheckingStream(decoder, r.Crc, r.Size);
        checkedInput.CopyTo(new NullWriteStream(), progress: n =>
        {
            if (checkedInput.Count > r.Size) throw ArchiveException.Corrupt("ZIP entry exceeds declared size");
            progress(n);
        });
        if (!decoder.IsFinished || packed.Remaining != 0 || decoder.TakeUnusedInput().Length != 0)
            throw ArchiveException.Corrupt("ZIP compressed size mismatch");
        return checkedInput.Value;
    }

    public IReadStream OpenEntry(ArchiveEntry entry, string? password)
    {
        var r = _records[entry.Index];
        if (entry.IsDirectory) return new MemoryReadStream([]);
        IReadStream stream = PackedStream(r, entry.Path);

        ushort method = r.Method;
        bool verifyCrc = true;
        WinZipAesDecryptStream? aesStream = null;
        if ((r.Flags & 1) != 0)
        {
            if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
            if ((r.Flags & 0x40) != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, "PKWARE strong encryption");
            if (r.Method == 99)
            {
                aesStream = new WinZipAesDecryptStream(stream, Encoding.UTF8.GetBytes(password), r.AesStrength, r.CompressedSize);
                stream = aesStream;
                method = r.AesMethod;
                verifyCrc = r.AesVersion != 2;
            }
            else
            {
                byte[] check = (r.Flags & 0x08) != 0
                    ? [(byte)(r.DosTime >> 8)]
                    : [(byte)((r.Crc >> 16) & 0xFF), (byte)(r.Crc >> 24)];
                stream = ZipCrypto(stream, password, check, CodePage);
            }
        }

        IReadStream decoded;
        switch (method)
        {
            case 0: decoded = stream; break;
            case 8: decoded = new InflateStream(stream); break;
            case 9: decoded = new InflateStream(stream, true); break;
            case 12: decoded = new BZip2DecodeStream(stream); break;
            case 14:
                {
                    // 2 byte version, 2 byte properties size, properties, raw LZMA (maybe with EOS marker)
                    var hdr = stream.ReadExactly(4);
                    int propLen = LE.U16(hdr, 2);
                    var props = stream.ReadExactly(propLen);
                    decoded = new LzmaDecodeStream(stream, props, (r.Flags & 2) != 0 ? null : r.Size);
                    break;
                }
            case 95: decoded = new XzDecodeStream(stream); break;
            default: throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, MethodName(method));
        }
        IReadStream content = new LimitedOutputStream(decoded, r.Size, requireEnd: method == 8 && (r.Flags & 1) == 0);
        if (aesStream != null) content = new AesMacCompletingStream(content, aesStream);
        return new CrcCheckingStream(content, verifyCrc ? r.Crc : null, r.Size);
    }

    /// <summary>ZipCrypto with the UTF-8 password first and the legacy code page as fallback.</summary>
    internal static IReadStream ZipCrypto(IReadStream b, string password, byte[] check, int codePage)
    {
        // We need to retry with another encoding without consuming the stream: buffer the header.
        var header = b.ReadExactly(12);
        var candidates = new List<byte[]> { Encoding.UTF8.GetBytes(password) };
        foreach (var cp in new[] { codePage, 949, 932, 936 })
        {
            if (cp is 0 or 65001) continue;
            var enc = TextDecoding.Encode(password, cp);
            if (enc != null && !candidates.Any(x => x.AsSpan().SequenceEqual(enc))) candidates.Add(enc);
        }
        foreach (var pw in candidates)
        {
            try { return new ZipCryptoDecryptStream(new ConcatReadStream([new MemoryReadStream(header), b]), pw, check); }
            catch (ArchiveException e) when (e.Code == ArchiveErrorCode.WrongPassword) { }
        }
        throw new ArchiveException(ArchiveErrorCode.WrongPassword);
    }
}

/// <summary>Finish authenticating AES ciphertext even when a decoder stops at its output limit.</summary>
internal sealed class AesMacCompletingStream : IReadStream
{
    readonly IReadStream _decoded;
    readonly WinZipAesDecryptStream _encrypted;
    bool _finished;

    public AesMacCompletingStream(IReadStream decoded, WinZipAesDecryptStream encrypted)
    {
        _decoded = decoded;
        _encrypted = encrypted;
    }

    public int Read(Span<byte> buffer)
    {
        int n = _decoded.Read(buffer);
        if (n != 0 || buffer.Length == 0 || _finished) return n;
        Span<byte> scratch = stackalloc byte[4096];
        while (_encrypted.Read(scratch) != 0) { }
        _finished = true;
        return 0;
    }
}

/// <summary>Stops after <c>limit</c> bytes of output (some encoders pad their streams).</summary>
internal sealed class LimitedOutputStream : IReadStream
{
    readonly IReadStream _base;
    long _left;
    readonly bool _enforce;
    readonly bool _requireEnd;

    public LimitedOutputStream(IReadStream b, long limit, bool requireEnd = false)
    {
        _base = b;
        _left = limit;
        _enforce = limit >= 0;
        _requireEnd = requireEnd;
    }

    public int Read(Span<byte> buffer)
    {
        if (!_enforce) return _base.Read(buffer);
        if (_left <= 0)
        {
            // The declared output count can be reached before the last
            // Deflate end code. Check that code even when the CRC matches.
            if (_requireEnd && !buffer.IsEmpty && _base.Read(buffer[..1]) != 0)
                throw ArchiveException.Corrupt("ZIP entry exceeds declared size");
            return 0;
        }
        int want = (int)Math.Min(buffer.Length, _left);
        int n = _base.Read(buffer[..want]);
        _left -= n;
        return n;
    }
}
