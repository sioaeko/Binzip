// SPDX-License-Identifier: MIT
// BinzipEngine - extraction path safety (zip-slip protection) and naming helpers.

using System.Text;
using System.Text.RegularExpressions;

namespace Binzip.Engine;

/// <summary>
/// Files that operating systems leave behind (Finder and Explorer metadata, AppleDouble "._"
/// companions, the __MACOSX folder of Finder-made ZIPs). Binzip can leave them out.
/// </summary>
public static class SystemFiles
{
    static readonly HashSet<string> Names = new(StringComparer.OrdinalIgnoreCase)
    {
        ".DS_Store", "__MACOSX", "Thumbs.db", "ehthumbs.db", "desktop.ini", ".Spotlight-V100",
        ".Trashes", ".fseventsd", ".TemporaryItems", ".DocumentRevisions-V100", ".apdisk",
    };

    /// <summary>Whether one file or folder name is system metadata.</summary>
    public static bool IsSystemName(string name) => name.StartsWith("._", StringComparison.Ordinal) || Names.Contains(name);

    /// <summary>Whether any component of an archive path ("a/__MACOSX/b") is system metadata.</summary>
    public static bool IsSystemPath(string path) => path.Split('/').Any(IsSystemName);
}

public static class PathSafety
{
    static readonly HashSet<string> WindowsReserved = new(StringComparer.OrdinalIgnoreCase)
    {
        "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    };

    public static string SanitizeSegment(string segment)
    {
        var sb = new StringBuilder(segment.Length);
        foreach (var ch in segment)
            sb.Append(ch < 0x20 || "<>:\"|?*".Contains(ch) ? '_' : ch);
        var s = sb.ToString().TrimEnd(' ', '.');
        if (s.Length == 0) s = "_";
        int dot = s.IndexOf('.');
        var stem = dot >= 0 ? s[..dot] : s;
        if (WindowsReserved.Contains(stem)) s = "_" + s;
        if (s is "." or "..") s = "_";
        return s;
    }

    /// <summary>Relative path that is safe below a destination folder, or null if it would escape.</summary>
    public static string? SafeRelativePath(string path)
    {
        var parts = ArchivePaths.Normalize(path).Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0) return null;
        if (parts.Contains("..")) return null;
        return string.Join('/', parts.Select(SanitizeSegment));
    }

    /// <summary>destination + relative, guaranteed to stay inside destination.</summary>
    public static string? Join(string destination, string relative)
    {
        var safe = SafeRelativePath(relative);
        if (safe == null) return null;
        var basePath = Path.GetFullPath(destination);
        var full = Path.GetFullPath(Path.Combine(basePath, safe.Replace('/', Path.DirectorySeparatorChar)));
        var prefix = basePath.EndsWith(Path.DirectorySeparatorChar) ? basePath : basePath + Path.DirectorySeparatorChar;
        if (!full.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return null;
        return full;
    }

    /// <summary>"dir/name.txt" -> "dir/name (2).txt" (first free name).</summary>
    public static string UniquePath(string path)
    {
        if (!File.Exists(path) && !Directory.Exists(path)) return path;
        var dir = Path.GetDirectoryName(path) ?? "";
        var ext = Path.GetExtension(path);
        var stem = Path.GetFileNameWithoutExtension(path);
        for (int i = 2; i < 100_000; i++)
        {
            var candidate = Path.Combine(dir, $"{stem} ({i}){ext}");
            if (!File.Exists(candidate) && !Directory.Exists(candidate)) return candidate;
        }
        return path;
    }

    static readonly Regex[] BasePatterns =
    [
        new(@"\.part\d+\.rar$", RegexOptions.IgnoreCase),
        new(@"\.vol\d+\.egg$", RegexOptions.IgnoreCase),
        new(@"\.(zip|7z|rar|tar|alz|egg)\.\d{3,}$", RegexOptions.IgnoreCase),
        new(@"\.\d{3,}$", RegexOptions.IgnoreCase),
        new(@"\.tar\.(gz|bz2|xz|zst|lz4|lzma|z)$", RegexOptions.IgnoreCase),
    ];

    /// <summary>"photos.tar.gz" -> "photos", "a.part1.rar" -> "a", "x.7z.001" -> "x", "y.vol1.egg" -> "y".</summary>
    public static string ArchiveBaseName(string path)
    {
        var name = Path.GetFileName(path);
        foreach (var p in BasePatterns)
        {
            var m = p.Match(name);
            if (m.Success && m.Index > 0) return name[..m.Index];
        }
        int dot = name.LastIndexOf('.');
        if (dot > 0) name = name[..dot];
        return name;
    }

    /// <summary>
    /// Bandizip-style smart destination: extract into <paramref name="baseDir"/> when the archive has a
    /// single top-level item, otherwise into a new folder named after the archive.
    /// </summary>
    public static string SmartDestination(string archive, IEnumerable<ArchiveEntry> entries, string baseDir)
    {
        var tops = new HashSet<string>();
        foreach (var e in entries)
        {
            var top = e.Path.Split('/', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
            // Finder leftovers (__MACOSX, "._a.txt") next to the real item do not need a folder.
            if (top == null || SystemFiles.IsSystemName(top)) continue;
            tops.Add(top);
            if (tops.Count > 1) break;
        }
        if (tops.Count == 1) return baseDir;
        return FolderNamedAfter(archive, baseDir);
    }

    public static string FolderNamedAfter(string archive, string baseDir)
    {
        var name = SanitizeSegment(ArchiveBaseName(archive));
        return Path.Combine(baseDir, name.Length == 0 ? "extracted" : name);
    }
}
