// SPDX-License-Identifier: MIT
// BinzipEngine - format independent archive model.

using System.Text;

namespace Binzip.Engine;

public sealed class ArchiveEntry
{
    public int Index { get; set; }
    /// <summary>'/' separated, no leading or trailing '/'.</summary>
    public string Path { get; set; }
    /// <summary>Undecoded name bytes, when the format stores legacy encodings.</summary>
    public byte[]? RawName { get; set; }
    public bool IsDirectory { get; set; }
    public bool IsSymlink { get; set; }
    public string? LinkTarget { get; set; }
    /// <summary>Uncompressed size (-1 = unknown).</summary>
    public long Size { get; set; }
    /// <summary>Compressed size (-1 = unknown).</summary>
    public long CompressedSize { get; set; }
    public DateTime? Modified { get; set; }
    public uint? Crc32 { get; set; }
    public bool IsEncrypted { get; set; }
    public string Method { get; set; } = "";
    public ushort? PosixPermissions { get; set; }
    public uint? WindowsAttributes { get; set; }
    public string? Comment { get; set; }

    public ArchiveEntry(int index, string path, bool isDirectory, long size, long compressedSize)
    {
        Index = index;
        Path = path;
        IsDirectory = isDirectory;
        Size = size;
        CompressedSize = compressedSize;
    }

    public string Name
    {
        get
        {
            int i = Path.LastIndexOf('/');
            return i >= 0 ? Path[(i + 1)..] : Path;
        }
    }

    public ArchiveEntry Clone() => (ArchiveEntry)MemberwiseClone();

    public override string ToString() => Path;
}

/// <summary>Supplies passwords on demand. <paramref name="attempt"/> starts at 0; return null to give up.</summary>
public delegate string? PasswordProvider(ArchiveEntry? entry, int attempt);

/// <summary>A container format that can list entries and stream their content.</summary>
public interface IArchiveFormatReader
{
    string FormatName { get; }
    IReadOnlyList<ArchiveEntry> Entries { get; }
    bool IsSolid => false;
    bool IsEncrypted => Entries.Any(e => e.IsEncrypted);
    string? Comment => null;
    /// <summary>Code page used for legacy names (0 = names are Unicode).</summary>
    int CodePage => 0;

    /// <summary>
    /// Returns a stream producing the entry's decoded content. Content is verified (CRC / MAC)
    /// when the stream reaches its end. Throws PasswordRequired or WrongPassword when
    /// <paramref name="password"/> is null or wrong.
    /// </summary>
    IReadStream OpenEntry(ArchiveEntry entry, string? password);

    /// <summary>Re-decodes legacy names with another code page (0 = automatic).</summary>
    void SetCodePage(int codePage) { }
}

public static class ArchivePaths
{
    /// <summary>
    /// Normalises an archive member name: '/' separators, no drive, no leading '/', no "." parts.
    /// ".." parts are preserved so the extractor can reject them.
    /// </summary>
    public static string Normalize(string raw)
    {
        // Common case: an already-normalised archive name. Keep the existing
        // string and avoid allocating arrays and substrings for every entry.
        if (raw.Length > 0 && raw[0] != '/' && raw[^1] != '/' && !raw.Contains('\\')
            && !(raw.Length > 1 && raw[1] == ':' && char.IsLetter(raw[0]))
            && !raw.Contains("//", StringComparison.Ordinal) && raw != "."
            && !raw.StartsWith("./", StringComparison.Ordinal) && !raw.EndsWith("/.", StringComparison.Ordinal)
            && !raw.Contains("/./", StringComparison.Ordinal))
        {
            try { return raw.Normalize(NormalizationForm.FormC); }
            catch (ArgumentException) { return raw; }
        }
        var s = raw.Replace('\\', '/');
        if (s.Length >= 2 && char.IsLetter(s[0]) && s[1] == ':') s = s[2..];
        var parts = s.Split('/', StringSplitOptions.RemoveEmptyEntries).Where(p => p != ".");
        var joined = string.Join('/', parts);
        try { return joined.Normalize(NormalizationForm.FormC); }
        catch (ArgumentException) { return joined; }
    }
}

/// <summary>Index normalised selections once. Lookup visits each component at most
/// once, independent of the number of selected directories.</summary>
internal sealed class ArchivePathSet
{
    sealed class Node
    {
        public Dictionary<string, Node>? Children;
        public bool Selected;
    }

    readonly Node _root = new();
    public bool IsEmpty => _root.Children == null;

    public ArchivePathSet(IEnumerable<string> paths)
    {
        foreach (string path in paths)
        {
            Node node = _root;
            foreach (string part in path.Split('/'))
            {
                node.Children ??= new(StringComparer.Ordinal);
                if (!node.Children.TryGetValue(part, out Node? child))
                    node.Children[part] = child = new();
                node = child;
                if (node.Selected) break;
            }
            node.Selected = true;
            node.Children = null; // A selected ancestor already covers all descendants.
        }
    }

    public bool Contains(string path, bool includeExact)
    {
        Node node = _root;
        for (int start = 0; node.Children != null;)
        {
            int end = path.IndexOf('/', start);
            if (end < 0 && !includeExact) return false;
            string part = end < 0 ? path[start..] : path[start..end];
            if (!node.Children.TryGetValue(part, out Node? child)) return false;
            if (child.Selected) return true;
            if (end < 0) return false;
            node = child;
            start = end + 1;
        }
        return false;
    }
}

/// <summary>DOS date/time and FILETIME helpers.</summary>
internal static class DosDateTime
{
    public static DateTime? ToDate(ushort time, ushort date)
    {
        int day = date & 0x1F;
        int month = (date >> 5) & 0x0F;
        int year = ((date >> 9) & 0x7F) + 1980;
        int second = (time & 0x1F) * 2;
        int minute = (time >> 5) & 0x3F;
        int hour = (time >> 11) & 0x1F;
        if (month is < 1 or > 12 || day < 1 || day > DateTime.DaysInMonth(year, month)) return null;
        if (hour > 23 || minute > 59) return null;
        return new DateTime(year, month, day, hour, minute, Math.Min(second, 59), DateTimeKind.Local);
    }

    public static (ushort Time, ushort Date) Encode(DateTime d)
    {
        d = d.Kind == DateTimeKind.Utc ? d.ToLocalTime() : d;
        int year = Math.Clamp(d.Year, 1980, 2107);
        var date = (ushort)(((year - 1980) << 9) | (d.Month << 5) | d.Day);
        var time = (ushort)((d.Hour << 11) | (d.Minute << 5) | (d.Second / 2));
        return (time, date);
    }

    /// <summary>Windows FILETIME (100ns since 1601) to a local DateTime.</summary>
    public static DateTime? FromFileTime(ulong ft)
    {
        if (ft == 0) return null;
        try { return DateTime.FromFileTimeUtc((long)ft).ToLocalTime(); }
        catch (ArgumentOutOfRangeException) { return null; }
    }

    public static ulong ToFileTime(DateTime d)
    {
        try { return (ulong)Math.Max(0, d.ToFileTimeUtc()); }
        catch (ArgumentOutOfRangeException) { return 0; }
    }

    public static DateTime? FromUnix(long seconds)
    {
        try { return DateTimeOffset.FromUnixTimeSeconds(seconds).LocalDateTime; }
        catch (ArgumentOutOfRangeException) { return null; }
    }

    public static long ToUnix(DateTime d) => new DateTimeOffset(d.Kind == DateTimeKind.Unspecified ? DateTime.SpecifyKind(d, DateTimeKind.Local) : d).ToUnixTimeSeconds();
}
