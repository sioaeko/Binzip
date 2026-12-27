// SPDX-License-Identifier: MIT
// BinzipEngine - tar reader (v7, ustar, GNU long names, pax extended headers) and a pax writer.
// Compressed tars (.tar.gz/.bz2/.xz) are read through the corresponding decoder stream.

using System.Globalization;
using System.Text;

namespace Binzip.Engine;

public sealed class TarReader : IArchiveFormatReader
{
    public string FormatName { get; }
    List<ArchiveEntry> _entries = [];
    public IReadOnlyList<ArchiveEntry> Entries => _entries;
    public int CodePage { get; private set; }

    /// <summary>Re-opens the (possibly compressed) tar from the start.</summary>
    readonly Func<IReadStream> _openStream;
    readonly IRandomAccessSource? _seekable;
    List<long> _dataOffsets = [];
    List<byte[]> _rawNames = [];
    List<bool> _hasUtf8 = [];
    readonly bool _compressed;

    // sequential cache for compressed tars
    IReadStream? _seqStream;
    long _seqPos;

    public TarReader(IRandomAccessSource source, string? compression, Func<IReadStream> opener, int codePage = 0)
    {
        _compressed = compression != null;
        FormatName = compression != null ? $"TAR.{compression}" : "TAR";
        _openStream = opener;
        _seekable = compression == null ? source : null;
        Scan(codePage);
    }

    public bool IsSolid => _compressed;

    static readonly byte[] Ustar = "ustar"u8.ToArray();

    public static bool Probe(ReadOnlySpan<byte> head)
    {
        if (head.Length < 512) return false;
        if (head.Slice(257, 5).SequenceEqual(Ustar)) return true;
        return ChecksumOk(head);
    }

    internal static bool ChecksumOk(ReadOnlySpan<byte> h)
    {
        if (h.Length < 512) return false;
        var stored = Octal(h.Slice(148, 8));
        if (stored == null) return false;
        long sum = 0;
        for (int i = 0; i < 512; i++) sum += (i >= 148 && i < 156) ? 32 : h[i];
        return sum == stored && h[0] != 0;
    }

    internal static long? Octal(ReadOnlySpan<byte> field)
    {
        // base-256 (GNU) for big values
        if (field.Length > 0 && (field[0] & 0x80) != 0)
        {
            long v = field[0] & 0x7F;
            for (int i = 1; i < field.Length; i++) v = (v << 8) | field[i];
            return v;
        }
        long r = 0;
        bool seen = false;
        foreach (var b in field)
        {
            if (b is 0 or 32)
            {
                if (seen) break;
                continue;
            }
            if (b < 0x30 || b > 0x37) return null;
            r = r * 8 + (b - 0x30);
            seen = true;
        }
        return r;
    }

    static byte[] CString(ReadOnlySpan<byte> b)
    {
        int n = b.IndexOf((byte)0);
        return (n < 0 ? b : b[..n]).ToArray();
    }

    void Scan(int requested)
    {
        // Uncompressed TAR needs only headers to build its index. Keep read-ahead small and
        // seek over payloads instead of reading every archived byte.
        var indexedStream = _seekable != null ? new SourceStream(_seekable, 0, _seekable.Size, 4096) : null;
        IReadStream s = indexedStream ?? _openStream();
        long pos = 0;
        long SkipBody(long count)
        {
            if (indexedStream != null)
            {
                long skipped = Math.Min(count, Math.Max(0, indexedStream.Remaining));
                indexedStream.Seek(indexedStream.Position + skipped);
                return skipped;
            }
            return s.Skip(count);
        }
        static long PaddedSize(long size)
        {
            if (size < 0 || size > long.MaxValue - 511) throw ArchiveException.Corrupt("invalid tar size");
            return (size + 511) / 512 * 512;
        }
        byte[]? longName = null;
        byte[]? longLink = null;
        var pax = new Dictionary<string, string>();
        var globalPax = new Dictionary<string, string>();
        var entries = new List<ArchiveEntry>();
        var offsets = new List<long>();
        var names = new List<byte[]>();
        var utf8 = new List<bool>();
        int zeroBlocks = 0;

        while (true)
        {
            var header = s.ReadUpTo(512);
            if (header.Length < 512) break;
            pos += 512;
            if (header.All(b => b == 0))
            {
                zeroBlocks++;
                if (zeroBlocks >= 2) break;
                continue;
            }
            zeroBlocks = 0;
            if (!ChecksumOk(header))
            {
                if (entries.Count == 0) throw new ArchiveException(ArchiveErrorCode.NotArchive, "bad tar header");
                throw ArchiveException.Corrupt($"bad tar header checksum at {pos - 512}");
            }
            byte type = header[156];
            long size = Octal(header.AsSpan(124, 12)) ?? 0;
            long padded = PaddedSize(size);

            byte[] ReadBody()
            {
                if (size >= 64 << 20) throw ArchiveException.Corrupt("tar metadata too large");
                var body = s.ReadExactly((int)padded);
                pos += padded;
                return body[..(int)size];
            }

            switch ((char)type)
            {
                case 'L': longName = CString(ReadBody()); continue;
                case 'K': longLink = CString(ReadBody()); continue;
                case 'x': foreach (var kv in ParsePax(ReadBody())) pax[kv.Key] = kv.Value; continue;
                case 'g': foreach (var kv in ParsePax(ReadBody())) globalPax[kv.Key] = kv.Value; continue;
            }

            var nameBytes = CString(header.AsSpan(0, 100));
            bool isUstar = header.AsSpan(257, 5).SequenceEqual(Ustar);
            if (isUstar)
            {
                var prefix = CString(header.AsSpan(345, 155));
                if (prefix.Length > 0) nameBytes = [.. prefix, 0x2F, .. nameBytes];
            }
            if (longName != null) nameBytes = longName;
            bool nameIsUtf8 = false;
            if (pax.TryGetValue("path", out var pp) || globalPax.TryGetValue("path", out pp))
            {
                nameBytes = Encoding.UTF8.GetBytes(pp);
                nameIsUtf8 = true;
            }

            var linkBytes = CString(header.AsSpan(157, 100));
            if (longLink != null) linkBytes = longLink;
            if (pax.TryGetValue("linkpath", out var lp)) linkBytes = Encoding.UTF8.GetBytes(lp);

            long realSize = size;
            if (pax.TryGetValue("size", out var ps) && long.TryParse(ps, out var v)) realSize = v;
            long dataPadded = PaddedSize(realSize);

            var e = new ArchiveEntry(entries.Count, "", type == '5' || (nameBytes.Length > 0 && nameBytes[^1] == 0x2F), realSize, realSize)
            {
                RawName = nameBytes,
            };
            if (pax.TryGetValue("mtime", out var m) && double.TryParse(m, NumberStyles.Float, CultureInfo.InvariantCulture, out var t))
                e.Modified = DosDateTime.FromUnix((long)t);
            else if (Octal(header.AsSpan(136, 12)) is long mt) e.Modified = DosDateTime.FromUnix(mt);
            if (Octal(header.AsSpan(100, 8)) is long mode) e.PosixPermissions = (ushort)(mode & 0xFFF);
            e.Method = isUstar ? "ustar" : "tar";
            if (type == '2')
            {
                e.IsSymlink = true;
                e.LinkTarget = Encoding.UTF8.GetString(linkBytes);
                e.Size = 0;
            }
            else if (type == '1')
            {
                // hard link: expose as a link to the target (extractor copies it)
                e.LinkTarget = Encoding.UTF8.GetString(linkBytes);
                e.Method = "hardlink";
                e.Size = 0;
            }
            else if (type != 0 && type != '0' && type != '7' && !e.IsDirectory)
            {
                // devices, fifos and unknown types are skipped
                if (dataPadded > 0)
                {
                    long skipped = SkipBody(dataPadded);
                    pos += skipped;
                    if (skipped < dataPadded) break;
                }
                longName = null; longLink = null; pax.Clear();
                continue;
            }
            if (e.IsDirectory) e.Size = 0;

            offsets.Add(pos);
            names.Add(nameBytes);
            utf8.Add(nameIsUtf8);
            entries.Add(e);
            if (dataPadded > 0)
            {
                long skipped = SkipBody(dataPadded);
                pos += skipped;
                if (skipped < dataPadded) break; // truncated tar: keep what we have
            }
            longName = null; longLink = null; pax.Clear();
        }
        (s as IDisposable)?.Dispose();
        _entries = entries;
        _dataOffsets = offsets;
        _rawNames = names;
        _hasUtf8 = utf8;
        DecodeNames(requested);
    }

    internal static Dictionary<string, string> ParsePax(byte[] body)
    {
        var out_ = new Dictionary<string, string>();
        int i = 0;
        while (i < body.Length)
        {
            int sp = Array.IndexOf(body, (byte)0x20, i);
            if (sp < 0) break;
            if (!int.TryParse(Encoding.ASCII.GetString(body, i, sp - i), out int len) || len <= 0 || i + len > body.Length) break;
            int recStart = sp + 1, recEnd = i + len - 1;
            if (recEnd > recStart)
            {
                int eq = Array.IndexOf(body, (byte)0x3D, recStart, recEnd - recStart);
                if (eq >= 0)
                    out_[Encoding.UTF8.GetString(body, recStart, eq - recStart)] = Encoding.UTF8.GetString(body, eq + 1, recEnd - eq - 1);
            }
            i += len;
        }
        return out_;
    }

    void DecodeNames(int requested)
    {
        int cp = requested;
        if (cp == 0) cp = TextDecoding.DetectCodePage(_rawNames.Where((_, i) => !_hasUtf8[i]));
        CodePage = cp;
        for (int i = 0; i < _entries.Count; i++)
        {
            var name = _hasUtf8[i] ? Encoding.UTF8.GetString(_rawNames[i]) : TextDecoding.Decode(_rawNames[i], cp);
            _entries[i].Path = ArchivePaths.Normalize(name);
        }
    }

    public void SetCodePage(int codePage) => DecodeNames(codePage);

    public IReadStream OpenEntry(ArchiveEntry entry, string? password)
    {
        if (entry.IsDirectory || entry.IsSymlink || entry.Size == 0) return new MemoryReadStream([]);
        long offset = _dataOffsets[entry.Index];
        if (_seekable != null) return _seekable.Stream(offset, entry.Size);
        // compressed: reuse the sequential stream when moving forward
        if (_seqStream == null || _seqPos > offset)
        {
            _seqStream = _openStream();
            _seqPos = 0;
        }
        var s = _seqStream;
        long skipped = s.Skip(offset - _seqPos);
        _seqPos += skipped;
        if (_seqPos < offset) throw new ArchiveException(ArchiveErrorCode.Truncated);
        long padded = (entry.Size + 511) / 512 * 512;
        var limited = new LimitedReadStream(s, entry.Size);
        return new TrailingSkipStream(limited, () =>
        {
            s.Skip(padded - entry.Size);
            _seqPos = offset + padded;
        }, consumed => _seqPos = offset + consumed);
    }
}

/// <summary>Runs <c>after</c> once the wrapped stream is exhausted.</summary>
internal sealed class TrailingSkipStream : IReadStream
{
    readonly LimitedReadStream _base;
    Action? _after;
    readonly Action<long> _onPartial;
    long _consumed;

    public TrailingSkipStream(LimitedReadStream b, Action after, Action<long> onPartial)
    {
        _base = b;
        _after = after;
        _onPartial = onPartial;
    }

    public int Read(Span<byte> buffer)
    {
        int n = _base.Read(buffer);
        _consumed += n;
        _onPartial(_consumed);
        if (n == 0 && buffer.Length > 0 && _after != null)
        {
            var a = _after;
            _after = null;
            a();
        }
        return n;
    }
}

/// <summary>Writes pax-restricted ustar archives (long and Unicode names via pax headers).</summary>
public sealed class TarWriter
{
    readonly IWriteStream _output;
    long _written;

    public TarWriter(IWriteStream output) => _output = output;

    static byte[] Octal(long v, int width)
    {
        var s = Convert.ToString(v, 8);
        if (s.Length > width - 1) s = new string('7', width - 1);
        var padded = s.PadLeft(width - 1, '0');
        return [.. Encoding.ASCII.GetBytes(padded), 0];
    }

    static byte[] Header(byte[] name, long size, int mode, DateTime mtime, byte type, byte[]? link = null)
    {
        var h = new byte[512];
        void Put(ReadOnlySpan<byte> bytes, int at, int max) => bytes[..Math.Min(bytes.Length, max)].CopyTo(h.AsSpan(at));
        Put(name, 0, 100);
        Put(Octal(mode, 8), 100, 8);
        Put(Octal(0, 8), 108, 8);
        Put(Octal(0, 8), 116, 8);
        Put(Octal(size, 12), 124, 12);
        Put(Octal(Math.Max(0, DosDateTime.ToUnix(mtime)), 12), 136, 12);
        Put("        "u8, 148, 8);
        h[156] = type;
        Put(link ?? [], 157, 100);
        Put("ustar\0"u8, 257, 6);
        Put("00"u8, 263, 2);
        int sum = 0;
        foreach (var b in h) sum += b;
        Put([.. Encoding.ASCII.GetBytes(Convert.ToString(sum, 8).PadLeft(6, '0')), 0, 32], 148, 8);
        return h;
    }

    void WritePadded(byte[] bytes)
    {
        _output.Write(bytes);
        _written += bytes.Length;
        int pad = (512 - bytes.Length % 512) % 512;
        if (pad > 0) { _output.Write(new byte[pad]); _written += pad; }
    }

    static byte[] PaxRecord(string key, string value)
    {
        var body = $" {key}={value}\n";
        int bodyLen = Encoding.UTF8.GetByteCount(body);
        int len = bodyLen + 1;
        while (len.ToString(CultureInfo.InvariantCulture).Length + bodyLen != len) len = len.ToString(CultureInfo.InvariantCulture).Length + bodyLen;
        return Encoding.UTF8.GetBytes($"{len}{body}");
    }

    public void Add(string path, long size, int mode, DateTime mtime, bool isDirectory = false,
                    string? symlinkTarget = null, IReadStream? content = null, Action<int>? progress = null)
    {
        var name = Encoding.UTF8.GetBytes(path);
        if (isDirectory && (name.Length == 0 || name[^1] != 0x2F)) name = [.. name, 0x2F];
        var link = Encoding.UTF8.GetBytes(symlinkTarget ?? "");
        const long maxOctal = 0x1FFFFFFFF; // 0o77777777777
        bool needsPax = name.Length > 100 || link.Length > 100 || name.Any(b => b >= 0x80) || size >= maxOctal;
        if (needsPax)
        {
            var pax = new ByteBuilder();
            pax.Add(PaxRecord("path", Encoding.UTF8.GetString(name)));
            if (link.Length > 0) pax.Add(PaxRecord("linkpath", symlinkTarget!));
            if (size >= maxOctal) pax.Add(PaxRecord("size", size.ToString(CultureInfo.InvariantCulture)));
            pax.Add(PaxRecord("mtime", DosDateTime.ToUnix(mtime).ToString(CultureInfo.InvariantCulture)));
            var suffix = name.Length > 80 ? name[^80..] : name;
            var paxName = Encoding.UTF8.GetBytes("PaxHeaders/" + Encoding.UTF8.GetString(suffix));
            if (paxName.Length > 99) paxName = paxName[..99];
            _output.Write(Header(paxName, pax.Count, 0x1A4, mtime, (byte)'x'));
            _written += 512;
            WritePadded(pax.ToArray());
        }
        var shortName = name.Length > 99 ? name[^99..] : name;
        byte type = isDirectory ? (byte)'5' : (symlinkTarget != null ? (byte)'2' : (byte)'0');
        long dataSize = (isDirectory || symlinkTarget != null) ? 0 : size;
        _output.Write(Header(shortName, dataSize, mode, mtime, type, link.Length > 100 ? link[..100] : link));
        _written += 512;
        if (dataSize > 0 && content != null)
        {
            long copied = 0;
            content.CopyTo(new DelegateWriteStream(buf =>
            {
                long n = Math.Min(buf.Length, dataSize - copied);
                if (n > 0) _output.Write(buf[..(int)n]);
                copied += buf.Length;
            }), progress: progress);
            if (copied < dataSize)
            { // file shrank while reading: pad with zeros to keep the archive valid
                long left = dataSize - copied;
                var zeros = new byte[64 * 1024];
                while (left > 0)
                {
                    int k = (int)Math.Min(zeros.Length, left);
                    _output.Write(zeros.AsSpan(0, k));
                    left -= k;
                }
            }
            int pad = (int)((512 - dataSize % 512) % 512);
            if (pad > 0) _output.Write(new byte[pad]);
            _written += dataSize + pad;
        }
    }

    public void Finish()
    {
        _output.Write(new byte[1024]);
        _written += 1024;
    }
}
