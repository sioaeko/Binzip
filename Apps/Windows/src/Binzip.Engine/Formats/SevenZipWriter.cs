// SPDX-License-Identifier: MIT
// BinzipEngine - 7z writer written from the published 7z format description: LZMA2 (or Copy)
// folders, solid or one folder per file, per-file CRCs, mtimes, Windows attributes,
// empty files and folders, AES-256 encryption and encrypted headers.

using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace Binzip.Engine;

public sealed class SevenZipWriteOptions
{
    /// <summary>0 = store (Copy coder).</summary>
    public int Level { get; set; } = 6;
    public bool Solid { get; set; } = true;
    public string? Password { get; set; }
    /// <summary>Also encrypts the file list (names, sizes, times). Needs a password.</summary>
    public bool EncryptHeaders { get; set; }
    public long SplitSize { get; set; }
    /// <summary>Total input size, when known: small inputs then get a smaller dictionary.</summary>
    public long ExpectedSize { get; set; } = -1;
}

/// <summary>7z AES-256 key derivation: SHA-256 over 2^power rounds of salt + UTF-16LE password + round counter.</summary>
internal static class SevenZipAes
{
    public static readonly byte[] MethodId = [0x06, 0xF1, 0x07, 0x01];
    public const int CyclesPower = 19;

    public static byte[] DeriveKey(string password, byte[] salt, int power)
    {
        if (power == 0x3F)
        {
            var pw = Encoding.Unicode.GetBytes(password);
            var key = new byte[32];
            var all = salt.Concat(pw).Take(32).ToArray();
            all.CopyTo(key, 0);
            return key;
        }
        // Bound repeated password data to 64 KiB (or one unit for very long
        // passwords) to limit temporary storage during key derivation.
        using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        int passwordLength = Encoding.Unicode.GetByteCount(password);
        int counterAt = salt.Length + passwordLength;
        int unitLen = counterAt + 8;
        ulong rounds = 1UL << power;
        int batch = (int)Math.Min(rounds, (ulong)Math.Max(1, Math.Min(4096, 65536 / unitLen)));
        int bufferLength = unitLen * batch;
        var buffer = System.Buffers.ArrayPool<byte>.Shared.Rent(bufferLength);
        try
        {
            salt.CopyTo(buffer, 0);
            Encoding.Unicode.GetBytes(password.AsSpan(), buffer.AsSpan(salt.Length, passwordLength));
            for (int r = 1; r < batch; r++)
                buffer.AsSpan(0, counterAt).CopyTo(buffer.AsSpan(r * unitLen, counterAt));
            ulong i = 0;
            while (i < rounds)
            {
                int n = (int)Math.Min((ulong)batch, rounds - i);
                for (int r = 0; r < n; r++)
                    BinaryPrimitives.WriteUInt64LittleEndian(
                        buffer.AsSpan(r * unitLen + counterAt, 8), i + (ulong)r);
                sha.AppendData(buffer, 0, n * unitLen);
                i += (ulong)n;
            }
            return sha.GetHashAndReset();
        }
        finally
        {
            CryptographicOperations.ZeroMemory(buffer.AsSpan(0, bufferLength));
            System.Buffers.ArrayPool<byte>.Shared.Return(buffer);
        }
    }

    /// <summary>Coder properties: cycles power, then a 16 byte IV (no salt).</summary>
    public static byte[] Properties(byte[] iv) => [(byte)(0x40 | CyclesPower), (byte)(iv.Length - 1), .. iv];
}

public sealed class SevenZipWriter
{
    sealed record FileRecord(string Name, bool HasStream, bool IsDir, DateTime MTime, uint Attributes);

    sealed class FolderRecord
    {
        public long PackSize;
        public long UnpackSize;
        public long CoderSize;           // LZMA2 output = AES input, when encrypted
        public byte? Lzma2Property;      // null = Copy
        public byte[]? AesProperties;
        public List<long> Sizes = [];
        public List<uint> Crcs = [];
    }

    /// <summary>An open folder: data -> [LZMA2] -> [AES] -> archive.</summary>
    sealed class OpenFolder
    {
        readonly CountingWriteStream _packCounter;
        readonly CountingWriteStream _coderCounter;
        readonly AesCbcEncryptStream? _aes;
        readonly Lzma2EncodeStream? _lzma;
        public readonly IWriteStream Input;
        public readonly FolderRecord Record = new();

        public OpenFolder(IWriteStream output, int level, long expectedSize, byte[]? key)
        {
            _packCounter = new CountingWriteStream(output);
            IWriteStream encrypted = _packCounter;
            if (key != null)
            {
                var iv = RandomNumberGenerator.GetBytes(16);
                _aes = new AesCbcEncryptStream(_packCounter, key, iv);
                encrypted = _aes;
                Record.AesProperties = SevenZipAes.Properties(iv);
            }
            _coderCounter = new CountingWriteStream(encrypted);
            if (level > 0)
            {
                var o = new LzmaEncoderOptions(level);
                o.Fit(expectedSize);
                _lzma = new Lzma2EncodeStream(_coderCounter, o);
                Input = _lzma;
                Record.Lzma2Property = _lzma.DictionaryProperty;
            }
            else Input = _coderCounter;
        }

        public FolderRecord Close()
        {
            _lzma?.Finish();
            _lzma?.Dispose();
            _aes?.Finish();
            Record.PackSize = _packCounter.Count;
            Record.CoderSize = _coderCounter.Count;
            return Record;
        }

        public void Abort() => _lzma?.Dispose();
    }

    readonly SevenZipWriteOptions _options;
    readonly VolumeWriter _out;
    readonly byte[]? _key;
    readonly List<FileRecord> _files = [];
    readonly HashSet<string> _names = [];
    readonly List<FolderRecord> _folders = [];
    OpenFolder? _current;
    bool _finished;

    public SevenZipWriter(string path, SevenZipWriteOptions? options = null)
    {
        _options = options ?? new SevenZipWriteOptions();
        _key = string.IsNullOrEmpty(_options.Password) ? null : SevenZipAes.DeriveKey(_options.Password, [], SevenZipAes.CyclesPower);
        _out = new VolumeWriter(path, _options.SplitSize, VolumeNaming.Numbered);
        _out.Write(new byte[32]); // signature header, patched in Finish()
    }

    public IReadOnlyList<string> VolumePaths => _out.VolumePaths;

    public void Abort()
    {
        _current?.Abort();
        _out.Abort();
    }

    // MARK: adding entries

    public void AddDirectory(string path, DateTime modified, uint attributes = 0x10)
    {
        var p = ArchivePaths.Normalize(path);
        if (p.Length == 0 || !_names.Add(p)) return;
        _files.Add(new FileRecord(p, false, true, modified, attributes | 0x10));
    }

    public void AddSymlink(string path, string target, DateTime modified)
    {
        var data = Encoding.UTF8.GetBytes(target);
        Add(path, data.Length, modified, 0x20, () => new MemoryReadStream(data), null);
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
        Add(path, info.Length, info.LastWriteTime, attrs == 0 ? 0x20 : attrs, () => SourceStream.OpenFile(filePath), progress);
    }

    /// <summary>Adds data from a re-openable stream (used when rewriting archives).</summary>
    public void AddStream(string path, long size, DateTime modified, Func<IReadStream> open, Action<int>? progress = null, uint attributes = 0x20)
        => Add(path, size, modified, attributes, open, progress);

    void Add(string path, long size, DateTime modified, uint attributes, Func<IReadStream> open, Action<int>? progress)
    {
        var p = ArchivePaths.Normalize(path);
        if (p.Length == 0 || !_names.Add(p)) return;
        if (size == 0)
        {
            _files.Add(new FileRecord(p, false, false, modified, attributes));
            return;
        }
        var folder = _current;
        if (folder == null)
        {
            long expected = _options.Solid && _options.ExpectedSize >= 0 ? Math.Max(_options.ExpectedSize, size) : size;
            folder = new OpenFolder(_out, _options.Level, expected, _key);
            _current = folder;
        }
        var crc = new Crc32();
        long count = 0;
        var stream = open();
        try
        {
            var chunk = new byte[256 * 1024];
            while (true)
            {
                int n = stream.Read(chunk);
                if (n == 0) break;
                var piece = chunk.AsSpan(0, n);
                crc.Update(piece);
                folder.Input.Write(piece);
                count += n;
                progress?.Invoke(n);
            }
        }
        finally { (stream as IDisposable)?.Dispose(); }
        bool hasStream = count > 0; // the file may have shrunk to nothing while we read it
        if (hasStream)
        {
            folder.Record.Sizes.Add(count);
            folder.Record.Crcs.Add(crc.Value);
            folder.Record.UnpackSize += count;
        }
        _files.Add(new FileRecord(p, hasStream, false, modified, attributes));
        if (!_options.Solid) CloseFolder();
    }

    void CloseFolder()
    {
        var c = _current;
        if (c == null) return;
        _current = null;
        // Kept even without streams (a file shrank to nothing): its packed bytes are already written.
        _folders.Add(c.Close());
    }

    // MARK: header

    static void Number(ulong v, ByteBuilder h)
    {
        int n = 0;
        while (n < 8 && v >= 1UL << (7 * (n + 1))) n++;
        if (n == 8) h.Add(0xFF);
        else h.Add((byte)((byte)(0xFF00 >> n) | (byte)(v >> (8 * n))));
        for (int i = 0; i < n; i++) h.Add((byte)(v >> (8 * i)));
    }

    static void Number(long v, ByteBuilder h) => Number((ulong)v, h);

    static byte[] BitVector(IReadOnlyList<bool> bits)
    {
        var out_ = new byte[(bits.Count + 7) / 8];
        for (int i = 0; i < bits.Count; i++) if (bits[i]) out_[i / 8] |= (byte)(0x80 >> (i % 8));
        return out_;
    }

    static void FolderBytes(FolderRecord f, ByteBuilder h)
    {
        var coders = new List<byte[]>();
        if (f.Lzma2Property is byte p) coders.Add([0x21, 0x21, 0x01, p]);   // LZMA2, 1 property byte
        else coders.Add([0x01, 0x00]);                                       // Copy
        if (f.AesProperties is byte[] a)
        {
            var c = new ByteBuilder();
            c.Add(0x24);
            c.Add(SevenZipAes.MethodId);
            Number(a.Length, c);
            c.Add(a);
            coders.Add(c.ToArray());
        }
        Number(coders.Count, h);
        foreach (var c in coders) h.Add(c);
        if (coders.Count == 2)
        {
            // coder 0 (decompressor) reads what coder 1 (decryptor) produces
            Number(0, h);
            Number(1, h);
        }
    }

    /// <summary>PackInfo + UnpackInfo (+ SubStreamsInfo for file data).</summary>
    static ByteBuilder StreamsInfo(List<FolderRecord> folders, long packPos, bool subStreams, uint? folderCrc = null)
    {
        var h = new ByteBuilder();
        h.Add(0x06);
        Number(packPos, h);
        Number(folders.Count, h);
        h.Add(0x09);
        foreach (var f in folders) Number(f.PackSize, h);
        h.Add(0x00);

        h.Add([0x07, 0x0B]);
        Number(folders.Count, h);
        h.Add(0x00);
        foreach (var f in folders) FolderBytes(f, h);
        h.Add(0x0C);
        foreach (var f in folders)
        {
            Number(f.UnpackSize, h);
            if (f.AesProperties != null) Number(f.CoderSize, h);
        }
        if (folderCrc is uint crc)
        {
            h.Add([0x0A, 0x01]);
            h.LE32(crc);
        }
        h.Add(0x00);

        if (subStreams)
        {
            h.Add(0x08);
            if (folders.Any(f => f.Sizes.Count != 1))
            {
                h.Add(0x0D);
                foreach (var f in folders) Number(f.Sizes.Count, h);
                h.Add(0x09);
                foreach (var f in folders)
                    for (int i = 0; i < f.Sizes.Count - 1; i++) Number(f.Sizes[i], h);
            }
            h.Add([0x0A, 0x01]);
            foreach (var f in folders) foreach (var c in f.Crcs) h.LE32(c);
            h.Add(0x00);
        }
        h.Add(0x00);
        return h;
    }

    ByteBuilder FilesInfo()
    {
        var h = new ByteBuilder();
        h.Add(0x05);
        Number(_files.Count, h);
        void Property(byte id, ReadOnlySpan<byte> body)
        {
            h.Add(id);
            Number(body.Length, h);
            h.Add(body);
        }
        var empty = _files.Select(f => !f.HasStream).ToList();
        if (empty.Contains(true))
        {
            Property(0x0E, BitVector(empty));
            var emptyFiles = _files.Where(f => !f.HasStream).Select(f => !f.IsDir).ToList();
            if (emptyFiles.Contains(true)) Property(0x0F, BitVector(emptyFiles));
        }
        var names = new ByteBuilder();
        names.Add(0x00);
        foreach (var f in _files)
        {
            names.Add(Encoding.Unicode.GetBytes(f.Name.Normalize(NormalizationForm.FormC)));
            names.LE16(0);
        }
        Property(0x11, names.Span);
        var times = new ByteBuilder();
        times.Add([0x01, 0x00]);
        foreach (var f in _files) times.LE64(DosDateTime.ToFileTime(f.MTime));
        Property(0x14, times.Span);
        var attrs = new ByteBuilder();
        attrs.Add([0x01, 0x00]);
        foreach (var f in _files) attrs.LE32(f.Attributes);
        Property(0x15, attrs.Span);
        h.Add(0x00);
        return h;
    }

    /// <summary>Writes the header and the signature header and closes the output.</summary>
    public IReadOnlyList<string> Finish()
    {
        if (_finished) return _out.VolumePaths;
        CloseFolder();
        long dataSize = _folders.Sum(f => f.PackSize);

        var header = new ByteBuilder();
        header.Add(0x01);
        if (_folders.Count > 0)
        {
            header.Add(0x04);
            header.Add(StreamsInfo(_folders, 0, true).Span);
        }
        if (_files.Count > 0) header.Add(FilesInfo().Span);
        header.Add(0x00);

        if (_options.EncryptHeaders && _key != null)
        {
            // Compress and encrypt the header like file data; the stored header only says where it is.
            var f = new OpenFolder(_out, Math.Max(1, _options.Level), header.Count, _key);
            f.Input.Write(header.Span);
            var rec = f.Close();
            rec.UnpackSize = header.Count;
            uint crc = Crc32.Checksum(header.Span);
            var enc = new ByteBuilder();
            enc.Add(0x17);
            enc.Add(StreamsInfo([rec], dataSize, false, crc).Span);
            header = enc;
        }

        long nextOffset = _out.TotalWritten - 32;
        _out.Write(header.Span);
        var start = new ByteBuilder();
        start.LE64((ulong)nextOffset);
        start.LE64((ulong)header.Count);
        start.LE32(Crc32.Checksum(header.Span));
        var sig = new ByteBuilder();
        sig.Add([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04]);
        sig.LE32(Crc32.Checksum(start.Span));
        sig.Add(start.Span);
        _out.Patch(0, 0, sig.Span);
        _finished = true;
        return _out.Finish();
    }
}
