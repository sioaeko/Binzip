// SPDX-License-Identifier: MIT
// BinzipEngine - format detection, volume discovery and the opened-archive facade.

using System.Globalization;
using System.Text.RegularExpressions;

namespace Binzip.Engine;

/// <summary>Single compressed stream (.gz / .bz2 / .xz / .lzma) exposed as an archive with one entry.</summary>
internal sealed class SingleStreamReader : IArchiveFormatReader
{
    public string FormatName { get; }
    public IReadOnlyList<ArchiveEntry> Entries { get; }
    readonly Func<IReadStream> _opener;

    public SingleStreamReader(string formatName, string name, DateTime? modified, long size, Func<IReadStream> opener)
    {
        FormatName = formatName;
        _opener = opener;
        Entries = [new ArchiveEntry(0, ArchivePaths.Normalize(name), false, size, -1) { Modified = modified, Method = formatName }];
    }

    public IReadStream OpenEntry(ArchiveEntry entry, string? password) => _opener();
    public bool IsSolid => true;
}

public sealed class Archive : IDisposable
{
    public string Path { get; }
    public IArchiveFormatReader Reader { get; }
    public IReadOnlyList<string> Volumes { get; }
    /// <summary>Last password that worked (reused for further entries and operations).</summary>
    public string? Password { get; set; }
    readonly List<IDisposable> _owned;

    public IReadOnlyList<ArchiveEntry> Entries => Reader.Entries;
    public string FormatName => Reader.FormatName;
    public bool IsEncrypted => Reader.IsEncrypted;
    public bool IsSolid => Reader.IsSolid;
    public string? Comment => Reader.Comment;
    public int CodePage => Reader.CodePage;

    /// <summary>Formats Binzip can rewrite (add / delete / rename).</summary>
    public bool CanModify => Volumes.Count == 1 && FormatName is "ZIP" or "TAR" or "TAR.gz";

    public long TotalSize => Entries.Sum(e => Math.Max(0, e.Size));

    public long ArchiveFileSize
    {
        get
        {
            long total = 0;
            foreach (var v in Volumes)
            {
                try { total += new FileInfo(v).Length; } catch { }
            }
            return total;
        }
    }

    Archive(string path, IArchiveFormatReader reader, IReadOnlyList<string> volumes, string? password, List<IDisposable> owned)
    {
        Path = path;
        Reader = reader;
        Volumes = volumes;
        Password = password;
        _owned = owned;
    }

    public void SetCodePage(int cp) => Reader.SetCodePage(cp);

    public void Dispose()
    {
        foreach (var d in _owned)
        {
            try { d.Dispose(); } catch { }
        }
        _owned.Clear();
    }

    // MARK: opening

    /// <summary>Opens an archive. <paramref name="passwordProvider"/> is consulted when headers are encrypted (7z, RAR).</summary>
    /// <summary>
    /// Opens an archive. When headers are encrypted (7z, RAR) the <paramref name="savedPasswords"/>
    /// are tried first, then <paramref name="passwordProvider"/> is consulted.
    /// </summary>
    public static Archive Open(string path, int codePage = 0, string? password = null, PasswordProvider? passwordProvider = null,
        IReadOnlyList<string>? savedPasswords = null)
    {
        var pw = password;
        int attempt = 0;
        using var saved = (savedPasswords ?? []).GetEnumerator();
        while (true)
        {
            try
            {
                return OpenOnce(path, codePage, pw);
            }
            catch (ArchiveException e) when (e.Code is ArchiveErrorCode.PasswordRequired or ArchiveErrorCode.WrongPassword)
            {
                if (saved.MoveNext()) { pw = saved.Current; continue; }
                var next = passwordProvider?.Invoke(null, attempt);
                if (next == null) throw;
                pw = next;
                attempt++;
            }
        }
    }

    static Archive OpenOnce(string inputPath, int codePage, string? password)
    {
        var path = Engine.Volumes.PrimaryVolume(System.IO.Path.GetFullPath(inputPath));
        var name = System.IO.Path.GetFileName(path).ToLowerInvariant();
        if (!File.Exists(path)) throw new ArchiveException(ArchiveErrorCode.Io, $"file not found: {path}");
        var owned = new List<IDisposable>();
        T Own<T>(T d) where T : IDisposable { owned.Add(d); return d; }

        try
        {
            byte[] firstBytes;
            using (var probe = new FileSource(path)) firstBytes = probe.BytesUpTo(0, 8);

            // ALZ / EGG volumes have their own layout.
            if (name.EndsWith(".alz") || AlzReader.Probe(firstBytes))
            {
                var src = AlzReader.VolumeSource(path);
                if (src is IDisposable d) owned.Add(d);
                return new Archive(path, new AlzReader(src, codePage), Engine.Volumes.Alz(path), password, owned);
            }
            if (name.EndsWith(".egg"))
            {
                var src = EggReader.VolumeSource(path);
                if (src is IDisposable d) owned.Add(d);
                return new Archive(path, new EggReader(src, codePage), Engine.Volumes.Egg(path), password, owned);
            }

            // RAR volumes (.part1.rar ... / .rar .r00 ...) are separate archives, not a byte split.
            if (RarReader.Probe(firstBytes))
            {
                var parts = Engine.Volumes.Rar(path);
                var sources = parts.Select(p => (IRandomAccessSource)Own(new FileSource(p))).ToList();
                var reader = new RarReader(sources, password, codePage);
                return new Archive(path, reader, parts, password, owned);
            }

            // Split zip (.z01 ... .zip)
            var zipParts = Engine.Volumes.ZipSpanned(path);
            if (zipParts.Count > 1)
            {
                var files = zipParts.Select(p => Own(new FileSource(p))).ToList();
                var src = new MultiFileSource(files);
                var reader = new ZipReader(src, files.Select(f => f.Size).ToList(), codePage);
                return new Archive(path, reader, zipParts, password, owned);
            }

            // Numbered split (.001 ...) -> one continuous source
            var numbered = Engine.Volumes.Numbered(path);
            IRandomAccessSource source;
            if (numbered.Count > 1) source = Own(new MultiFileSource(numbered.Select(p => (IRandomAccessSource)new FileSource(p)).ToList()));
            else source = Own(new FileSource(path));
            IReadOnlyList<string> volumes = numbered.Count > 1 ? numbered : [path];
            var head = source.BytesUpTo(0, 1024);

            if (SevenZipReader.Probe(head))
                return new Archive(path, new SevenZipReader(source, password), volumes, password, owned);
            if (ZipReader.Probe(head))
                return new Archive(path, new ZipReader(source, null, codePage), volumes, password, owned);
            if (AlzReader.Probe(head))
                return new Archive(path, new AlzReader(source, codePage), volumes, password, owned);
            if (EggReader.Probe(head))
                return new Archive(path, new EggReader(source, codePage), volumes, password, owned);
            if (CompressedStream(head, source, path, codePage) is IArchiveFormatReader cs)
                return new Archive(path, cs, volumes, password, owned);
            if (head.Length >= 512 && TarReader.Probe(head.AsSpan(0, 512)))
            {
                var reader = new TarReader(source, null, () => source.Stream(0), codePage);
                return new Archive(path, reader, volumes, password, owned);
            }
            // Self-extracting executables: look for an embedded ZIP, 7z or RAR.
            if (head.Length >= 2 && head[0] == 0x4D && head[1] == 0x5A)
            {
                try { return new Archive(path, new ZipReader(source, null, codePage), volumes, password, owned); }
                catch (ArchiveException) { }
                if (FindSignature(source, [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) is long off7)
                    return new Archive(path, new SevenZipReader(new SubSource(source, off7), password), volumes, password, owned);
                if (FindSignature(source, [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) is long offR)
                    return new Archive(path, new RarReader([new SubSource(source, offR)], password, codePage), volumes, password, owned);
            }
            throw new ArchiveException(ArchiveErrorCode.NotArchive);
        }
        catch
        {
            foreach (var d in owned)
            {
                try { d.Dispose(); } catch { }
            }
            throw;
        }
    }

    static long? FindSignature(IRandomAccessSource src, byte[] signature)
    {
        int limit = (int)Math.Min(src.Size, 8 << 20);
        var data = src.Bytes(0, limit);
        int i = data.AsSpan().IndexOf(signature);
        return i >= 0 ? i : null;
    }

    static IArchiveFormatReader? CompressedStream(byte[] head, IRandomAccessSource source, string path, int codePage)
    {
        Func<IReadStream, IReadStream>? make;
        string kind;
        var ext = System.IO.Path.GetExtension(path).TrimStart('.').ToLowerInvariant();
        if (GzipDecodeStream.Probe(head)) { make = s => new GzipDecodeStream(s); kind = "gz"; }
        else if (head.Length >= 4 && head[0] == 0x42 && head[1] == 0x5A && head[2] == 0x68 && head[3] >= 0x31 && head[3] <= 0x39)
        { make = s => new BZip2DecodeStream(s); kind = "bz2"; }
        else if (XzDecodeStream.Probe(head)) { make = s => new XzDecodeStream(s); kind = "xz"; }
        else if (ext == "lzma" && head.Length >= 13 && head[0] < 225) { make = LzmaAlone.Open; kind = "lzma"; }
        else return null;

        IReadStream Opener() => make(source.Stream(0));
        // tar inside?
        byte[] first;
        try { first = Opener().ReadUpTo(512); }
        catch (ArchiveException) { first = []; }
        if (first.Length == 512 && TarReader.Probe(first))
            return new TarReader(source, kind, Opener, codePage);
        var name = PathSafety.ArchiveBaseName(path);
        DateTime? modified = null;
        if (kind == "gz")
        {
            try
            {
                var g = new GzipDecodeStream(source.Stream(0));
                if (!string.IsNullOrEmpty(g.OriginalName)) name = g.OriginalName;
                modified = g.Modified;
            }
            catch (ArchiveException) { }
        }
        if (ext is "tgz" or "tbz" or "tbz2" or "txz") name += ".tar";
        long size = -1;
        if (kind == "gz" && source.Size >= 18)
        {
            // ISIZE (mod 2^32) is a good hint for single member files below 4 GB
            var t = source.Bytes(source.Size - 4, 4);
            size = LE.U32(t, 0);
        }
        if (modified == null)
        {
            try { modified = File.GetLastWriteTime(path); } catch { }
        }
        return new SingleStreamReader(kind.ToUpperInvariant(), name, modified, size, Opener);
    }
}

/// <summary>Multi-volume naming conventions.</summary>
public static class Volumes
{
    static bool Exists(string p) => File.Exists(p);

    static string Dir(string path) => System.IO.Path.GetDirectoryName(path) ?? "";

    static readonly Regex NumberedRx = new(@"\.(\d{3,})$");
    static readonly Regex ZipRx = new(@"\.z\d\d$", RegexOptions.IgnoreCase);
    static readonly Regex AlzRx = new(@"\.a\d\d$", RegexOptions.IgnoreCase);
    static readonly Regex EggRx = new(@"\.vol(\d+)\.egg$", RegexOptions.IgnoreCase);
    static readonly Regex RarPartRx = new(@"\.part(\d+)\.rar$", RegexOptions.IgnoreCase);
    static readonly Regex RarOldRx = new(@"\.[r-z]\d\d$", RegexOptions.IgnoreCase);

    /// <summary>For a later volume (.002, .z01, .part2.rar, .vol2.egg, .a00) returns the volume to open.</summary>
    public static string PrimaryVolume(string path)
    {
        var name = System.IO.Path.GetFileName(path);
        var dir = Dir(path);
        var m = NumberedRx.Match(name);
        if (m.Success && m.Groups[1].Value != "001")
        {
            int digits = m.Groups[1].Value.Length;
            var first = System.IO.Path.Combine(dir, name[..m.Index] + "." + new string('0', digits - 1) + "1");
            if (Exists(first)) return first;
        }
        m = ZipRx.Match(name);
        if (m.Success)
        {
            var zip = System.IO.Path.Combine(dir, name[..m.Index] + ".zip");
            if (Exists(zip)) return zip;
        }
        m = AlzRx.Match(name);
        if (m.Success)
        {
            var alz = System.IO.Path.Combine(dir, name[..m.Index] + ".alz");
            if (Exists(alz)) return alz;
        }
        m = EggRx.Match(name);
        if (m.Success)
        {
            var first = System.IO.Path.Combine(dir, name[..m.Index] + ".vol1.egg");
            if (Exists(first)) return first;
        }
        m = RarPartRx.Match(name);
        if (m.Success)
        {
            int digits = m.Groups[1].Value.Length;
            var ext = name[^4..];
            var first = System.IO.Path.Combine(dir, name[..m.Index] + ".part" + new string('0', digits - 1) + "1" + ext);
            if (Exists(first)) return first;
        }
        m = RarOldRx.Match(name);
        if (m.Success)
        {
            bool upper = char.IsUpper(name[m.Index + 1]);
            var first = System.IO.Path.Combine(dir, name[..m.Index] + (upper ? ".RAR" : ".rar"));
            if (Exists(first)) return first;
        }
        return path;
    }

    /// <summary>RAR volumes: name.part1.rar, name.part2.rar, ... or name.rar, name.r00, ..., name.r99, name.s00, ...</summary>
    public static IReadOnlyList<string> Rar(string path)
    {
        var name = System.IO.Path.GetFileName(path);
        var dir = Dir(path);
        var m = RarPartRx.Match(name);
        if (m.Success)
        {
            int digits = m.Groups[1].Value.Length;
            var bse = name[..m.Index];
            var ext = name[^4..];
            var out_ = new List<string>();
            int n = int.TryParse(m.Groups[1].Value, out var v) ? v : 1;
            while (true)
            {
                var u = System.IO.Path.Combine(dir, bse + ".part" + n.ToString(CultureInfo.InvariantCulture).PadLeft(digits, '0') + ext);
                if (!Exists(u)) break;
                out_.Add(u);
                n++;
            }
            return out_.Count == 0 ? [path] : out_;
        }
        var e = System.IO.Path.GetExtension(path);
        if (!e.Equals(".rar", StringComparison.OrdinalIgnoreCase)) return [path];
        bool upper = e == ".RAR";
        var stem = System.IO.Path.Combine(dir, System.IO.Path.GetFileNameWithoutExtension(path));
        var list = new List<string> { path };
        for (int i = 0; i < 900; i++)
        {
            char letter = (char)((upper ? 'R' : 'r') + i / 100);
            var u = $"{stem}.{letter}{i % 100:00}";
            if (!Exists(u)) break;
            list.Add(u);
        }
        return list;
    }

    /// <summary>name.001, name.002, ...</summary>
    public static IReadOnlyList<string> Numbered(string path)
    {
        var name = System.IO.Path.GetFileName(path);
        var m = NumberedRx.Match(name);
        if (!m.Success) return [path];
        var bse = name[..m.Index];
        int width = m.Groups[1].Value.Length;
        var dir = Dir(path);
        var out_ = new List<string>();
        for (int i = 1; ; i++)
        {
            var u = System.IO.Path.Combine(dir, bse + "." + i.ToString(CultureInfo.InvariantCulture).PadLeft(width, '0'));
            if (!Exists(u)) break;
            out_.Add(u);
        }
        return out_.Count == 0 ? [path] : out_;
    }

    /// <summary>name.z01, name.z02, ..., name.zip</summary>
    public static IReadOnlyList<string> ZipSpanned(string path)
    {
        if (!System.IO.Path.GetExtension(path).Equals(".zip", StringComparison.OrdinalIgnoreCase)) return [path];
        var stem = System.IO.Path.Combine(Dir(path), System.IO.Path.GetFileNameWithoutExtension(path));
        var parts = new List<string>();
        for (int i = 1; ; i++)
        {
            var u = $"{stem}.z{i:00}";
            if (!Exists(u)) break;
            parts.Add(u);
        }
        if (parts.Count == 0) return [path];
        parts.Add(path);
        return parts;
    }

    public static IReadOnlyList<string> Alz(string path)
    {
        var stem = System.IO.Path.Combine(Dir(path), System.IO.Path.GetFileNameWithoutExtension(path));
        var out_ = new List<string> { path };
        for (int i = 0; Exists($"{stem}.a{i:00}"); i++) out_.Add($"{stem}.a{i:00}");
        return out_;
    }

    public static IReadOnlyList<string> Egg(string path)
    {
        var name = System.IO.Path.GetFileName(path);
        var m = EggRx.Match(name);
        if (!m.Success) return [path];
        var bse = name[..m.Index];
        var dir = Dir(path);
        var out_ = new List<string>();
        for (int n = 1; Exists(System.IO.Path.Combine(dir, $"{bse}.vol{n}.egg")); n++)
            out_.Add(System.IO.Path.Combine(dir, $"{bse}.vol{n}.egg"));
        return out_.Count == 0 ? [path] : out_;
    }

    /// <summary>True for volumes that should not be shown/opened on their own.</summary>
    public static bool IsSecondaryVolume(string path)
    {
        var n = System.IO.Path.GetFileName(path).ToLowerInvariant();
        var m = NumberedRx.Match(n);
        if (m.Success) return int.TryParse(m.Groups[1].Value, out var v) && v > 1;
        if (Regex.IsMatch(n, @"\.(z\d\d|a\d\d|r\d\d)$")) return true;
        m = EggRx.Match(n);
        if (m.Success) return m.Groups[1].Value != "1";
        m = RarPartRx.Match(n);
        if (m.Success) return int.TryParse(m.Groups[1].Value, out var v) && v > 1;
        return false;
    }
}

/// <summary>File extensions Binzip opens (for file associations and open dialogs).</summary>
public static class SupportedFormats
{
    public static readonly string[] Readable = ["zip", "zipx", "jar", "apk", "ipa", "epub", "7z", "alz", "egg", "tar", "tgz", "tbz", "tbz2",
                                                "txz", "gz", "bz2", "xz", "lzma", "rar", "001"];
    public static readonly string[] Writable = ["zip", "7z", "tar", "tgz", "tbz", "txz", "gz", "bz2", "xz"];
}
