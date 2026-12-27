// SPDX-License-Identifier: MIT
// BinzipEngine - ALZ (ALZip) reader. Implemented from the community format description and
// black-box analysis of sample archives: "ALZ\1" archive header, "BLZ\1" file records with
// variable width size fields, "CLZ" end markers, multi-volume (.alz/.a00/.a01...), Store /
// Deflate / ALZ-bzip2, and PKWARE traditional encryption (12 byte header outside the size).

namespace Binzip.Engine;

public sealed class AlzReader : IArchiveFormatReader
{
    sealed record Record(byte[] RawName, byte Attributes, uint DosTime, byte Flags, byte Method, uint Crc,
                         long CompressedSize, long Size, long DataOffset);

    public string FormatName => "ALZ";
    List<ArchiveEntry> _entries = [];
    public IReadOnlyList<ArchiveEntry> Entries => _entries;
    public int CodePage { get; private set; }
    readonly List<Record> _records = [];
    readonly IRandomAccessSource _source;

    public AlzReader(IRandomAccessSource source, int codePage = 0)
    {
        _source = source;
        Parse();
        DecodeNames(codePage);
    }

    public static bool Probe(ReadOnlySpan<byte> head)
        => head.Length >= 4 && head[0] == 0x41 && head[1] == 0x4C && head[2] == 0x5A && head[3] == 0x01;

    /// <summary>Builds a continuous source from .alz + .a00 + .a01 ... volumes.</summary>
    public static IRandomAccessSource VolumeSource(string path)
    {
        var paths = Volumes.Alz(path);
        if (paths.Count == 1) return new FileSource(path);
        var parts = new List<IRandomAccessSource>();
        for (int k = 0; k < paths.Count; k++)
        {
            var f = new FileSource(paths[k]);
            bool isLast = k == paths.Count - 1;
            long start = k == 0 ? 0 : 8;
            long end = isLast ? f.Size : Math.Max(start, f.Size - 16);
            parts.Add(new SubSource(f, start, end - start));
        }
        return new MultiFileSource(parts);
    }

    void Parse()
    {
        var head = _source.Bytes(0, 8);
        if (!Probe(head)) throw new ArchiveException(ArchiveErrorCode.NotArchive);
        long pos = 8;
        while (pos + 4 <= _source.Size)
        {
            var sig = _source.Bytes(pos, 4);
            if (sig is [0x42, 0x4C, 0x5A, 0x01])
            {
                var h = _source.Bytes(pos + 4, 9);
                int nameLen = LE.U16(h, 0);
                byte attributes = h[2];
                uint time = LE.U32(h, 3);
                byte flags = h[7];
                long p = pos + 13;
                byte method = 0;
                uint crc = 0;
                long csize = 0, usize = 0;
                int width = flags >> 4;
                if (width != 0)
                {
                    if (width is not (1 or 2 or 4 or 8)) throw ArchiveException.Corrupt($"ALZ size field width {width}");
                    var opt = _source.Bytes(p, 6 + 2 * width);
                    method = opt[0];
                    crc = LE.U32(opt, 2);
                    for (int k = 0; k < width; k++) csize |= (long)opt[6 + k] << (8 * k);
                    for (int k = 0; k < width; k++) usize |= (long)opt[6 + width + k] << (8 * k);
                    p += 6 + 2 * width;
                }
                var name = _source.Bytes(p, nameLen);
                p += nameLen;
                _records.Add(new Record(name, attributes, time, flags, method, crc, csize, usize, p));
                pos = p + csize + ((flags & 1) != 0 && width != 0 ? 12 : 0);
            }
            else if (sig is [0x43, 0x4C, 0x5A, 0x01] or [0x43, 0x4C, 0x5A, 0x02])
            {
                break;
            }
            else
            {
                if (_records.Count == 0) throw ArchiveException.Corrupt("ALZ record signature");
                break; // trailing data we do not understand (e.g. comments)
            }
        }
    }

    static readonly string[] Methods = ["Store", "BZip2", "Deflate", "Deflate*"];

    void DecodeNames(int requested)
    {
        int cp = requested;
        if (cp == 0) cp = TextDecoding.DetectCodePage(_records.Select(r => r.RawName), "ko");
        if (cp == 0 && _records.Any(r => !TextDecoding.IsAscii(r.RawName))) cp = 65001;
        CodePage = cp;
        var list = new List<ArchiveEntry>(_records.Count);
        for (int i = 0; i < _records.Count; i++)
        {
            var r = _records[i];
            var name = TextDecoding.Decode(r.RawName, cp == 0 ? 949 : cp);
            bool isDir = (r.Attributes & 0x10) != 0 || name.EndsWith('/') || name.EndsWith('\\');
            var e = new ArchiveEntry(i, ArchivePaths.Normalize(name), isDir, isDir ? 0 : r.Size, r.CompressedSize)
            {
                RawName = r.RawName,
                Modified = DosDateTime.ToDate((ushort)(r.DosTime & 0xFFFF), (ushort)(r.DosTime >> 16)),
                Crc32 = (r.Flags >> 4) != 0 ? r.Crc : null,
                IsEncrypted = (r.Flags & 1) != 0,
                WindowsAttributes = r.Attributes,
            };
            e.Method = r.Method < Methods.Length ? Methods[r.Method] : $"Method {r.Method}";
            if (e.IsEncrypted) e.Method += " ZipCrypto";
            list.Add(e);
        }
        _entries = list;
    }

    public void SetCodePage(int codePage) => DecodeNames(codePage);

    public IReadStream OpenEntry(ArchiveEntry entry, string? password)
    {
        var r = _records[entry.Index];
        if (entry.IsDirectory || (r.Flags >> 4) == 0) return new MemoryReadStream([]);
        bool encrypted = (r.Flags & 1) != 0;
        IReadStream stream = _source.Stream(r.DataOffset, r.CompressedSize + (encrypted ? 12 : 0));
        if (encrypted)
        {
            if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
            stream = ZipReader.ZipCrypto(stream, password, [(byte)((r.Crc >> 16) & 0xFF), (byte)(r.Crc >> 24)], 949);
        }
        IReadStream decoded = r.Method switch
        {
            0 => stream,
            1 => new BZip2DecodeStream(stream, BZip2Variant.Alz),
            2 => new InflateStream(stream),
            _ => throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"ALZ method {r.Method}"),
        };
        return new CrcCheckingStream(new LimitedOutputStream(decoded, r.Size), r.Crc, r.Size);
    }
}
