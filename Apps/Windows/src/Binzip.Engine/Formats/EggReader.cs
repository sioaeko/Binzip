// SPDX-License-Identifier: MIT
// BinzipEngine - EGG reader, implemented from ESTsoft's published "EGG Format Specification 1.0"
// and verified with independent sample archives. Read-only by design: the specification's
// license does not allow using it to build an EGG compressor.
//
// Supported: split volumes (.vol1.egg, .vol2.egg ...), solid archives, Store / Deflate /
// BZip2 / LZMA blocks, multi-block files, UTF-8 and locale (CP949/CP932) names, Windows and
// POSIX attributes, ZipCrypto, AES-128/256 and LEA-128/256 encryption, file and archive
// comments. Not supported: AZO compression (undocumented).

using System.Security.Cryptography;
using System.Text;

namespace Binzip.Engine;

public sealed class EggReader : IArchiveFormatReader
{
    static class Sig
    {
        public const uint Egg = 0x41474745;
        public const uint File = 0x0A8590E3;
        public const uint Block = 0x02B50C13;
        public const uint Encrypt = 0x08D1470F;
        public const uint Filename = 0x0A8591AC;
        public const uint Windows = 0x2C86950B;
        public const uint Posix = 0x1EE922E5;
        public const uint Comment = 0x04C63672;
        public const uint Split = 0x24F5A262;
        public const uint Solid = 0x24E5A060;
        public const uint Dummy = 0x07463307;
        public const uint Skip = 0xFFFF0000;
        public const uint GlobalEncrypt = 0x08D144A8;
        public const uint End = 0x08E28222;
    }

    sealed class Block
    {
        public byte Method;
        public long Size, CompressedSize;
        public uint Crc;
        public long DataOffset;
    }

    /// <param name="Method">0 ZipCrypto, 1 AES128, 2 AES256, 5 LEA128, 6 LEA256</param>
    sealed record Encryption(byte Method, byte[] Data);

    sealed class FileRecord
    {
        public uint Id;
        public long Length;
        public byte[] RawName = [];
        public bool NameIsUtf8 = true;
        public int Locale;
        public uint? ParentId;
        public byte? WindowsAttributes;
        public DateTime? MTime;
        public uint? PosixMode;
        public string? Comment;
        public Encryption? Encryption;
        public List<Block> Blocks = [];
    }

    readonly record struct Extra(uint Sig, byte Flags, byte[] Body, long Next);

    public string FormatName => "EGG";
    List<ArchiveEntry> _entries = [];
    public IReadOnlyList<ArchiveEntry> Entries => _entries;
    public string? Comment { get; private set; }
    public int CodePage { get; private set; }
    public bool IsSolid { get; private set; }
    readonly List<FileRecord> _files = [];
    readonly List<Block> _solidBlocks = [];
    readonly IRandomAccessSource _source;

    // solid decoding cache
    IReadStream? _solidStream;
    long _solidPos;

    public EggReader(IRandomAccessSource source, int codePage = 0)
    {
        _source = source;
        Parse();
        DecodeNames(codePage);
    }

    public static bool Probe(ReadOnlySpan<byte> head) => head.Length >= 4 && LE.U32(head, 0) == Sig.Egg;

    // MARK: volumes

    /// <summary>name.vol1.egg -> continuous source over vol1, vol2, ... (later volume headers removed).</summary>
    public static IRandomAccessSource VolumeSource(string path)
    {
        var paths = Volumes.Egg(path);
        if (paths.Count <= 1) return new FileSource(path);
        var parts = new List<IRandomAccessSource>();
        for (int n = 0; n < paths.Count; n++)
        {
            var f = new FileSource(paths[n]);
            if (n == 0) parts.Add(f);
            else parts.Add(new SubSource(f, HeaderEnd(f)));
        }
        return new MultiFileSource(parts);
    }

    /// <summary>Offset just after a volume's EGG header and its extra fields.</summary>
    static long HeaderEnd(IRandomAccessSource src)
    {
        var h = src.Bytes(0, 14);
        if (LE.U32(h, 0) != Sig.Egg) throw ArchiveException.Corrupt("EGG volume header");
        long pos = 14;
        while (true)
        {
            uint sig = LE.U32(src.Bytes(pos, 4), 0);
            if (sig == Sig.End) return pos + 4;
            pos = ReadExtra(src, pos).Next;
        }
    }

    /// <summary>Reads an extra field at <paramref name="pos"/>.</summary>
    static Extra ReadExtra(IRandomAccessSource src, long pos)
    {
        var h = src.Bytes(pos, 7);
        uint sig = LE.U32(h, 0);
        byte flags = h[4];
        long size, headerSize;
        if ((flags & 1) != 0)
        {
            size = LE.U32(src.Bytes(pos + 5, 4), 0);
            headerSize = 9;
        }
        else
        {
            size = LE.U16(h, 5);
            headerSize = 7;
        }
        // filename headers carry optional locale / parent id outside of "size"
        long extraPrefix = 0;
        if (sig == Sig.Filename)
        {
            if ((flags & 0x08) != 0) extraPrefix += 2;
            if ((flags & 0x10) != 0) extraPrefix += 4;
        }
        long bodyLen = size + extraPrefix;
        if (bodyLen < 0 || bodyLen >= 1 << 26) throw ArchiveException.Corrupt("EGG extra field size");
        var body = src.Bytes(pos + headerSize, (int)bodyLen);
        return new Extra(sig, flags, body, pos + headerSize + bodyLen);
    }

    // MARK: parsing

    void Parse()
    {
        var h = _source.Bytes(0, 14);
        if (LE.U32(h, 0) != Sig.Egg) throw new ArchiveException(ArchiveErrorCode.NotArchive);
        long pos = 14;
        // archive extra fields
        while (true)
        {
            uint sig = LE.U32(_source.Bytes(pos, 4), 0);
            if (sig == Sig.End) { pos += 4; break; }
            var f = ReadExtra(_source, pos);
            if (f.Sig == Sig.Solid) IsSolid = true;
            pos = f.Next;
        }

        FileRecord? current = null;
        void FinishFile()
        {
            if (current != null) _files.Add(current);
            current = null;
        }

        while (pos + 4 <= _source.Size)
        {
            uint sig = LE.U32(_source.Bytes(pos, 4), 0);
            switch (sig)
            {
                case Sig.File:
                    {
                        FinishFile();
                        var fh = _source.Bytes(pos, 16);
                        var rec = new FileRecord { Id = LE.U32(fh, 4), Length = (long)LE.U64(fh, 8) };
                        pos += 16;
                        while (true)
                        {
                            uint s = LE.U32(_source.Bytes(pos, 4), 0);
                            if (s == Sig.End) { pos += 4; break; }
                            var f = ReadExtra(_source, pos);
                            Apply(f, rec);
                            pos = f.Next;
                        }
                        current = rec;
                        break;
                    }
                case Sig.Block:
                    {
                        var b = _source.Bytes(pos, 18);
                        var blk = new Block { Method = b[4], Size = LE.U32(b, 6), CompressedSize = LE.U32(b, 10), Crc = LE.U32(b, 14) };
                        pos += 18;
                        while (true)
                        {
                            uint s = LE.U32(_source.Bytes(pos, 4), 0);
                            if (s == Sig.End) { pos += 4; break; }
                            pos = ReadExtra(_source, pos).Next;
                        }
                        blk.DataOffset = pos;
                        pos += blk.CompressedSize;
                        if (IsSolid) _solidBlocks.Add(blk);
                        else if (current != null) current.Blocks.Add(blk);
                        else if (_files.Count > 0) _files[^1].Blocks.Add(blk);
                        break;
                    }
                case Sig.End:
                    pos += 4;
                    // end of archive: optional trailing global comment, then another EOFARC
                    break;
                case Sig.Comment:
                    {
                        var f = ReadExtra(_source, pos);
                        Comment = TextDecoding.Decode(f.Body, (f.Flags & 0x08) != 0 ? 949 : 65001);
                        pos = f.Next;
                        break;
                    }
                case Sig.Dummy:
                case Sig.Skip:
                case Sig.Split:
                case Sig.GlobalEncrypt:
                    pos = ReadExtra(_source, pos).Next;
                    break;
                default:
                    if (_files.Count == 0 && current == null) throw ArchiveException.Corrupt($"EGG signature 0x{sig:X8}");
                    pos = _source.Size; // stop at unknown trailing data
                    break;
            }
        }
        FinishFile();
    }

    static void Apply(Extra f, FileRecord rec)
    {
        var c = new ByteCursor(f.Body);
        switch (f.Sig)
        {
            case Sig.Filename:
                if ((f.Flags & 0x04) != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, "encrypted EGG file names");
                if ((f.Flags & 0x08) != 0)
                {
                    rec.NameIsUtf8 = false;
                    rec.Locale = c.U16();
                }
                if ((f.Flags & 0x10) != 0) rec.ParentId = c.U32();
                rec.RawName = c.Take(c.Remaining);
                break;
            case Sig.Windows:
                rec.MTime = DosDateTime.FromFileTime(c.U64());
                rec.WindowsAttributes = c.U8();
                break;
            case Sig.Posix:
                {
                    rec.PosixMode = c.U32();
                    c.Skip(8);
                    ulong t = c.U64();
                    rec.MTime ??= DosDateTime.FromUnix((long)t);
                    break;
                }
            case Sig.Comment:
                rec.Comment = TextDecoding.Decode(f.Body, (f.Flags & 0x08) != 0 ? 949 : 65001);
                break;
            case Sig.Encrypt:
                {
                    byte method = c.U8();
                    rec.Encryption = new Encryption(method, c.Take(c.Remaining));
                    break;
                }
        }
    }

    void DecodeNames(int requested)
    {
        int cp = requested;
        if (cp == 0)
        {
            var legacy = _files.Where(f => !f.NameIsUtf8 && f.Locale == 0).Select(f => f.RawName);
            cp = TextDecoding.DetectCodePage(legacy, "ko");
        }
        CodePage = cp;
        // Relative paths may reference a parent directory record by id.
        string Decoded(FileRecord f)
        {
            if (f.NameIsUtf8) return Encoding.UTF8.GetString(f.RawName);
            int page = requested != 0 ? requested : (f.Locale != 0 ? f.Locale : (cp == 0 ? 949 : cp));
            return TextDecoding.Decode(f.RawName, page);
        }
        var nameById = new Dictionary<uint, string>();
        var byId = new Dictionary<uint, FileRecord>();
        foreach (var f in _files)
        {
            nameById[f.Id] = Decoded(f);
            byId.TryAdd(f.Id, f);
        }
        var list = new List<ArchiveEntry>(_files.Count);
        for (int i = 0; i < _files.Count; i++)
        {
            var f = _files[i];
            var name = Decoded(f);
            var parent = f.ParentId;
            int guardCount = 0;
            while (parent is uint p && nameById.TryGetValue(p, out var pn) && guardCount < 64)
            {
                name = pn + "/" + name;
                parent = byId.TryGetValue(p, out var pr) ? pr.ParentId : null;
                guardCount++;
            }
            byte attr = f.WindowsAttributes ?? 0;
            bool isDir = (attr & 0x80) != 0 || name.EndsWith('/') || name.EndsWith('\\');
            if (f.PosixMode is uint m && (m & 0xF000) == 0x4000) isDir = true;
            var e = new ArchiveEntry(i, ArchivePaths.Normalize(name), isDir, isDir ? 0 : f.Length,
                                     IsSolid ? -1 : f.Blocks.Sum(b => b.CompressedSize))
            {
                RawName = f.RawName,
                Modified = f.MTime,
                IsEncrypted = f.Encryption != null,
                Crc32 = f.Blocks.Count == 1 ? f.Blocks[0].Crc : null,
                Comment = f.Comment,
            };
            if (f.WindowsAttributes is byte wa) e.WindowsAttributes = (uint)(wa & 0x27);
            var first = IsSolid ? _solidBlocks.FirstOrDefault() : f.Blocks.FirstOrDefault();
            e.Method = first != null ? MethodName(first.Method) : (isDir ? "" : "Store");
            if (f.Encryption != null) e.Method += " " + EncryptionName(f.Encryption.Method);
            if (f.PosixMode is uint pm)
            {
                e.PosixPermissions = (ushort)(pm & 0xFFF);
                if ((pm & 0xF000) == 0xA000) e.IsSymlink = true;
            }
            list.Add(e);
        }
        _entries = list;
    }

    public void SetCodePage(int codePage) => DecodeNames(codePage);

    static readonly string[] Methods = ["Store", "Deflate", "BZip2", "AZO", "LZMA"];
    internal static string MethodName(byte m) => m < Methods.Length ? Methods[m] : $"Method {m}";

    internal static string EncryptionName(byte m) => m switch
    {
        0 => "ZipCrypto",
        1 => "AES-128",
        2 => "AES-256",
        5 => "LEA-128",
        6 => "LEA-256",
        _ => $"Encryption {m}",
    };

    // MARK: content

    static IReadStream Decoder(Block block, IReadStream input)
    {
        switch (block.Method)
        {
            case 0: return input;
            case 1: return new LimitedOutputStream(new InflateStream(input), block.Size);
            case 2: return new LimitedOutputStream(new BZip2DecodeStream(input), block.Size);
            case 4:
                {
                    var hdr = input.ReadExactly(4);
                    var props = input.ReadExactly(LE.U16(hdr, 2));
                    return new LzmaDecodeStream(input, props, block.Size);
                }
            case 3: throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, "AZO (proprietary EGG compression)");
            default: throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, $"EGG method {block.Method}");
        }
    }

    /// <summary>Stream of decrypted compressed bytes for a block.</summary>
    IReadStream BlockInput(Block block, IStreamCipher? cipher)
    {
        IReadStream raw = _source.Stream(block.DataOffset, block.CompressedSize);
        return cipher == null ? raw : new CipherReadStream(raw, cipher);
    }

    static IStreamCipher? CipherState(FileRecord rec, string? password)
    {
        var enc = rec.Encryption;
        if (enc == null) return null;
        if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
        switch (enc.Method)
        {
            case 0:
                {
                    if (enc.Data.Length < 16) throw ArchiveException.Corrupt("EGG ZipCrypto header");
                    var verify = enc.Data[..12];
                    uint crc = LE.U32(enc.Data, 12);
                    var candidates = new List<byte[]> { Encoding.UTF8.GetBytes(password) };
                    var k949 = TextDecoding.Encode(password, 949);
                    if (k949 != null && !k949.AsSpan().SequenceEqual(candidates[0])) candidates.Add(k949);
                    foreach (var bytes in candidates)
                    {
                        var keys = new ZipCryptoKeys(bytes);
                        byte last = 0;
                        foreach (var b in verify) last = keys.Decrypt(b);
                        if (last == (byte)(crc >> 24)) return new ZipCryptoCipher(keys);
                    }
                    throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                }
            case 1:
            case 2:
            case 5:
            case 6:
                {
                    // LEA uses the same framing as AES: salt, 2-byte verifier, CTR keystream, 10-byte tag.
                    int strength = enc.Method is 1 or 5 ? 1 : 3;
                    int saltLen = WinZipAes.SaltLength(strength);
                    if (enc.Data.Length < saltLen + 2) throw ArchiveException.Corrupt("EGG AES header");
                    var salt = enc.Data[..saltLen];
                    var verifier = enc.Data[saltLen..(saltLen + 2)];
                    var (key, _, check) = WinZipAes.DeriveKeys(Encoding.UTF8.GetBytes(password), salt, WinZipAes.KeyLength(strength));
                    if (!check.AsSpan().SequenceEqual(verifier)) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                    IBlockCipher128 bc = enc.Method is 1 or 2 ? new AesBlockCipher(key) : new Lea(key);
                    return new CtrCipher(new CtrLittleEndian(bc));
                }
            default:
                throw new ArchiveException(ArchiveErrorCode.UnsupportedEncryption, EncryptionName(enc.Method));
        }
    }

    public IReadStream OpenEntry(ArchiveEntry entry, string? password)
    {
        var rec = _files[entry.Index];
        if (entry.IsDirectory || rec.Length == 0) return new MemoryReadStream([]);

        if (IsSolid)
        {
            // Solid archives: one continuous stream; encryption (if any) uses the first file's header.
            long offset = 0;
            for (int i = 0; i < entry.Index; i++) offset += Math.Max(0, _files[i].Length);
            if (_solidStream == null || _solidPos > offset)
            {
                var cipher = CipherState(_files.FirstOrDefault(f => f.Encryption != null) ?? rec, password);
                var parts = new List<IReadStream>();
                foreach (var b in _solidBlocks)
                {
                    var input = BlockInput(b, cipher);
                    parts.Add(new LazyReadStream(() => new CrcCheckingStream(Decoder(b, input), b.Crc, b.Size)));
                }
                _solidStream = new ConcatReadStream(parts);
                _solidPos = 0;
            }
            var s = _solidStream;
            _solidPos += s.Skip(offset - _solidPos);
            if (_solidPos < offset) throw new ArchiveException(ArchiveErrorCode.Truncated);
            _solidPos += rec.Length;
            return new LimitedReadStream(s, rec.Length);
        }

        var c = CipherState(rec, password);
        var blocks = new List<IReadStream>();
        foreach (var b in rec.Blocks)
        {
            var input = BlockInput(b, c);
            blocks.Add(new LazyReadStream(() => new CrcCheckingStream(Decoder(b, input), b.Crc, b.Size)));
        }
        IReadStream stream = new LimitedOutputStream(new ConcatReadStream(blocks), rec.Length);
        return rec.Encryption != null ? new PasswordErrorMapping(stream, () => { }) : stream;
    }
}

/// <summary>Creates the wrapped stream on first read (decoders that read headers must wait for the cipher order).</summary>
internal sealed class LazyReadStream : IReadStream
{
    Func<IReadStream>? _factory;
    IReadStream? _stream;

    public LazyReadStream(Func<IReadStream> factory) => _factory = factory;

    public int Read(Span<byte> buffer)
    {
        if (_stream == null)
        {
            _stream = _factory!();
            _factory = null;
        }
        return _stream.Read(buffer);
    }
}

/// <summary>A running stream cipher shared by consecutive blocks of one entry.</summary>
internal interface IStreamCipher
{
    void Apply(Span<byte> data);
}

internal sealed class ZipCryptoCipher : IStreamCipher
{
    ZipCryptoKeys _keys;
    public ZipCryptoCipher(ZipCryptoKeys keys) => _keys = keys;
    public void Apply(Span<byte> data)
    {
        for (int i = 0; i < data.Length; i++) data[i] = _keys.Decrypt(data[i]);
    }
}

internal sealed class CtrCipher : IStreamCipher
{
    readonly CtrLittleEndian _ctr;
    public CtrCipher(CtrLittleEndian ctr) => _ctr = ctr;
    public void Apply(Span<byte> data) => _ctr.Apply(data);
}

/// <summary>Decrypts a stream with a running cipher state.</summary>
internal sealed class CipherReadStream : IReadStream
{
    readonly IReadStream _base;
    readonly IStreamCipher _cipher;

    public CipherReadStream(IReadStream b, IStreamCipher cipher)
    {
        _base = b;
        _cipher = cipher;
    }

    public int Read(Span<byte> buffer)
    {
        int n = _base.Read(buffer);
        if (n > 0) _cipher.Apply(buffer[..n]);
        return n;
    }
}
