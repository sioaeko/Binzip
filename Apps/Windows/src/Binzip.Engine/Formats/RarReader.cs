// SPDX-License-Identifier: MIT
// BinzipEngine - RAR reader. The RAR 5.0 container follows RARLAB's published "RAR 5.0 archive
// format" technote (vint fields, typed headers with extra areas, file encryption and hash
// records, archive encryption header, volumes). The RAR 4.x container (fixed little endian
// headers with 16 bit CRCs, Unicode name encoding, salts, old and new volume naming) and the
// RAR 3.x key derivation were written from public descriptions and black-box analysis of
// archives produced by RAR itself. No unrar code was used. Extraction only: RAR's license does
// not allow writing a RAR compressor, and Binzip does not contain one.
//
// Supported: store, RAR 5.0 LZ (+ delta / E8 / E8E9 / ARM filters), RAR 2.9/3.x LZ and PPMd
// (+ the standard E8 / E8E9 / delta / audio / true color filter programs), solid archives,
// multi-volume sets (.part1.rar..., .rar/.r00...), AES-256 (RAR5, with header encryption and
// password check value), AES-128 (RAR 3.x/4.x, with header encryption), CRC-32 and BLAKE2sp.
// Not supported: custom RarVM programs, RAR 1.5/2.0 compression.

using System.Buffers;
using System.Security.Cryptography;
using System.Text;

namespace Binzip.Engine;

public sealed partial class RarReader : IArchiveFormatReader
{
    static readonly byte[] Signature4 = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00];
    static readonly byte[] Signature5 = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00];

    public static bool Probe(ReadOnlySpan<byte> head) => head.StartsWith(Signature4) || head.StartsWith(Signature5);

    sealed record Segment(int Volume, long Offset, long Size);

    /// <summary>RAR 5.0 file encryption record.</summary>
    sealed class Encryption5
    {
        public int KdfLog;
        public byte[] Salt = [];
        public byte[] Iv = [];
        public byte[]? Check;    // 8 byte password check value
        public bool TweakedChecksums;
    }

    sealed class Item
    {
        public bool IsRar5 = true;
        public byte[] RawName = [];
        public string? UnicodeName;   // RAR5 names and RAR4 names stored as Unicode
        public bool IsDirectory;
        public long Size;
        public ulong Attributes;
        public int HostOs;
        public DateTime? Modified;
        public uint? Crc;
        public byte[]? Blake2;
        public List<Segment> Segments = [];
        public int Method;            // 0 store ... 5 best
        public int Version;           // RAR5 algorithm version, or RAR4 UNP_VER
        public long DictionarySize;
        public bool Solid;
        public Encryption5? Encryption5;
        public byte[]? Salt4;
        public bool Encrypted4;
        public int RedirectType;
        public string? RedirectTarget;
        public bool Continues;        // data continues in a volume that is missing
        public long PackedSize => Segments.Sum(s => s.Size);
        public bool IsEncrypted => Encryption5 != null || Encrypted4;
        /// <summary>Takes part in LZ decoding (directories, stored files and links do not).</summary>
        public bool IsLz => !IsDirectory && Method != 0 && RedirectType == 0;
    }

    public string FormatName { get; private set; } = "RAR";
    List<ArchiveEntry> _entries = [];
    public IReadOnlyList<ArchiveEntry> Entries => _entries;
    public bool IsSolid { get; private set; }
    public string? Comment { get; private set; }
    public int CodePage { get; private set; }
    readonly List<Item> _items = [];
    readonly IReadOnlyList<IRandomAccessSource> _sources;

    /// <summary>
    /// Derived keys by password, salt and KDF parameters, shared by all readers: RAR 3.x keys cost
    /// 2^18 SHA-1 rounds and every entry of an archive normally uses the same salt.
    /// </summary>
    static readonly Dictionary<string, byte[][]> KeyCache = [];
    static readonly object KeyLock = new();

    static byte[][]? CachedKey(string k)
    {
        lock (KeyLock) return KeyCache.TryGetValue(k, out var v) ? v : null;
    }

    static void StoreKey(string k, byte[][] v)
    {
        lock (KeyLock)
        {
            if (KeyCache.Count > 64) KeyCache.Clear();
            KeyCache[k] = v;
        }
    }

    Item? _commentItem;

    // Sequential decoding cache for solid archives.
    RarUnpacker? _cachedUnpacker;
    int _cachedChain = -1;
    int _cachedNext = -1;
    string? _cachedPassword;

    /// <summary><paramref name="sources"/> are the volumes in order. <paramref name="password"/> is needed when headers are encrypted.</summary>
    public RarReader(IReadOnlyList<IRandomAccessSource> sources, string? password = null, int codePage = 0)
    {
        if (sources.Count == 0) throw new ArchiveException(ArchiveErrorCode.NotArchive);
        _sources = sources;
        // Entries whose data continues past the last available volume keep Continues and
        // report MissingVolume when opened.
        for (int i = 0; i < sources.Count; i++)
        {
            var src = sources[i];
            var head = src.BytesUpTo(0, 8);
            bool more;
            if (head.AsSpan().StartsWith(Signature5))
            {
                FormatName = "RAR5";
                more = ParseRar5(i, src, password);
            }
            else if (head.AsSpan().StartsWith(Signature4))
            {
                FormatName = "RAR";
                more = ParseRar4(i, src, password);
            }
            else
            {
                if (i == 0) throw new ArchiveException(ArchiveErrorCode.NotArchive);
                throw new ArchiveException(ArchiveErrorCode.MissingVolume, $"volume {i + 1} is not a RAR volume");
            }
            if (!more) break;
        }
        BuildEntries(codePage);
        if (_commentItem != null)
        {
            try { Comment = ReadComment(_commentItem); } catch (ArchiveException) { }
        }
    }

    // MARK: - RAR 5.0 headers

    static ulong Vint(ByteCursor c)
    {
        ulong v = 0;
        int shift = 0;
        while (true)
        {
            byte b = c.U8();
            if (shift < 64) v |= (ulong)(b & 0x7F) << shift;
            if (b < 0x80) return v;
            shift += 7;
            if (shift > 63) throw ArchiveException.Corrupt("RAR5 vint");
        }
    }

    /// <summary>Parses one RAR5 volume. Returns true when the archive continues in the next volume.</summary>
    bool ParseRar5(int volume, IRandomAccessSource src, string? password)
    {
        long pos = 8;
        byte[]? headerKey = null;
        while (pos < src.Size)
        {
            byte[] header;
            long dataStart;
            if (headerKey != null)
            {
                if (pos + 32 > src.Size) break;
                var iv = src.Bytes(pos, 16);
                var first = DecryptCbc(src.Bytes(pos + 16, 16), headerKey, iv);
                var c0 = new ByteCursor(first, 4);
                ulong size0 = Vint(c0);
                if (size0 == 0 || size0 >= 0x200000) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                int total = c0.Pos + (int)size0;
                int padded = (total + 15) & ~15;
                header = DecryptCbc(src.Bytes(pos + 16, padded), headerKey, iv)[..total];
                dataStart = pos + 16 + padded;
            }
            else
            {
                var start = src.BytesUpTo(pos, 7);
                if (start.Length < 5) break;
                var c0 = new ByteCursor(start, 4);
                ulong size0 = Vint(c0);
                if (size0 == 0 || size0 >= 0x200000) throw ArchiveException.Corrupt("RAR5 header size");
                int total = c0.Pos + (int)size0;
                header = src.Bytes(pos, total);
                dataStart = pos + total;
            }
            if (Crc32.Checksum(header.AsSpan(4)) != LE.U32(header, 0))
            {
                if (headerKey != null) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                throw ArchiveException.Corrupt("RAR5 header CRC");
            }
            var c = new ByteCursor(header, 4);
            Vint(c);
            ulong type = Vint(c);
            ulong flags = Vint(c);
            int extraSize = (flags & 1) != 0 ? (int)Vint(c) : 0;
            long dataSize = (flags & 2) != 0 ? (long)Vint(c) : 0;
            if (extraSize > header.Length - c.Pos) throw ArchiveException.Corrupt("RAR5 extra area");
            int extraStart = header.Length - extraSize;
            pos = dataStart + dataSize;

            switch (type)
            {
                case 1: // main archive header
                    {
                        ulong archiveFlags = Vint(c);
                        if ((archiveFlags & 4) != 0) IsSolid = true;
                        break;
                    }
                case 2:
                case 3: // file / service header
                    {
                        var item = ParseRar5File(c, extraStart, header);
                        var seg = new Segment(volume, dataStart, dataSize);
                        if (type == 3)
                        {
                            if (Encoding.UTF8.GetString(item.RawName) == "CMT")
                            {
                                item.Segments = [seg];
                                _commentItem = item;
                            }
                            continue;
                        }
                        if ((flags & 0x08) != 0 && _items.Count > 0 && _items[^1].RawName.AsSpan().SequenceEqual(item.RawName))
                        {
                            // continuation of a file split across volumes: the last part has the real checksum
                            var prev = _items[^1];
                            prev.Segments.Add(seg);
                            prev.Crc = item.Crc;
                            prev.Blake2 = item.Blake2;
                            prev.Continues = (flags & 0x10) != 0;
                            // One CBC stream across parts (first IV), but only the last part's
                            // record says whether its checksums are tweaked.
                            if (item.Encryption5 != null && prev.Encryption5 != null) prev.Encryption5.TweakedChecksums = item.Encryption5.TweakedChecksums;
                            continue;
                        }
                        item.Segments = [seg];
                        item.Continues = (flags & 0x10) != 0;
                        _items.Add(item);
                        break;
                    }
                case 4: // archive encryption header
                    {
                        ulong version = Vint(c);
                        if (version != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, $"RAR5 encryption version {version}");
                        ulong encFlags = Vint(c);
                        int kdf = c.U8();
                        var salt = c.Take(16);
                        var check = (encFlags & 1) != 0 ? c.Take(12) : null;
                        if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
                        var keys = Rar5Keys(password, salt, kdf);
                        if (check != null && !CheckMatches(check, keys[2])) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                        headerKey = keys[0];
                        break;
                    }
                case 5: // end of archive
                    {
                        ulong endFlags = Vint(c);
                        return (endFlags & 1) != 0;
                    }
            }
        }
        return false;
    }

    static Item ParseRar5File(ByteCursor c, int extraStart, byte[] header)
    {
        var it = new Item { IsRar5 = true };
        ulong fileFlags = Vint(c);
        ulong unpSize = Vint(c);
        it.Attributes = Vint(c);
        if ((fileFlags & 2) != 0) it.Modified = DosDateTime.FromUnix(c.U32());
        if ((fileFlags & 4) != 0) it.Crc = c.U32();
        ulong compInfo = Vint(c);
        it.HostOs = (int)Vint(c);
        int nameLen = (int)Vint(c);
        it.RawName = c.Take(nameLen);
        it.UnicodeName = Encoding.UTF8.GetString(it.RawName);
        it.IsDirectory = (fileFlags & 1) != 0;
        it.Size = (fileFlags & 8) != 0 ? -1 : (long)Math.Min(unpSize, long.MaxValue);
        it.Version = (int)(compInfo & 0x3F);
        it.Solid = (compInfo & 0x40) != 0;
        it.Method = (int)((compInfo >> 7) & 7);
        long dict = 0x20000L << (int)((compInfo >> 10) & 0x1F);
        if (it.Version > 0) dict += dict / 32 * (long)((compInfo >> 15) & 0x1F);
        it.DictionarySize = dict;

        var x = new ByteCursor(header, extraStart);
        while (x.Remaining > 0)
        {
            int size = (int)Vint(x);
            int recordStart = x.Pos;
            if (size <= 0 || size > x.Remaining) throw ArchiveException.Corrupt("RAR5 extra record");
            var r = new ByteCursor(header[recordStart..(recordStart + size)]);
            ulong type = Vint(r);
            switch (type)
            {
                case 1: // encryption
                    {
                        ulong version = Vint(r);
                        if (version != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, $"RAR5 encryption version {version}");
                        ulong flags = Vint(r);
                        int kdf = r.U8();
                        var salt = r.Take(16);
                        var iv = r.Take(16);
                        byte[]? check = null;
                        if ((flags & 1) != 0)
                        {
                            var v = r.Take(12);
                            // The last 4 bytes protect the check value itself (SHA-256 of the first 8).
                            if (SHA256.HashData(v.AsSpan(0, 8)).AsSpan(0, 4).SequenceEqual(v.AsSpan(8, 4))) check = v[..8];
                        }
                        it.Encryption5 = new Encryption5 { KdfLog = kdf, Salt = salt, Iv = iv, Check = check, TweakedChecksums = (flags & 2) != 0 };
                        break;
                    }
                case 2: // hash
                    if (Vint(r) == 0) it.Blake2 = r.Take(32);
                    break;
                case 3: // high precision times
                    {
                        ulong flags = Vint(r);
                        if ((flags & 2) != 0)
                        {
                            if ((flags & 1) != 0)
                            {
                                double t = r.U32();
                                // nanoseconds follow all the stored times
                                if ((flags & 0x10) != 0)
                                {
                                    int count = new ulong[] { 2, 4, 8 }.Count(f => (flags & f) != 0);
                                    var n = new ByteCursor(r.Bytes, r.Pos + (count - 1) * 4);
                                    try { t += n.U32() / 1e9; } catch (ArchiveException) { }
                                }
                                try { it.Modified = DateTimeOffset.FromUnixTimeMilliseconds((long)(t * 1000)).LocalDateTime; }
                                catch (ArgumentOutOfRangeException) { }
                            }
                            else it.Modified = DosDateTime.FromFileTime(r.U64());
                        }
                        break;
                    }
                case 5: // redirection (links)
                    {
                        it.RedirectType = (int)Vint(r);
                        Vint(r);
                        int len = (int)Vint(r);
                        it.RedirectTarget = Encoding.UTF8.GetString(r.Take(len));
                        break;
                    }
            }
            x.Pos = recordStart + size;
        }
        return it;
    }

    // MARK: - RAR 4.x headers

    /// <summary>Parses one RAR 1.5-4.x volume. Returns true when the archive continues in the next volume.</summary>
    bool ParseRar4(int volume, IRandomAccessSource src, string? password)
    {
        long pos = 7;
        bool encryptedHeaders = false;
        bool volumeFlag = false;
        while (pos + 7 <= src.Size)
        {
            byte[] header;
            long headerEnd;
            if (encryptedHeaders)
            {
                if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
                if (pos + 24 > src.Size) break;
                var salt = src.Bytes(pos, 8);
                var keys = Rar3Key(password, salt);
                var first = DecryptCbc(src.Bytes(pos + 8, 16), keys[0], keys[1]);
                int size = LE.U16(first, 5);
                if (size < 7) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                int padded = (size + 15) & ~15;
                if (pos + 8 + padded > src.Size) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                header = DecryptCbc(src.Bytes(pos + 8, padded), keys[0], keys[1])[..size];
                headerEnd = pos + 8 + padded;
            }
            else
            {
                var b = src.Bytes(pos, 7);
                int size = LE.U16(b, 5);
                if (size < 7) throw ArchiveException.Corrupt("RAR header size");
                header = src.Bytes(pos, size);
                headerEnd = pos + size;
            }
            byte type = header[2];
            ushort flags = LE.U16(header, 3);
            bool crcOk = (ushort)(Crc32.Checksum(header.AsSpan(2)) & 0xFFFF) == LE.U16(header, 0);
            if (!crcOk)
            {
                if (encryptedHeaders) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                if (type is 0x74 or 0x73) throw ArchiveException.Corrupt("RAR header CRC");
            }
            long addSize = 0;
            switch (type)
            {
                case 0x73: // archive header
                    volumeFlag = (flags & 0x0001) != 0;
                    if ((flags & 0x0008) != 0) IsSolid = true;
                    if ((flags & 0x0080) != 0)
                    {
                        if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
                        encryptedHeaders = true;
                    }
                    break;
                case 0x74:
                case 0x7A: // file header, service header
                    {
                        if (header.Length < 32) throw ArchiveException.Corrupt("RAR file header");
                        var c = new ByteCursor(header, 7);
                        long packSize = c.U32();
                        long unpSize = c.U32();
                        var it = new Item { IsRar5 = false };
                        it.HostOs = c.U8();
                        it.Crc = c.U32();
                        uint dosTime = c.U32();
                        it.Version = c.U8();
                        it.Method = c.U8() - 0x30;
                        int nameSize = c.U16();
                        it.Attributes = c.U32();
                        if ((flags & 0x0100) != 0)
                        {
                            packSize |= (long)c.U32() << 32;
                            unpSize |= (long)c.U32() << 32;
                        }
                        var name = c.Take(nameSize);
                        if ((flags & 0x0400) != 0) it.Salt4 = c.Take(8);
                        it.Modified = DosDateTime.ToDate((ushort)(dosTime & 0xFFFF), (ushort)(dosTime >> 16));
                        if ((flags & 0x1000) != 0 && ExtendedMTime(c, dosTime) is DateTime precise) it.Modified = precise;
                        int z = Array.IndexOf(name, (byte)0);
                        if ((flags & 0x0200) != 0 && z >= 0)
                        {
                            it.RawName = name[..z];
                            it.UnicodeName = DecodeUnicodeName(name[..z], name[(z + 1)..]);
                        }
                        else
                        {
                            it.RawName = name;
                            if ((flags & 0x0200) != 0) it.UnicodeName = Encoding.UTF8.GetString(name);
                        }
                        it.IsDirectory = (flags & 0x00E0) == 0x00E0;
                        it.DictionarySize = 0x10000L << ((flags >> 5) & 7);
                        it.Solid = (flags & 0x0010) != 0;
                        it.Encrypted4 = (flags & 0x0004) != 0;
                        it.Size = unpSize;
                        addSize = packSize;
                        var seg = new Segment(volume, headerEnd, packSize);
                        if (type == 0x7A)
                        {
                            if (it.RawName.AsSpan().SequenceEqual("CMT"u8))
                            {
                                it.Segments = [seg];
                                _commentItem = it;
                            }
                            break;
                        }
                        if ((flags & 0x0001) != 0 && _items.Count > 0 && _items[^1].RawName.AsSpan().SequenceEqual(it.RawName))
                        {
                            var prev = _items[^1];
                            prev.Segments.Add(seg);
                            prev.Crc = it.Crc;
                            prev.Continues = (flags & 0x0002) != 0;
                            break;
                        }
                        it.Segments = [seg];
                        it.Continues = (flags & 0x0002) != 0;
                        _items.Add(it);
                        break;
                    }
                case 0x7B: // end of archive
                    return (flags & 0x0001) != 0;
                default:
                    if ((flags & 0x8000) != 0 && header.Length >= 11) addSize = LE.U32(header, 7);
                    break;
            }
            pos = headerEnd + addSize;
        }
        // Old volumes without an end header: trust the archive header's volume flag.
        return volumeFlag && _items.Count > 0 && _items[^1].Continues;
    }

    /// <summary>Extended time field of RAR 2.9+: refines the modification time to 100 ns.</summary>
    static DateTime? ExtendedMTime(ByteCursor c, uint dosTime)
    {
        try
        {
            ushort flags = c.U16();
            int mode = flags >> 12;
            if ((mode & 8) == 0) return null;
            if (DosDateTime.ToDate((ushort)(dosTime & 0xFFFF), (ushort)(dosTime >> 16)) is not DateTime date) return null;
            if ((mode & 4) != 0) date = date.AddSeconds(1);
            int count = mode & 3;
            long rem = 0;
            for (int k = 0; k < count; k++) rem |= (long)c.U8() << ((k + 3 - count) * 8);
            return date.AddTicks(rem);
        }
        catch (ArchiveException) { return null; }
    }

    /// <summary>RAR 2.x-4.x Unicode names: a compact encoding against the ASCII name stored before it.</summary>
    internal static string? DecodeUnicodeName(byte[] std, byte[] enc)
    {
        if (enc.Length == 0) return null;
        var out_ = new StringBuilder();
        int p = 0;
        int high = enc[p++];
        int flags = 0;
        int flagBits = 0;
        int? Byte() => p < enc.Length ? enc[p++] : null;
        while (p < enc.Length)
        {
            if (flagBits == 0)
            {
                flags = enc[p++];
                flagBits = 8;
            }
            switch (flags >> 6)
            {
                case 0:
                    if (Byte() is int b0) out_.Append((char)b0);
                    break;
                case 1:
                    if (Byte() is int b1) out_.Append((char)(b1 | (high << 8)));
                    break;
                case 2:
                    if (Byte() is int lo && Byte() is int hi) out_.Append((char)(lo | (hi << 8)));
                    break;
                default:
                    {
                        if (Byte() is not int len) break;
                        if ((len & 0x80) != 0)
                        {
                            if (Byte() is not int corr) break;
                            for (int k = 0; k < (len & 0x7F) + 2; k++)
                                if (out_.Length < std.Length) out_.Append((char)(((std[out_.Length] + corr) & 0xFF) | (high << 8)));
                        }
                        else
                        {
                            for (int k = 0; k < len + 2; k++)
                                if (out_.Length < std.Length) out_.Append((char)std[out_.Length]);
                        }
                        break;
                    }
            }
            flags = (flags << 2) & 0xFF;
            flagBits -= 2;
        }
        return out_.ToString();
    }

    // MARK: - Entries

    static readonly string[] Levels = ["Store", "Fastest", "Fast", "Normal", "Good", "Best"];

    void BuildEntries(int requested)
    {
        var legacy = _items.Where(it => it.UnicodeName == null && !TextDecoding.IsAscii(it.RawName)).Select(it => it.RawName).ToList();
        int cp = requested;
        if (cp == 0 && legacy.Count > 0)
        {
            cp = TextDecoding.DetectCodePage(legacy);
            if (cp == 0 && legacy.All(n => TextDecoding.IsValidUtf8(n))) cp = 65001;
        }
        CodePage = legacy.Count == 0 ? 0 : cp;
        var list = new List<ArchiveEntry>(_items.Count);
        for (int i = 0; i < _items.Count; i++)
        {
            var it = _items[i];
            var name = it.UnicodeName ?? TextDecoding.Decode(it.RawName, cp == 0 ? 437 : cp);
            var e = new ArchiveEntry(i, ArchivePaths.Normalize(name), it.IsDirectory, it.IsDirectory ? 0 : it.Size, it.PackedSize)
            {
                Modified = it.Modified,
                IsEncrypted = it.IsEncrypted,
            };
            if (it.UnicodeName == null) e.RawName = it.RawName;
            if (!(it.Encryption5?.TweakedChecksums ?? false)) e.Crc32 = it.IsDirectory ? null : it.Crc;
            bool unix = it.IsRar5 ? it.HostOs == 1 : it.HostOs == 3;
            if (unix)
            {
                e.PosixPermissions = (ushort)(it.Attributes & 0xFFF);
                if (!it.IsDirectory && (it.Attributes & 0xF000) == 0xA000) e.IsSymlink = true;
            }
            else e.WindowsAttributes = (uint)(it.Attributes & 0x27);
            switch (it.RedirectType)
            {
                case 1:
                case 2:
                case 3:
                    e.IsSymlink = true;
                    e.LinkTarget = it.RedirectTarget;
                    break;
                case 4:
                case 5:
                    e.Method = "hardlink";
                    e.LinkTarget = it.RedirectTarget;
                    break;
            }
            if (e.Method.Length == 0)
            {
                var level = it.Method >= 0 && it.Method < Levels.Length ? Levels[it.Method] : $"Method {it.Method}";
                e.Method = it.Method == 0 ? level : (it.IsRar5 ? $"RAR5 {level}" : $"RAR{it.Version / 10}.{it.Version % 10} {level}");
                if (it.Encryption5 != null) e.Method += " AES-256";
                else if (it.Encrypted4) e.Method += " AES-128";
            }
            list.Add(e);
        }
        _entries = list;
    }

    public void SetCodePage(int codePage) => BuildEntries(codePage);

    // MARK: - Crypto

    static byte[] DecryptCbc(byte[] data, byte[] key, byte[] iv)
    {
        using var aes = Aes.Create();
        aes.Key = key;
        int usable = data.Length - data.Length % 16;
        return aes.DecryptCbc(data.AsSpan(0, usable), iv, PaddingMode.None);
    }

    /// <summary>The first 8 bytes of a stored check value against the derived 32 byte value.</summary>
    static bool CheckMatches(byte[] stored, byte[] derived)
    {
        var folded = new byte[8];
        for (int i = 0; i < derived.Length; i++) folded[i % 8] ^= derived[i];
        return stored.AsSpan(0, Math.Min(8, stored.Length)).SequenceEqual(folded);
    }

    /// <summary>
    /// RAR5 key derivation: one PBKDF2-HMAC-SHA256 chain read at three points. The value after
    /// 2^kdfLog iterations is the AES-256 key, 16 iterations later the checksum key, and 16 more
    /// the password check value. Returns [key, hashKey, check].
    /// </summary>
    static byte[][] Rar5Keys(string password, byte[] salt, int kdfLog)
    {
        if (kdfLog > 24) throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, $"RAR5 KDF count 2^{kdfLog}");
        string cacheKey = $"5\0{password}\0{Convert.ToHexString(salt)}\0{kdfLog}";
        if (CachedKey(cacheKey) is byte[][] k) return k;
        var pw = Encoding.UTF8.GetBytes(password);
        using var mac = new HMACSHA256(pw);
        var u = mac.ComputeHash([.. salt, 0, 0, 0, 1]);
        var t = (byte[])u.Clone();
        var out_ = new byte[3][];
        int[] rounds = [(1 << kdfLog) - 1, 16, 16];
        Span<byte> next = stackalloc byte[32];
        for (int r = 0; r < 3; r++)
        {
            for (int n = 0; n < rounds[r]; n++)
            {
                mac.TryComputeHash(u, next, out _);
                next.CopyTo(u);
                for (int i = 0; i < 32; i++) t[i] ^= u[i];
            }
            out_[r] = (byte[])t.Clone();
        }
        StoreKey(cacheKey, out_);
        return out_;
    }

    /// <summary>
    /// RAR 3.x/4.x key derivation: 2^18 SHA-1 rounds over UTF-16LE password + salt + counter.
    /// Intermediate digests give the IV; the final digest (as little endian words) the AES-128 key.
    /// </summary>
    static byte[][] Rar3Key(string password, byte[] salt)
    {
        string cacheKey = $"3\0{password}\0{Convert.ToHexString(salt)}";
        if (CachedKey(cacheKey) is byte[][] k) return k;
        var pwChars = password.Length > 127 ? password[..127] : password;
        byte[] seed = [.. Encoding.Unicode.GetBytes(pwChars), .. salt];
        const int rounds = 0x40000;
        const int step = rounds / 16;
        using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA1);
        var iv = new byte[16];
        var unit = new byte[seed.Length + 3];
        seed.CopyTo(unit, 0);
        int unitLength = unit.Length;
        // Keep scratch space bounded independently of the password length.
        int chunkUnits = Math.Min(step - 1, 64 * 1024 / unitLength);
        var chunk = ArrayPool<byte>.Shared.Rent(chunkUnits * unitLength);
        try
        {
            // The password and salt are identical in every round. Write that
            // prefix once per slot, then update only the three-byte counter.
            for (int i = 0; i < chunkUnits; i++)
                seed.CopyTo(chunk.AsSpan(i * unitLength));
            for (int block = 0; block < 16; block++)
            {
                int firstRound = block * step;
                unit[seed.Length] = (byte)firstRound;
                unit[seed.Length + 1] = (byte)(firstRound >> 8);
                unit[seed.Length + 2] = (byte)(firstRound >> 16);
                sha.AppendData(unit);
                iv[block] = sha.GetCurrentHash()[19];
                for (int begin = 1; begin < step; begin += chunkUnits)
                {
                    int count = Math.Min(chunkUnits, step - begin);
                    for (int i = 0; i < count; i++)
                    {
                        int round = firstRound + begin + i;
                        int at = i * unitLength + seed.Length;
                        chunk[at] = (byte)round;
                        chunk[at + 1] = (byte)(round >> 8);
                        chunk[at + 2] = (byte)(round >> 16);
                    }
                    sha.AppendData(chunk.AsSpan(0, count * unitLength));
                }
            }
            var d = sha.GetHashAndReset();
            var key = new byte[16];
            for (int i = 0; i < 16; i++) key[i] = d[(i / 4) * 4 + 3 - i % 4];
            byte[][] result = [key, iv];
            StoreKey(cacheKey, result);
            return result;
        }
        finally
        {
            CryptographicOperations.ZeroMemory(seed);
            CryptographicOperations.ZeroMemory(unit);
            ArrayPool<byte>.Shared.Return(chunk, clearArray: true);
        }
    }

    // MARK: - Streams

    IReadStream PackedStream(Item it)
    {
        var parts = it.Segments.Select(s => (IReadStream)_sources[s.Volume].Stream(s.Offset, s.Size)).ToList();
        return parts.Count == 1 ? parts[0] : new ConcatReadStream(parts);
    }

    /// <summary>Packed data, decrypted when needed. Also returns the RAR5 checksum key.</summary>
    (IReadStream Stream, byte[]? HashKey) DataStream(Item it, string? password)
    {
        var raw = PackedStream(it);
        if (it.Encryption5 is Encryption5 enc)
        {
            if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
            var keys = Rar5Keys(password, enc.Salt, enc.KdfLog);
            if (enc.Check != null && !CheckMatches(enc.Check, keys[2])) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
            return (new AesCbcDecryptStream(raw, keys[0], enc.Iv), enc.TweakedChecksums ? keys[1] : null);
        }
        if (it.Encrypted4)
        {
            if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
            if (it.Salt4 == null) throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, "RAR 2.x encryption");
            var keys = Rar3Key(password, it.Salt4);
            return (new AesCbcDecryptStream(raw, keys[0], keys[1]), null);
        }
        return (raw, null);
    }

    static void CheckSupported(Item it)
    {
        if (it.Method < 0 || it.Method > 5) throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"RAR method {it.Method}");
        if (it.Method == 0) return;
        if (it.IsRar5)
        {
            if (it.Version > 1) throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"RAR5 algorithm version {it.Version}");
        }
        else if (it.Version < 29 || it.Version > 36)
        {
            throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"RAR {it.Version / 10}.{it.Version % 10} compression (only RAR 2.9 and later is supported)");
        }
    }

    /// <summary>First item of the solid run that <paramref name="index"/> belongs to.</summary>
    int ChainStart(int index)
    {
        int j = index;
        while (_items[j].Solid)
        {
            int prev = -1;
            for (int k = j - 1; k >= 0; k--) if (_items[k].IsLz) { prev = k; break; }
            if (prev < 0) break;
            j = prev;
        }
        return j;
    }

    (long Dictionary, long Total) UnpackerLimits(int chain)
    {
        var first = _items[chain];
        long total = 0;
        long dict = first.DictionarySize;
        for (int k = chain; k < _items.Count; k++)
        {
            var it = _items[k];
            if (!it.IsLz) continue;
            if (k != chain && !it.Solid) break;
            if (it.Size < 0) total = -1;
            else if (total >= 0) total += it.Size;
            dict = Math.Max(dict, it.DictionarySize);
        }
        return (dict, total);
    }

    RarUnpacker MakeUnpacker(int chain)
    {
        var first = _items[chain];
        var (dict, total) = UnpackerLimits(chain);
        if (first.IsRar5) return new Rar5Unpacker(dict, total, first.Version);
        return new Rar3Unpacker(dict, total);
    }

    static void Drain(RarUnpacker u)
    {
        var scratch = new byte[64 * 1024];
        while (u.Read(scratch) > 0) { }
    }

    /// <summary>Decoder positioned at the start of item <paramref name="index"/>, reusing the solid cache when possible.</summary>
    IReadStream LzStream(int index, string? password, IReadStream targetData)
    {
        int chain = ChainStart(index);
        RarUnpacker u;
        int from;
        if (_cachedUnpacker is RarUnpacker c && _cachedChain == chain && _cachedNext <= index && _cachedNext > chain && _cachedPassword == password)
        {
            u = c;
            from = _cachedNext;
            Drain(u);
        }
        else
        {
            u = MakeUnpacker(chain);
            from = chain;
        }
        _cachedUnpacker = null;
        for (int k = from; k <= index; k++)
        {
            var it = _items[k];
            if (!it.IsLz) continue;
            if (k != index && it.Continues) throw new ArchiveException(ArchiveErrorCode.MissingVolume);
            CheckSupported(it);
            // OpenEntry already prepared the target's decryption stream and checksum key.
            // Only earlier members of a solid run need another data stream here.
            var packed = k == index ? targetData : DataStream(it, password).Stream;
            if (k != chain) u.FinishFile();
            u.StartFile(packed, it.Size, k != chain);
            if (k != index) Drain(u);
        }
        _cachedUnpacker = u;
        _cachedChain = chain;
        _cachedNext = index + 1;
        _cachedPassword = password;
        return new RarUnpackerStream(u, () => _cachedUnpacker = null);
    }

    public IReadStream OpenEntry(ArchiveEntry entry, string? password)
    {
        var it = _items[entry.Index];
        if (it.IsDirectory || it.RedirectType != 0) return new MemoryReadStream([]);
        if (it.Continues) throw new ArchiveException(ArchiveErrorCode.MissingVolume, entry.Path);
        CheckSupported(it);
        var (data, hashKey) = DataStream(it, password);
        IReadStream decoded;
        if (it.Method == 0) decoded = new LimitedOutputStream(data, it.Size);
        else
        {
            try { decoded = LzStream(entry.Index, password, data); }
            catch (ArchiveException e) when (it.IsEncrypted && e.Code is ArchiveErrorCode.Corrupted or ArchiveErrorCode.Truncated or ArchiveErrorCode.CrcMismatch)
            {
                // RAR 4.x has no password verifier: garbage from a wrong key fails to decode.
                _cachedUnpacker = null;
                throw new ArchiveException(ArchiveErrorCode.WrongPassword);
            }
        }
        var checkedStream = new RarChecksumStream(decoded, it.Size, it.Crc, it.Blake2, hashKey);
        return it.IsEncrypted ? new PasswordErrorMapping(checkedStream, () => _cachedUnpacker = null) : checkedStream;
    }
    string? ReadComment(Item it)
    {
        if (it.IsEncrypted || it.Size < 0 || it.Size >= 1 << 20) return null;
        byte[] bytes;
        if (it.Method == 0) bytes = new LimitedOutputStream(PackedStream(it), it.Size).ReadAll();
        else
        {
            CheckSupported(it);
            RarUnpacker u = it.IsRar5 ? new Rar5Unpacker(it.DictionarySize, it.Size, it.Version) : new Rar3Unpacker(it.DictionarySize, it.Size);
            u.StartFile(PackedStream(it), it.Size, false);
            bytes = new RarUnpackerStream(u, () => { }).ReadAll();
        }
        int len = bytes.Length;
        while (len > 0 && bytes[len - 1] == 0) len--;
        if (len == 0) return null;
        var text = bytes.AsSpan(0, len);
        return TextDecoding.IsValidUtf8(text) ? Encoding.UTF8.GetString(text) : TextDecoding.Decode(text, CodePage == 0 ? 437 : CodePage);
    }
}

/// <summary>Output of one file from a (possibly shared) RAR decoder.</summary>
internal sealed class RarUnpackerStream : IReadStream
{
    readonly RarUnpacker _unpacker;
    readonly Action _onError;

    public RarUnpackerStream(RarUnpacker unpacker, Action onError)
    {
        _unpacker = unpacker;
        _onError = onError;
    }

    public int Read(Span<byte> buffer)
    {
        try { return _unpacker.Read(buffer); }
        catch
        {
            _onError();
            throw;
        }
    }
}

/// <summary>
/// Verifies size, CRC-32 and/or BLAKE2sp of an entry. With a checksum key (RAR5 encrypted
/// archives) the stored values are HMAC-SHA256 "tweaked" versions of the real ones.
/// </summary>
internal sealed class RarChecksumStream : IReadStream
{
    readonly IReadStream _base;
    readonly long _size;
    readonly uint? _expectedCrc;
    readonly byte[]? _expectedBlake2;
    readonly byte[]? _hashKey;
    Crc32 _crc;
    readonly Blake2sp? _blake;
    long _count;
    bool _verified;

    public RarChecksumStream(IReadStream b, long size, uint? crc, byte[]? blake2, byte[]? hashKey)
    {
        _base = b;
        _size = size;
        _expectedCrc = crc;
        _expectedBlake2 = blake2;
        _hashKey = hashKey;
        if (blake2 != null) _blake = new Blake2sp();
    }

    public int Read(Span<byte> buffer)
    {
        if (buffer.Length == 0) return 0;
        int n = _base.Read(buffer);
        if (n > 0)
        {
            var chunk = buffer[..n];
            if (_expectedCrc != null) _crc.Update(chunk);
            _blake?.Update(chunk);
            _count += n;
            return n;
        }
        if (_verified) return 0;
        _verified = true;
        if (_size >= 0 && _count != _size) throw new ArchiveException(ArchiveErrorCode.Corrupted, $"size mismatch (expected {_size}, got {_count})");
        if (_expectedCrc is uint e)
        {
            uint v = _crc.Value;
            if (_hashKey != null)
            {
                var d = HMACSHA256.HashData(_hashKey, BitConverter.GetBytes(v));
                v = 0;
                for (int i = 0; i < d.Length; i++) v ^= (uint)d[i] << ((i & 3) * 8);
            }
            if (v != e) throw new ArchiveException(ArchiveErrorCode.CrcMismatch);
        }
        if (_expectedBlake2 != null && _blake != null)
        {
            var digest = _blake.Finalize();
            if (_hashKey != null) digest = HMACSHA256.HashData(_hashKey, digest);
            if (!digest.AsSpan().SequenceEqual(_expectedBlake2)) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "BLAKE2sp");
        }
        return 0;
    }
}
