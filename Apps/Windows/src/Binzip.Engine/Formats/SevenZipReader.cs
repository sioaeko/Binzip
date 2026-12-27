// SPDX-License-Identifier: MIT
// BinzipEngine - 7z reader written from the published 7z format description: encoded and
// encrypted headers, solid folders, coder graphs (LZMA, LZMA2, Deflate, Deflate64, BZip2,
// Copy, Delta, BCJ x86/ARM/ARM64, BCJ2, PPMd, AES-256) and per-file CRC verification.

namespace Binzip.Engine;

public sealed partial class SevenZipReader : IArchiveFormatReader
{
    internal static readonly byte[] AesId = [0x06, 0xF1, 0x07, 0x01];

    sealed class Coder
    {
        public byte[] Id = [];
        public int NumIn = 1, NumOut = 1;
        public byte[] Props = [];
    }

    sealed class Folder
    {
        public List<Coder> Coders = [];
        public List<(int InIndex, int OutIndex)> BindPairs = [];
        public List<int> PackedStreams = [];   // folder in-stream index for each packed stream
        public long[] UnpackSizes = [];        // per out stream
        public uint? Crc;
        public int FirstPackStream;
        public int NumUnpackStreams = 1;

        public int TotalIn => Coders.Sum(c => c.NumIn);
        public int TotalOut => Coders.Sum(c => c.NumOut);

        /// <summary>The out stream that is not bound to any coder input = folder output.</summary>
        public int MainOutStream
        {
            get
            {
                for (int o = 0; o < TotalOut; o++)
                    if (!BindPairs.Any(b => b.OutIndex == o)) return o;
                return 0;
            }
        }

        public long UnpackSize => UnpackSizes.Length == 0 ? 0 : UnpackSizes[MainOutStream];
        public bool IsEncrypted => Coders.Any(c => c.Id.AsSpan().SequenceEqual(AesId));
    }

    sealed class StreamsInfo
    {
        public long PackPos;
        public long[] PackSizes = [];
        public List<Folder> Folders = [];
        public List<long> SubStreamSizes = [];
        public List<uint?> SubStreamCrcs = [];
    }

    sealed class FileRecord
    {
        public string Name = "";
        public bool HasStream = true;
        public bool IsDir;
        public bool IsAnti;
        public DateTime? MTime;
        public uint? Attributes;
        public int Folder = -1;
        public long Size;
        public uint? Crc;
    }

    public string FormatName => "7Z";
    List<ArchiveEntry> _entries = [];
    public IReadOnlyList<ArchiveEntry> Entries => _entries;
    public bool HeaderEncrypted { get; private set; }
    internal bool EncryptedHeaderHasCrc { get; private set; } = true;
    FileRecord[] _files = [];
    StreamsInfo _streams = new();
    readonly IRandomAccessSource _source;
    long[] _packStreamOffsets = [];
    int[] _folderFirstFile = [];
    readonly Dictionary<(int Power, string Salt), byte[]> _keyCache = [];
    string? _keyCachePassword;

    // sequential decoding cache
    int _cachedFolder = -1;
    IReadStream? _cachedStream;
    int _cachedNextFile;
    string? _cachedPassword;

    public SevenZipReader(IRandomAccessSource source, string? password = null)
        : this(source, parseHeader: true, password)
    {
    }

    SevenZipReader(IRandomAccessSource source, bool parseHeader, string? password = null)
    {
        _source = source;
        if (parseHeader) Parse(password);
    }

    public static bool Probe(ReadOnlySpan<byte> head)
        => head.Length >= 6 && head[0] == 0x37 && head[1] == 0x7A && head[2] == 0xBC && head[3] == 0xAF && head[4] == 0x27 && head[5] == 0x1C;

    public bool IsSolid => _streams.Folders.Any(f => f.NumUnpackStreams > 1);
    public bool IsEncrypted => HeaderEncrypted || _streams.Folders.Any(f => f.IsEncrypted);

    // MARK: header parsing

    void Parse(string? password)
    {
        var sig = _source.Bytes(0, 32);
        if (!Probe(sig)) throw new ArchiveException(ArchiveErrorCode.NotArchive);
        if (Crc32.Checksum(sig.AsSpan(12, 20)) != LE.U32(sig, 8)) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "7z start header");
        long nextOffset = (long)LE.U64(sig, 12);
        long nextSize = (long)LE.U64(sig, 20);
        uint nextCrc = LE.U32(sig, 28);
        if (nextSize == 0) return; // empty archive
        if (nextOffset < 0 || nextSize <= 0 || 32 + nextOffset + nextSize > _source.Size || nextSize > int.MaxValue)
            throw new ArchiveException(ArchiveErrorCode.Truncated, "7z header is beyond the end of the file (missing volumes?)");
        var header = _source.Bytes(32 + nextOffset, (int)nextSize);
        if (Crc32.Checksum(header) != nextCrc) throw new ArchiveException(ArchiveErrorCode.CrcMismatch, "7z header");

        var c = new ByteCursor(header);
        byte id = c.U8();
        while (id == 0x17)
        { // encoded header
            var info = ReadStreamsInfo(c);
            var folder = info.Folders.FirstOrDefault() ?? throw ArchiveException.Corrupt("7z encoded header");
            if (folder.IsEncrypted)
            {
                HeaderEncrypted = true;
                EncryptedHeaderHasCrc &= folder.Crc != null;
                if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
            }
            var offsets = new long[info.PackSizes.Length];
            long pos = 32 + info.PackPos;
            for (int i = 0; i < offsets.Length; i++) { offsets[i] = pos; pos += info.PackSizes[i]; }
            try
            {
                var stream = DecoderStream(folder, offsets, info.PackSizes, password);
                header = stream.ReadExactly((int)folder.UnpackSize);
            }
            catch (ArchiveException e) when (HeaderEncrypted && e.Code != ArchiveErrorCode.PasswordRequired)
            {
                throw new ArchiveException(ArchiveErrorCode.WrongPassword);
            }
            if (folder.Crc is uint crc && Crc32.Checksum(header) != crc)
                throw HeaderEncrypted ? new ArchiveException(ArchiveErrorCode.WrongPassword) : new ArchiveException(ArchiveErrorCode.CrcMismatch, "7z encoded header");
            c = new ByteCursor(header);
            id = c.U8();
        }
        if (id != 0x01) throw ArchiveException.Corrupt($"7z header id {id}");
        ReadHeader(c);
        BuildEntries();
    }

    static ulong Number(ByteCursor c)
    {
        byte first = c.U8();
        byte mask = 0x80;
        ulong value = 0;
        for (int i = 0; i < 8; i++)
        {
            if ((first & mask) == 0)
            {
                ulong high = (ulong)(first & (mask - 1));
                value |= high << (8 * i);
                return value;
            }
            value |= (ulong)c.U8() << (8 * i);
            mask >>= 1;
        }
        return value;
    }

    static int Num(ByteCursor c)
    {
        ulong v = Number(c);
        if (v >= int.MaxValue) throw ArchiveException.Corrupt("7z number too large");
        return (int)v;
    }

    static bool[] BitVector(ByteCursor c, int count)
    {
        var out_ = new bool[count];
        byte b = 0;
        byte mask = 0;
        for (int i = 0; i < count; i++)
        {
            if (mask == 0) { b = c.U8(); mask = 0x80; }
            out_[i] = (b & mask) != 0;
            mask >>= 1;
        }
        return out_;
    }

    static bool[] DefinedVector(ByteCursor c, int count)
    {
        byte all = c.U8();
        return all != 0 ? Enumerable.Repeat(true, count).ToArray() : BitVector(c, count);
    }

    static uint?[] Digests(ByteCursor c, int count)
    {
        var defined = DefinedVector(c, count);
        var out_ = new uint?[count];
        for (int i = 0; i < count; i++) out_[i] = defined[i] ? c.U32() : null;
        return out_;
    }

    static void SkipUntilEnd(ByteCursor c)
    {
        while (true)
        {
            ulong id = Number(c);
            if (id == 0) return;
            c.Skip(Num(c));
        }
    }

    StreamsInfo ReadStreamsInfo(ByteCursor c)
    {
        var info = new StreamsInfo();
        while (true)
        {
            ulong id = Number(c);
            switch (id)
            {
                case 0x00:
                    return info;
                case 0x06: // pack info
                    {
                        info.PackPos = (long)Number(c);
                        int n = Num(c);
                        while (true)
                        {
                            ulong pid = Number(c);
                            if (pid == 0) break;
                            if (pid == 0x09)
                            {
                                info.PackSizes = new long[n];
                                for (int i = 0; i < n; i++) info.PackSizes[i] = (long)Number(c);
                            }
                            else if (pid == 0x0A) Digests(c, n);
                            else c.Skip(Num(c));
                        }
                        break;
                    }
                case 0x07: // unpack info
                    {
                        if (Number(c) != 0x0B) throw ArchiveException.Corrupt("7z folder id");
                        int n = Num(c);
                        if (c.U8() != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedFormat, "7z external folders");
                        int packIndex = 0;
                        for (int i = 0; i < n; i++)
                        {
                            var f = ReadFolder(c);
                            f.FirstPackStream = packIndex;
                            packIndex += f.PackedStreams.Count;
                            info.Folders.Add(f);
                        }
                        if (Number(c) != 0x0C) throw ArchiveException.Corrupt("7z unpack sizes");
                        foreach (var f in info.Folders)
                        {
                            f.UnpackSizes = new long[f.TotalOut];
                            for (int k = 0; k < f.UnpackSizes.Length; k++) f.UnpackSizes[k] = (long)Number(c);
                        }
                        while (true)
                        {
                            ulong pid = Number(c);
                            if (pid == 0) break;
                            if (pid == 0x0A)
                            {
                                var d = Digests(c, info.Folders.Count);
                                for (int i = 0; i < info.Folders.Count; i++) info.Folders[i].Crc = d[i];
                            }
                            else c.Skip(Num(c));
                        }
                        break;
                    }
                case 0x08: // substreams info
                    {
                        ulong pid = Number(c);
                        if (pid == 0x0D)
                        {
                            foreach (var f in info.Folders) f.NumUnpackStreams = Num(c);
                            pid = Number(c);
                        }
                        var sizes = new List<long>();
                        foreach (var f in info.Folders)
                        {
                            if (f.NumUnpackStreams == 0) continue;
                            long sum = 0;
                            if (pid == 0x09)
                            {
                                for (int k = 1; k < Math.Max(1, f.NumUnpackStreams); k++)
                                {
                                    long s = (long)Number(c);
                                    sizes.Add(s);
                                    sum += s;
                                }
                            }
                            if (pid == 0x09 || f.NumUnpackStreams == 1) sizes.Add(f.UnpackSize - sum);
                        }
                        if (pid == 0x09) pid = Number(c);
                        // CRCs for streams whose CRC is not already known from the folder
                        int unknown = 0;
                        foreach (var f in info.Folders)
                            if (!(f.NumUnpackStreams == 1 && f.Crc != null)) unknown += f.NumUnpackStreams;
                        uint?[] digests = [];
                        while (pid != 0)
                        {
                            if (pid == 0x0A) digests = Digests(c, unknown);
                            else c.Skip(Num(c));
                            pid = Number(c);
                        }
                        var crcs = new List<uint?>();
                        int di = 0;
                        foreach (var f in info.Folders)
                        {
                            if (f.NumUnpackStreams == 1 && f.Crc != null) crcs.Add(f.Crc);
                            else
                            {
                                for (int k = 0; k < f.NumUnpackStreams; k++)
                                {
                                    crcs.Add(di < digests.Length ? digests[di] : null);
                                    di++;
                                }
                            }
                        }
                        info.SubStreamSizes = sizes;
                        info.SubStreamCrcs = crcs;
                        break;
                    }
                default:
                    c.Skip(Num(c));
                    break;
            }
        }
    }

    static Folder ReadFolder(ByteCursor c)
    {
        var f = new Folder();
        int numCoders = Num(c);
        if (numCoders <= 0 || numCoders > 64) throw ArchiveException.Corrupt("7z coder count");
        for (int i = 0; i < numCoders; i++)
        {
            byte flag = c.U8();
            var coder = new Coder { Id = c.Take(flag & 0x0F) };
            if ((flag & 0x10) != 0)
            {
                coder.NumIn = Num(c);
                coder.NumOut = Num(c);
            }
            if ((flag & 0x20) != 0) coder.Props = c.Take(Num(c));
            if ((flag & 0x80) != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedFormat, "7z alternative coder methods");
            f.Coders.Add(coder);
        }
        for (int i = 0; i < f.TotalOut - 1; i++) f.BindPairs.Add((Num(c), Num(c)));
        int numPacked = f.TotalIn - f.BindPairs.Count;
        if (numPacked == 1)
        {
            for (int i = 0; i < f.TotalIn; i++)
            {
                if (!f.BindPairs.Any(b => b.InIndex == i))
                {
                    f.PackedStreams = [i];
                    break;
                }
            }
        }
        else
        {
            for (int i = 0; i < numPacked; i++) f.PackedStreams.Add(Num(c));
        }
        return f;
    }

    void ReadHeader(ByteCursor c)
    {
        ulong id = Number(c);
        if (id == 0x02) { SkipUntilEnd(c); id = Number(c); }
        if (id == 0x03) { ReadStreamsInfo(c); id = Number(c); }
        if (id == 0x04)
        {
            _streams = ReadStreamsInfo(c);
            id = Number(c);
        }
        long pos = 32 + _streams.PackPos;
        _packStreamOffsets = new long[_streams.PackSizes.Length];
        for (int i = 0; i < _packStreamOffsets.Length; i++) { _packStreamOffsets[i] = pos; pos += _streams.PackSizes[i]; }

        if (id == 0x05)
        {
            int numFiles = Num(c);
            _files = new FileRecord[numFiles];
            for (int i = 0; i < numFiles; i++) _files[i] = new FileRecord();
            var emptyStream = new bool[numFiles];
            bool[] emptyFile = [];
            bool[] anti = [];
            while (true)
            {
                ulong pid = Number(c);
                if (pid == 0) break;
                int size = Num(c);
                var p = new ByteCursor(c.Take(size));
                switch (pid)
                {
                    case 0x0E: emptyStream = BitVector(p, numFiles); break;
                    case 0x0F: emptyFile = BitVector(p, emptyStream.Count(x => x)); break;
                    case 0x10: anti = BitVector(p, emptyStream.Count(x => x)); break;
                    case 0x11:
                        {
                            if (p.U8() != 0) throw new ArchiveException(ArchiveErrorCode.UnsupportedFormat, "7z external names");
                            int i = 0;
                            var units = new System.Text.StringBuilder();
                            while (p.Remaining >= 2 && i < numFiles)
                            {
                                ushort u = p.U16();
                                if (u == 0)
                                {
                                    _files[i].Name = units.ToString();
                                    units.Clear();
                                    i++;
                                }
                                else units.Append((char)u);
                            }
                            break;
                        }
                    case 0x14:
                        {
                            var defined = DefinedVector(p, numFiles);
                            if (p.U8() != 0) break;
                            for (int i = 0; i < numFiles; i++)
                                if (defined[i]) _files[i].MTime = DosDateTime.FromFileTime(p.U64());
                            break;
                        }
                    case 0x15:
                        {
                            var defined = DefinedVector(p, numFiles);
                            if (p.U8() != 0) break;
                            for (int i = 0; i < numFiles; i++)
                                if (defined[i]) _files[i].Attributes = p.U32();
                            break;
                        }
                }
            }
            int emptyIndex = 0;
            for (int i = 0; i < numFiles; i++)
            {
                _files[i].HasStream = !emptyStream[i];
                if (emptyStream[i])
                {
                    bool isEmptyFile = emptyIndex < emptyFile.Length && emptyFile[emptyIndex];
                    _files[i].IsDir = !isEmptyFile;
                    _files[i].IsAnti = emptyIndex < anti.Length && anti[emptyIndex];
                    emptyIndex++;
                }
                if (_files[i].Attributes is uint a && (a & 0x10) != 0) _files[i].IsDir = true;
            }
        }

        // map streams to files
        int folderIndex = 0, streamInFolder = 0, subIndex = 0;
        _folderFirstFile = Enumerable.Repeat(-1, _streams.Folders.Count).ToArray();
        for (int i = 0; i < _files.Length; i++)
        {
            if (!_files[i].HasStream) continue;
            while (folderIndex < _streams.Folders.Count && _streams.Folders[folderIndex].NumUnpackStreams == 0) folderIndex++;
            if (folderIndex >= _streams.Folders.Count) throw ArchiveException.Corrupt("7z: more files than streams");
            if (streamInFolder == 0) _folderFirstFile[folderIndex] = i;
            _files[i].Folder = folderIndex;
            _files[i].Size = subIndex < _streams.SubStreamSizes.Count ? _streams.SubStreamSizes[subIndex] : _streams.Folders[folderIndex].UnpackSize;
            _files[i].Crc = subIndex < _streams.SubStreamCrcs.Count ? _streams.SubStreamCrcs[subIndex] : _streams.Folders[folderIndex].Crc;
            subIndex++;
            streamInFolder++;
            if (streamInFolder >= _streams.Folders[folderIndex].NumUnpackStreams)
            {
                folderIndex++;
                streamInFolder = 0;
            }
        }
    }

    void BuildEntries()
    {
        var list = new List<ArchiveEntry>();
        for (int i = 0; i < _files.Length; i++)
        {
            var f = _files[i];
            if (f.IsAnti) continue;
            var e = new ArchiveEntry(i, ArchivePaths.Normalize(f.Name), f.IsDir, f.IsDir ? 0 : f.Size, -1)
            {
                Modified = f.MTime,
                Crc32 = f.Crc,
            };
            if (f.Folder >= 0)
            {
                var folder = _streams.Folders[f.Folder];
                e.IsEncrypted = folder.IsEncrypted;
                e.Method = string.Join(" + ", Enumerable.Reverse(folder.Coders).Select(cd => CoderName(cd.Id)));
                if (folder.NumUnpackStreams == 1)
                {
                    long acc = 0;
                    for (int k = 0; k < folder.PackedStreams.Count; k++)
                    {
                        int idx = folder.FirstPackStream + k;
                        acc += idx < _streams.PackSizes.Length ? _streams.PackSizes[idx] : 0;
                    }
                    e.CompressedSize = acc;
                }
            }
            if (f.Attributes is uint a)
            {
                if ((a & 0x8000) != 0)
                {
                    var mode = (ushort)(a >> 16);
                    e.PosixPermissions = (ushort)(mode & 0xFFF);
                    if ((mode & 0xF000) == 0xA000) e.IsSymlink = true;
                }
                else e.WindowsAttributes = a & 0xFFFF;
            }
            list.Add(e);
        }
        _entries = list;
    }

    internal static string CoderName(byte[] id) => Convert.ToHexString(id) switch
    {
        "00" => "Copy",
        "03" => "Delta",
        "21" => "LZMA2",
        "030101" => "LZMA",
        "03030103" => "BCJ",
        "0303011B" => "BCJ2",
        "03030501" => "ARM",
        "0A" => "ARM64",
        "040108" => "Deflate",
        "040109" => "Deflate64",
        "040202" => "BZip2",
        "030401" => "PPMd",
        "06F10701" => "AES-256",
        var hex => hex,
    };

    // MARK: decoding

    (byte[] Key, byte[] Iv) AesKey(byte[] props, string password)
    {
        if (props.Length == 0) throw ArchiveException.Corrupt("7z AES properties");
        byte b0 = props[0];
        int power = b0 & 0x3F;
        byte[] salt = [], iv = [];
        if ((b0 & 0xC0) != 0)
        {
            if (props.Length < 2) throw ArchiveException.Corrupt("7z AES properties");
            byte b1 = props[1];
            int saltSize = ((b0 >> 7) & 1) + (b1 >> 4);
            int ivSize = ((b0 >> 6) & 1) + (b1 & 0x0F);
            if (props.Length < 2 + saltSize + ivSize) throw ArchiveException.Corrupt("7z AES properties");
            salt = props[2..(2 + saltSize)];
            iv = props[(2 + saltSize)..(2 + saltSize + ivSize)];
        }
        if (!string.Equals(_keyCachePassword, password, StringComparison.Ordinal))
        {
            _keyCache.Clear();
            _keyCachePassword = password;
        }
        var cacheKey = (power, Convert.ToHexString(salt));
        if (_keyCache.TryGetValue(cacheKey, out var k)) return (k, iv);
        var key = SevenZipAes.DeriveKey(password, salt, power);
        if (_keyCache.Count >= 8) _keyCache.Clear();
        _keyCache[cacheKey] = key;
        return (key, iv);
    }

    /// <summary>Builds the decoding stream graph for a folder and returns its main output.</summary>
    IReadStream DecoderStream(Folder folder, long[] packOffsets, long[] packSizes, string? password)
    {
        var inStart = new List<int>();
        var outStart = new List<int>();
        int ai = 0, ao = 0;
        foreach (var cd in folder.Coders) { inStart.Add(ai); outStart.Add(ao); ai += cd.NumIn; ao += cd.NumOut; }

        int CoderForOut(int o)
        {
            int idx = 0;
            for (int k = 0; k < outStart.Count; k++) if (outStart[k] <= o) idx = k;
            return idx;
        }

        IReadStream StreamForIn(int inIndex, int depth)
        {
            foreach (var bp in folder.BindPairs)
                if (bp.InIndex == inIndex) return StreamForOut(bp.OutIndex, depth + 1);
            int k = folder.PackedStreams.IndexOf(inIndex);
            if (k < 0 || k >= packOffsets.Length) throw ArchiveException.Corrupt("7z packed stream mapping");
            return _source.Stream(packOffsets[k], packSizes[k]);
        }

        IReadStream StreamForOut(int o, int depth)
        {
            if (depth >= 32) throw ArchiveException.Corrupt("7z coder graph loop");
            int ci = CoderForOut(o);
            var coder = folder.Coders[ci];
            var inputs = new IReadStream[coder.NumIn];
            for (int i = 0; i < coder.NumIn; i++) inputs[i] = StreamForIn(inStart[ci] + i, depth);
            long outSize = o < folder.UnpackSizes.Length ? folder.UnpackSizes[o] : -1;
            return MakeCoder(coder, inputs, outSize, password);
        }

        return StreamForOut(folder.MainOutStream, 0);
    }

    IReadStream MakeCoder(Coder coder, IReadStream[] inputs, long outSize, string? password)
    {
        var input = inputs[0];
        switch (Convert.ToHexString(coder.Id))
        {
            case "00": return input;
            case "21":
                if (coder.Props.Length == 0) throw ArchiveException.Corrupt("LZMA2 props");
                return new LimitedOutputStream(new Lzma2DecodeStream(input, Lzma2DecodeStream.DictionarySize(coder.Props[0])), outSize);
            case "030101": return new LzmaDecodeStream(input, coder.Props, outSize);
            case "040108": return new LimitedOutputStream(new InflateStream(input), outSize);
            case "040109": return new LimitedOutputStream(new InflateStream(input, true), outSize);
            case "040202": return new LimitedOutputStream(new BZip2DecodeStream(input), outSize);
            case "030401": return new Ppmd7DecodeStream(input, coder.Props, outSize);
            case "03": return new DeltaDecodeStream(input, (coder.Props.Length > 0 ? coder.Props[0] : 0) + 1);
            case "03030103": return new BcjX86DecodeStream(input);
            case "03030501": return new BcjArmDecodeStream(input);
            case "0A": return new BcjArm64DecodeStream(input);
            case "0303011B":
                if (inputs.Length != 4) throw ArchiveException.Corrupt("BCJ2 inputs");
                return new Bcj2DecodeStream(inputs[0], inputs[1], inputs[2], inputs[3], outSize);
            case "06F10701":
                {
                    if (password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);
                    var (key, iv) = AesKey(coder.Props, password);
                    return new AesCbcDecryptStream(input, key, iv);
                }
            default:
                throw new ArchiveException(ArchiveErrorCode.UnsupportedMethod, CoderName(coder.Id));
        }
    }

    IReadStream FolderStream(int index, string? password)
    {
        var f = _streams.Folders[index];
        var offsets = new long[f.PackedStreams.Count];
        var sizes = new long[f.PackedStreams.Count];
        for (int k = 0; k < f.PackedStreams.Count; k++)
        {
            int idx = f.FirstPackStream + k;
            if (idx >= _packStreamOffsets.Length) throw ArchiveException.Corrupt("7z pack stream index");
            offsets[k] = _packStreamOffsets[idx];
            sizes[k] = _streams.PackSizes[idx];
        }
        return DecoderStream(f, offsets, sizes, password);
    }

    public IReadStream OpenEntry(ArchiveEntry entry, string? password)
    {
        var f = _files[entry.Index];
        if (!f.HasStream || f.IsDir) return new MemoryReadStream([]);
        bool encrypted = _streams.Folders[f.Folder].IsEncrypted;
        if (encrypted && password == null) throw new ArchiveException(ArchiveErrorCode.PasswordRequired);

        // Reuse the folder decoder if we are moving forward inside the same folder.
        if (_cachedFolder != f.Folder || _cachedNextFile > entry.Index || _cachedPassword != password || _cachedStream == null)
        {
            _cachedStream = FolderStream(f.Folder, password);
            _cachedFolder = f.Folder;
            _cachedNextFile = _folderFirstFile[f.Folder];
            _cachedPassword = password;
        }
        var s = _cachedStream;
        // skip preceding files of this folder
        while (_cachedNextFile < entry.Index)
        {
            var prev = _files[_cachedNextFile];
            if (prev.HasStream && prev.Folder == f.Folder)
            {
                try
                {
                    if (s.Skip(prev.Size) < prev.Size) throw new ArchiveException(ArchiveErrorCode.Truncated);
                }
                catch (ArchiveException)
                {
                    _cachedStream = null;
                    if (encrypted) throw new ArchiveException(ArchiveErrorCode.WrongPassword);
                    throw;
                }
            }
            _cachedNextFile++;
        }
        _cachedNextFile = entry.Index + 1;
        var limited = new LimitedReadStream(s, f.Size);
        var checkedStream = new CrcCheckingStream(limited, f.Crc, f.Size);
        return encrypted ? new PasswordErrorMapping(checkedStream, () => _cachedStream = null) : checkedStream;
    }
}

/// <summary>Converts decoding failures of encrypted data into WrongPassword (AES-CBC has no verifier).</summary>
internal sealed class PasswordErrorMapping : IReadStream
{
    readonly IReadStream _base;
    readonly Action _onError;

    public PasswordErrorMapping(IReadStream b, Action onError)
    {
        _base = b;
        _onError = onError;
    }

    public int Read(Span<byte> buffer)
    {
        try { return _base.Read(buffer); }
        catch (ArchiveException e)
        {
            _onError();
            if (e.Code is ArchiveErrorCode.Corrupted or ArchiveErrorCode.CrcMismatch or ArchiveErrorCode.Truncated)
                throw new ArchiveException(ArchiveErrorCode.WrongPassword);
            throw;
        }
    }
}
