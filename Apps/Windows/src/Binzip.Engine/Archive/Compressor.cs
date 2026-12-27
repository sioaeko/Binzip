// SPDX-License-Identifier: MIT
// BinzipEngine - creating and modifying archives.

namespace Binzip.Engine;

public enum OutputFormat { Zip, SevenZip, Tar, Tgz, Tbz, Txz, Gz, Bz2, Xz }

public static class OutputFormats
{
    public static readonly OutputFormat[] All = Enum.GetValues<OutputFormat>();

    public static string FileExtension(this OutputFormat f) => f switch
    {
        OutputFormat.Zip => "zip",
        OutputFormat.SevenZip => "7z",
        OutputFormat.Tar => "tar",
        OutputFormat.Tgz => "tar.gz",
        OutputFormat.Tbz => "tar.bz2",
        OutputFormat.Txz => "tar.xz",
        OutputFormat.Gz => "gz",
        OutputFormat.Bz2 => "bz2",
        _ => "xz",
    };

    public static string DisplayName(this OutputFormat f) => f switch
    {
        OutputFormat.Zip => "ZIP",
        OutputFormat.SevenZip => "7Z",
        OutputFormat.Tar => "TAR",
        OutputFormat.Tgz => "TGZ (tar.gz)",
        OutputFormat.Tbz => "TBZ (tar.bz2)",
        OutputFormat.Txz => "TXZ (tar.xz)",
        OutputFormat.Gz => "GZ",
        OutputFormat.Bz2 => "BZ2",
        _ => "XZ",
    };

    /// <summary>Short identifier used on the command line and in settings ("zip", "7z", "tgz" ...).</summary>
    public static string Id(this OutputFormat f) => f switch
    {
        OutputFormat.SevenZip => "7z",
        _ => f.ToString().ToLowerInvariant(),
    };

    public static bool SupportsPassword(this OutputFormat f) => f is OutputFormat.Zip or OutputFormat.SevenZip;
    public static bool HoldsSingleFile(this OutputFormat f) => f is OutputFormat.Gz or OutputFormat.Bz2 or OutputFormat.Xz;
    public static bool SupportsSplit(this OutputFormat f) => !f.HoldsSingleFile();

    public static OutputFormat? ForPath(string path)
    {
        var n = System.IO.Path.GetFileName(path).ToLowerInvariant();
        if (n.EndsWith(".tar.gz") || n.EndsWith(".tgz")) return OutputFormat.Tgz;
        if (n.EndsWith(".tar.xz") || n.EndsWith(".txz")) return OutputFormat.Txz;
        if (n.EndsWith(".tar.bz2") || n.EndsWith(".tbz") || n.EndsWith(".tbz2")) return OutputFormat.Tbz;
        if (n.EndsWith(".tar")) return OutputFormat.Tar;
        if (n.EndsWith(".gz")) return OutputFormat.Gz;
        if (n.EndsWith(".xz")) return OutputFormat.Xz;
        if (n.EndsWith(".bz2")) return OutputFormat.Bz2;
        if (n.EndsWith(".7z")) return OutputFormat.SevenZip;
        if (n.EndsWith(".zip") || n.EndsWith(".jar") || n.EndsWith(".epub")) return OutputFormat.Zip;
        return null;
    }

    /// <summary>Parses a format name as typed by users ("7z", "tar.xz", "txz" ...).</summary>
    public static OutputFormat? Parse(string name) => name.ToLowerInvariant() switch
    {
        "zip" => OutputFormat.Zip,
        "7z" or "sevenzip" => OutputFormat.SevenZip,
        "tar" => OutputFormat.Tar,
        "tgz" or "tar.gz" => OutputFormat.Tgz,
        "tbz" or "tbz2" or "tar.bz2" => OutputFormat.Tbz,
        "txz" or "tar.xz" => OutputFormat.Txz,
        "gz" => OutputFormat.Gz,
        "bz2" => OutputFormat.Bz2,
        "xz" => OutputFormat.Xz,
        _ => null,
    };
}

public sealed class CompressOptions
{
    public OutputFormat Format { get; set; } = OutputFormat.Zip;
    public int Level { get; set; } = 6;
    public string? Password { get; set; }
    public ZipEncryption Encryption { get; set; } = ZipEncryption.Aes256;
    public long SplitSize { get; set; }
    public string? Comment { get; set; }
    public bool FollowSymlinks { get; set; }
    /// <summary>7z: one compressed stream for all files (better ratio) instead of one per file.</summary>
    public bool Solid { get; set; } = true;
    /// <summary>7z: also encrypt the file list when a password is set.</summary>
    public bool EncryptHeaders { get; set; }
    /// <summary>Leave out .DS_Store, Thumbs.db, "._" files and other system metadata (see <see cref="SystemFiles"/>).</summary>
    public bool SkipSystemFiles { get; set; }

    public CompressOptions Clone() => (CompressOptions)MemberwiseClone();
}

/// <summary>A file or folder on disk and its path inside the archive.</summary>
public sealed record SourceItem(string Path, string ArchivePath, bool IsDirectory, bool IsSymlink, long Size, DateTime Modified, uint Attributes);

public static class Compressor
{
    static SourceItem? Item(string path, string archivePath, bool followSymlinks, FileSystemInfo? enumerated = null)
    {
        try
        {
            // Directory enumeration already obtained length, timestamps and attributes.
            FileSystemInfo info = enumerated ?? (Directory.Exists(path) ? new DirectoryInfo(path) : new FileInfo(path));
            if (!info.Exists) return null;
            bool isDir = info is DirectoryInfo;
            bool isLink = (info.Attributes & FileAttributes.ReparsePoint) != 0 && info.LinkTarget != null;
            long size = info is FileInfo fi ? fi.Length : 0;
            uint attrs = (uint)info.Attributes & 0x37;
            return new SourceItem(path, archivePath.Normalize(System.Text.NormalizationForm.FormC), isDir, isLink && !followSymlinks && !isDir, size, info.LastWriteTime, attrs);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>
    /// Expands files and folders (folder names are kept: C:\a\b -> "b/..."). Archive paths are
    /// Unicode NFC, like the names Windows itself writes. <paramref name="skipSystemFiles"/> leaves
    /// out system metadata found inside folders; items the user chose themselves are always kept.
    /// </summary>
    public static List<SourceItem> Expand(IEnumerable<string> paths, string bse = "", bool followSymlinks = false, ISet<string>? excluding = null,
        bool skipSystemFiles = false)
    {
        var out_ = new List<SourceItem>();
        var excluded = new HashSet<string>(excluding ?? new HashSet<string>(), StringComparer.OrdinalIgnoreCase);
        foreach (var raw in paths)
        {
            var root = System.IO.Path.GetFullPath(raw).TrimEnd('\\', '/');
            if (root.Length == 2 && root[1] == ':') root += "\\";
            var rootName = System.IO.Path.GetFileName(root);
            if (rootName.Length == 0) rootName = root.TrimEnd('\\', ':');
            var rootPath = bse.Length == 0 ? rootName : bse + "/" + rootName;
            if (excluded.Contains(root)) continue;
            var r = Item(root, rootPath, followSymlinks);
            if (r == null) continue;
            out_.Add(r);
            if (!r.IsDirectory) continue;
            // Do not descend into junctions / directory symlinks unless asked (avoids loops).
            bool rootIsLink = new DirectoryInfo(root).LinkTarget != null;
            if (rootIsLink && !followSymlinks) continue;
            Walk(root, rootPath);
        }
        return out_;

        void Walk(string dir, string archiveDir)
        {
            IEnumerable<FileSystemInfo> children;
            try
            {
                children = new DirectoryInfo(dir).EnumerateFileSystemInfos("*", new EnumerationOptions
                {
                    AttributesToSkip = 0,
                    IgnoreInaccessible = true,
                    RecurseSubdirectories = false,
                }).OrderBy(c => c.Name, StringComparer.OrdinalIgnoreCase).ToList();
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                return;
            }
            foreach (var c in children)
            {
                if (excluded.Contains(c.FullName)) continue;
                if (skipSystemFiles && SystemFiles.IsSystemName(c.Name)) continue;
                var ap = archiveDir + "/" + c.Name;
                var it = Item(c.FullName, ap, followSymlinks, c);
                if (it == null) continue;
                out_.Add(it);
                if (it.IsDirectory && (followSymlinks || (c.Attributes & FileAttributes.ReparsePoint) == 0 || c.LinkTarget == null))
                    Walk(c.FullName, ap);
            }
        }
    }

    /// <summary>Creates a new archive at <paramref name="path"/> from files on disk.</summary>
    public static JobReport Create(string path, IEnumerable<string> sources, CompressOptions options, JobCallbacks callbacks)
    {
        var report = new JobReport();
        var excluded = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { System.IO.Path.GetFullPath(path) };
        var items = Expand(sources, "", options.FollowSymlinks, excluded, options.SkipSystemFiles);
        if (items.Count == 0)
        {
            report.Errors.Add("Nothing to compress");
            return report;
        }
        try
        {
            report.OutputPaths = Write(items, null, path, options, callbacks, report).ToList();
        }
        catch (JobCancelledException)
        {
            report.Cancelled = true;
        }
        catch (Exception e)
        {
            report.Errors.Add(e.Message);
        }
        return report;
    }

    static string ReadLinkTarget(Archive archive, ArchiveEntry e)
    {
        if (e.LinkTarget != null) return e.LinkTarget;
        var s = archive.Reader.OpenEntry(e, archive.Password);
        return System.Text.Encoding.UTF8.GetString(s.ReadAll(4096));
    }

    static string? LinkTargetOnDisk(string path)
    {
        try { return new FileInfo(path).LinkTarget; } catch { return null; }
    }

    /// <summary>Writes <paramref name="items"/> (and entries kept from <paramref name="existing"/>) into a new archive.</summary>
    internal static IReadOnlyList<string> Write(List<SourceItem> items, (Archive Archive, List<ArchiveEntry> Kept)? existing, string path,
                                                CompressOptions options, JobCallbacks callbacks, JobReport report)
    {
        long total = items.Sum(i => i.IsDirectory ? 0 : i.Size) + (existing?.Kept.Sum(e => Math.Max(0, e.Size)) ?? 0);
        long done = 0;
        Action<int> Progress(string name) => n =>
        {
            done += n;
            callbacks.Progress(done, total, name);
            if (callbacks.IsCancelled()) throw new JobCancelledException();
            callbacks.WaitIfPaused();
        };

        switch (options.Format)
        {
            case OutputFormat.Zip:
                {
                    var zo = new ZipWriteOptions
                    {
                        Level = options.Level,
                        Password = options.Password,
                        Encryption = options.Encryption,
                        SplitSize = options.SplitSize,
                        Comment = options.Comment,
                    };
                    var w = new ZipWriter(path, zo);
                    try
                    {
                        if (existing is var (archive, kept))
                        {
                            w.PreservedComment = (archive.Reader as ZipReader)?.RawComment;
                            foreach (var e in kept)
                            {
                                if (callbacks.IsCancelled()) throw new JobCancelledException();
                                w.AddExisting(archive, e, Progress(e.Path));
                            }
                        }
                        w.AddSources(items, callbacks, Progress);
                        w.Finish();
                    }
                    catch
                    {
                        w.Abort();
                        throw;
                    }
                    return w.VolumePaths;
                }

            case OutputFormat.SevenZip:
                {
                    var so = new SevenZipWriteOptions
                    {
                        Level = options.Level,
                        Password = options.Password,
                        Solid = options.Solid,
                        EncryptHeaders = options.EncryptHeaders,
                        SplitSize = options.SplitSize,
                        ExpectedSize = total,
                    };
                    var w = new SevenZipWriter(path, so);
                    try
                    {
                        if (existing is var (archive, kept))
                        {
                            foreach (var e in kept)
                            {
                                var m = e.Modified ?? DateTime.Now;
                                if (e.IsDirectory) w.AddDirectory(e.Path, m);
                                else if (e.IsSymlink) w.AddSymlink(e.Path, ReadLinkTarget(archive, e), m);
                                else w.AddStream(e.Path, e.Size, m, () => archive.Reader.OpenEntry(e, archive.Password), Progress(e.Path));
                            }
                        }
                        foreach (var it in items)
                        {
                            if (callbacks.IsCancelled()) throw new JobCancelledException();
                            if (it.IsDirectory) w.AddDirectory(it.ArchivePath, it.Modified, it.Attributes);
                            else if (it.IsSymlink) w.AddSymlink(it.ArchivePath, LinkTargetOnDisk(it.Path) ?? "", it.Modified);
                            else
                            {
                                callbacks.Progress(done, total, it.ArchivePath);
                                try { w.AddFile(it.Path, it.ArchivePath, Progress(it.ArchivePath)); }
                                catch (ArchiveException e) when (e.Code == ArchiveErrorCode.Io)
                                {
                                    report.Errors.Add($"{it.Path}: {e.Message}");
                                    callbacks.Message($"{it.Path}: {e.Message}", true);
                                }
                            }
                        }
                        return w.Finish();
                    }
                    catch
                    {
                        w.Abort();
                        throw;
                    }
                }

            case OutputFormat.Tar:
            case OutputFormat.Tgz:
            case OutputFormat.Tbz:
            case OutputFormat.Txz:
                {
                    var out_ = new VolumeWriter(path, options.SplitSize, VolumeNaming.Numbered);
                    try
                    {
                        Action? finishCompression = null;
                        IWriteStream sink;
                        switch (options.Format)
                        {
                            case OutputFormat.Tgz:
                                {
                                    var gz = new GzipWriteStream(out_, Math.Max(1, options.Level));
                                    finishCompression = gz.Finish;
                                    sink = gz;
                                    break;
                                }
                            case OutputFormat.Tbz:
                                {
                                    var bz = new BZip2WriteStream(out_, Math.Max(1, options.Level));
                                    finishCompression = bz.Finish;
                                    sink = bz;
                                    break;
                                }
                            case OutputFormat.Txz:
                                {
                                    var lo = new LzmaEncoderOptions(options.Level);
                                    lo.Fit(total + (items.Count + (existing?.Kept.Count ?? 0)) * 1536L + 10240);
                                    var xz = new XzWriteStream(out_, lo);
                                    finishCompression = xz.Finish;
                                    sink = xz;
                                    break;
                                }
                            default:
                                sink = out_;
                                break;
                        }
                        using var compressor = ReferenceEquals(sink, out_) ? null : sink as IDisposable;
                        var tw = new TarWriter(sink);
                        if (existing is var (archive, kept))
                        {
                            foreach (var e in kept)
                            {
                                var content = (e.IsDirectory || e.IsSymlink) ? null : archive.Reader.OpenEntry(e, archive.Password);
                                tw.Add(e.Path, Math.Max(0, e.Size), e.PosixPermissions ?? (e.IsDirectory ? 0x1ED : 0x1A4),
                                       e.Modified ?? DateTime.Now, e.IsDirectory, e.IsSymlink ? e.LinkTarget : null, content, Progress(e.Path));
                            }
                        }
                        foreach (var it in items)
                        {
                            if (callbacks.IsCancelled()) throw new JobCancelledException();
                            var link = it.IsSymlink ? LinkTargetOnDisk(it.Path) : null;
                            SourceStream? content = null;
                            if (!it.IsDirectory && !it.IsSymlink)
                            {
                                try { content = SourceStream.OpenFile(it.Path); }
                                catch (ArchiveException e) when (e.Code == ArchiveErrorCode.Io)
                                {
                                    report.Errors.Add($"{it.Path}: {e.Message}");
                                    callbacks.Message($"{it.Path}: {e.Message}", true);
                                    continue;
                                }
                            }
                            callbacks.Progress(done, total, it.ArchivePath);
                            try
                            {
                                bool readOnly = (it.Attributes & 1) != 0;
                                int mode = it.IsDirectory ? 0x1ED : (readOnly ? 0x124 : 0x1A4);
                                tw.Add(it.ArchivePath, it.Size, mode, it.Modified, it.IsDirectory, link, content, Progress(it.ArchivePath));
                            }
                            finally { content?.Dispose(); }
                        }
                        tw.Finish();
                        finishCompression?.Invoke();
                        return out_.Finish();
                    }
                    catch
                    {
                        out_.Abort();
                        throw;
                    }
                }

            default: // Gz, Bz2, Xz
                {
                    var files = items.Where(i => !i.IsDirectory).ToList();
                    if (files.Count != 1 || items.Count != 1)
                    {
                        var tarName = options.Format == OutputFormat.Gz ? "TGZ" : options.Format == OutputFormat.Bz2 ? "TBZ" : "TXZ";
                        throw new ArchiveException(ArchiveErrorCode.InvalidArgument,
                            $"{options.Format.DisplayName()} can hold only one file. Use {tarName} for folders or several files.");
                    }
                    var it = files[0];
                    var out_ = new VolumeWriter(path);
                    try
                    {
                        using var input = SourceStream.OpenFile(it.Path);
                        if (options.Format == OutputFormat.Bz2)
                        {
                            var bz = new BZip2WriteStream(out_, Math.Max(1, options.Level));
                            input.CopyTo(bz, progress: Progress(it.ArchivePath));
                            bz.Finish();
                        }
                        else if (options.Format == OutputFormat.Gz)
                        {
                            using var gz = new GzipWriteStream(out_, Math.Max(1, options.Level), System.IO.Path.GetFileName(it.Path), it.Modified);
                            input.CopyTo(gz, progress: Progress(it.ArchivePath));
                            gz.Finish();
                        }
                        else
                        {
                            var lo = new LzmaEncoderOptions(options.Level);
                            lo.Fit(it.Size);
                            using var xz = new XzWriteStream(out_, lo);
                            input.CopyTo(xz, progress: Progress(it.ArchivePath));
                            xz.Finish();
                        }
                        return out_.Finish();
                    }
                    catch
                    {
                        out_.Abort();
                        throw;
                    }
                }
        }
    }
}

public static class ArchiveEditor
{
    /// <summary>Adds files (under <paramref name="folder"/> inside the archive) and removes paths, by rewriting the archive.</summary>
    public static JobReport Modify(Archive archive, IEnumerable<string> sources, string folder = "", IEnumerable<string>? removing = null,
                                   CompressOptions? options = null, JobCallbacks? callbacks = null)
    {
        callbacks ??= new JobCallbacks();
        options ??= new CompressOptions();
        var report = new JobReport();
        if (!archive.CanModify)
        {
            report.Errors.Add($"{archive.FormatName} archives cannot be modified");
            return report;
        }
        var opts = options.Clone();
        opts.Format = archive.FormatName switch
        {
            "ZIP" => OutputFormat.Zip,
            "TAR" => OutputFormat.Tar,
            _ => OutputFormat.Tgz,
        };
        if (opts.Password == null && opts.Format == OutputFormat.Zip) opts.Password = archive.Password;
        opts.SplitSize = 0;

        var excluded = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { System.IO.Path.GetFullPath(archive.Path) };
        var items = Compressor.Expand(sources, ArchivePaths.Normalize(folder), options.FollowSymlinks, excluded, options.SkipSystemFiles);
        var replaced = items.Select(i => ArchivePaths.Normalize(i.ArchivePath)).ToHashSet();
        var removed = new ArchivePathSet((removing ?? []).Select(ArchivePaths.Normalize));
        var kept = archive.Entries.Where(e => !replaced.Contains(e.Path)
            && !removed.Contains(e.Path, includeExact: true)).ToList();

        // Encrypted entries must be readable before we start rewriting.
        var firstEncrypted = kept.FirstOrDefault(e => e.IsEncrypted && !e.IsDirectory);
        if (firstEncrypted != null && archive.Password == null)
        {
            int attempt = 0;
            using var saved = callbacks.SavedPasswords.GetEnumerator();
            string? NextPassword() => saved.MoveNext() ? saved.Current : callbacks.AskPassword(firstEncrypted, attempt++);
            while (NextPassword() is string pw)
            {
                try
                {
                    archive.Reader.OpenEntry(firstEncrypted, pw).ReadUpTo(1);
                    archive.Password = pw;
                    opts.Password ??= pw;
                    break;
                }
                catch (ArchiveException) { }
            }
            if (archive.Password == null)
            {
                report.Cancelled = true;
                return report;
            }
        }

        var dir = System.IO.Path.GetDirectoryName(archive.Path) ?? ".";
        var temp = System.IO.Path.Combine(dir, $".{System.IO.Path.GetFileName(archive.Path)}.binzip-{Guid.NewGuid().ToString("N")[..8]}");
        try
        {
            Compressor.Write(items, (archive, kept), temp, opts, callbacks, report);
            if (!report.Ok || callbacks.IsCancelled())
            {
                TryDelete(temp);
                if (report.Ok) report.Cancelled = true;
                return report;
            }
            // The reader keeps the file open; release it before replacing.
            archive.Dispose();
            File.Replace(temp, archive.Path, null, true);
            report.OutputPaths = [archive.Path];
        }
        catch (JobCancelledException)
        {
            TryDelete(temp);
            report.Cancelled = true;
        }
        catch (Exception e)
        {
            TryDelete(temp);
            report.Errors.Add(e.Message);
        }
        return report;
    }

    static void TryDelete(string p)
    {
        try { File.Delete(p); } catch { }
    }
}
