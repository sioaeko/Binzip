// SPDX-License-Identifier: MIT
// BinzipEngine - long running jobs: extract and test, with progress, cancellation,
// password and overwrite prompts.

namespace Binzip.Engine;

public enum OverwritePolicy { Ask, Overwrite, Skip, Rename, OverwriteIfNewer }

public enum OverwriteDecision { Overwrite, Skip, Rename, OverwriteAll, SkipAll, RenameAll, Cancel }

/// <summary>Callbacks for a job. All delegates are called on the job's thread.</summary>
public sealed class JobCallbacks
{
    public Action<long, long, string> Progress { get; set; } = (_, _, _) => { };
    public Func<ArchiveEntry?, int, string?> AskPassword { get; set; } = (_, _) => null;
    /// <summary>
    /// Passwords tried, in order, before <see cref="AskPassword"/> is called (the user's saved
    /// passwords). They do not count as attempts.
    /// </summary>
    public IReadOnlyList<string> SavedPasswords { get; set; } = [];
    public Func<ArchiveEntry, string, OverwriteDecision> AskOverwrite { get; set; } = (_, _) => OverwriteDecision.Skip;
    public Action<string, bool> Message { get; set; } = (_, _) => { };
    public Func<bool> IsCancelled { get; set; } = () => false;
    public Action WaitIfPaused { get; set; } = () => { };
}

public sealed class JobReport
{
    public List<string> Errors { get; } = [];
    public List<string> Warnings { get; } = [];
    public bool Cancelled { get; set; }
    public List<string> OutputPaths { get; set; } = [];
    public int ProcessedFiles { get; set; }
    public bool Ok => Errors.Count == 0 && !Cancelled;
}

internal sealed class JobCancelledException : Exception { }

/// <summary>Buffered file writer.</summary>
internal sealed class FileWriteStream : IWriteStream, IDisposable
{
    readonly FileStream _fs;

    public FileWriteStream(string path)
    {
        // A normal 256 KiB copy bypasses this buffer. Small writes can still coalesce.
        try { _fs = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None, 32 << 10); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new ArchiveException(ArchiveErrorCode.Io, $"cannot create {path}");
        }
    }

    public void Write(ReadOnlySpan<byte> data)
    {
        try { _fs.Write(data); }
        catch (IOException e) { throw new ArchiveException(ArchiveErrorCode.Io, e.Message); }
    }

    public void RestoreTime(DateTime time)
    {
        // Finish any buffered writes before setting the time through the
        // existing handle. Flush failures must propagate as write errors.
        _fs.Flush();
        try { File.SetLastWriteTime(_fs.SafeFileHandle, time); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { }
    }

    public void Dispose() => _fs.Dispose();
}

public sealed class ExtractOptions
{
    public string Destination { get; set; }
    /// <summary>null = everything.</summary>
    public IReadOnlyList<ArchiveEntry>? Entries { get; set; }
    /// <summary>Archive folder removed from paths.</summary>
    public string? StripPrefix { get; set; }
    public OverwritePolicy Overwrite { get; set; } = OverwritePolicy.Ask;
    public bool RestoreTimes { get; set; } = true;
    public bool RestorePermissions { get; set; } = true;
    public bool Flatten { get; set; }
    /// <summary>Leave out __MACOSX, "._" files, .DS_Store, Thumbs.db and other system metadata.</summary>
    public bool SkipSystemFiles { get; set; }

    public ExtractOptions(string destination) => Destination = destination;
}

/// <summary>
/// Decode independent members in the background. Only the job thread decides
/// which paths to write, asks about existing files and reports progress/errors.
/// </summary>
internal sealed class ZipReadAhead : IDisposable
{
    const int BlockSize = 256 << 10;
    const int BlockLimit = (64 << 20) / BlockSize;
    readonly ZipReader _zip;
    readonly IReadOnlyList<ArchiveEntry> _entries;
    readonly int _workers;
    readonly bool _verifyOnly;
    readonly Queue<(int Position, ArchiveEntry Entry, byte[][] Blocks)> _queued = new();
    readonly OrderedPipeline<int> _jobs;
    // Only the owner touches the free list. Workers have exclusive use of
    // their blocks until Take completes, including when a path is skipped.
    readonly Stack<byte[]> _free = new();
    int _next;
    int _inUse;

    ZipReadAhead(ZipReader zip, IReadOnlyList<ArchiveEntry> entries, int workers, bool verifyOnly)
    {
        _zip = zip;
        _entries = entries;
        _workers = workers;
        _verifyOnly = verifyOnly;
        _jobs = new OrderedPipeline<int>(_ => { }, workers);
    }

    public static ZipReadAhead? Create(IArchiveFormatReader reader, IReadOnlyList<ArchiveEntry> entries, bool verifyOnly = false)
    {
        int workers = Math.Min(8, EngineThreads.Count);
        if (workers <= 1 || EngineThreads.InsideJob || reader is not ZipReader zip ||
            entries.Count < 2 || entries.Where(zip.CanReadAhead).Take(2).Count() < 2) return null;
        var ahead = new ZipReadAhead(zip, entries, workers, verifyOnly);
        return ahead._jobs.IsInline ? null : ahead;
    }

    int Decode(ArchiveEntry entry, byte[][] blocks)
    {
        var stream = _zip.OpenEntry(entry, null);
        int size = (int)entry.Size;
        for (int offset = 0; offset < size; offset += BlockSize)
        {
            // Testing only needs scratch space. The CRC is accumulated by the stream.
            var block = blocks[_verifyOnly ? 0 : offset / BlockSize];
            stream.ReadFully(block.AsSpan(0, Math.Min(BlockSize, size - offset)));
        }
        // A non-empty read at EOF is required for size and CRC validation.
        if (stream.Read(stackalloc byte[1]) != 0) throw ArchiveException.Corrupt("ZIP size mismatch");
        return size;
    }

    void Release(byte[][] blocks)
    {
        foreach (var block in blocks) _free.Push(block);
        _inUse -= blocks.Length;
    }

    internal sealed class Result(ZipReadAhead owner, byte[][] blocks, int size) : IDisposable
    {
        bool _released;

        public void CopyTo(IWriteStream? sink, Action<int> progress)
        {
            ObjectDisposedException.ThrowIf(_released, this);
            if (owner._verifyOnly != (sink == null)) throw new InvalidOperationException();
            for (int offset = 0; offset < size; offset += BlockSize)
            {
                int n = Math.Min(BlockSize, size - offset);
                if (sink != null) sink.Write(blocks[offset / BlockSize].AsSpan(0, n));
                progress(n);
            }
        }

        public void Dispose()
        {
            if (_released) return;
            owner.Release(blocks);
            _released = true;
        }
    }

    public Result? Open(int position)
    {
        // A skipped overwrite or a filtered path may have a queued result.
        // Discard it, including any error, just as if that entry had never opened.
        while (_queued.Count > 0 && _queued.Peek().Position < position)
        {
            var skipped = _queued.Dequeue();
            try { _jobs.Take(); } catch (Exception) { /* The skipped result is never used. */ }
            Release(skipped.Blocks);
        }
        _next = Math.Max(_next, position);
        while (_next < _entries.Count && _next - position < 32 && _queued.Count < _workers)
        {
            var candidate = _entries[_next];
            if (_zip.CanReadAhead(candidate))
            {
                int count = _verifyOnly ? 1 : ((int)candidate.Size + BlockSize - 1) / BlockSize;
                if (_inUse + count > BlockLimit) break;
                var snapshot = candidate.Clone();
                var blocks = new byte[count][];
                for (int i = 0; i < count; i++)
                    blocks[i] = _free.Count == 0 ? GC.AllocateUninitializedArray<byte>(BlockSize) : _free.Pop();
                _inUse += count;
                _jobs.Enqueue(() => Decode(snapshot, blocks));
                _queued.Enqueue((_next, snapshot, blocks));
            }
            _next++;
        }
        if (_queued.Count == 0 || _queued.Peek().Position != position) return null;
        var current = _queued.Dequeue();
        int size;
        try { size = _jobs.Take(); }
        catch { Release(current.Blocks); throw; }
        if (current.Entry.Index == _entries[position].Index && size == _entries[position].Size)
            return new Result(this, current.Blocks, size);
        Release(current.Blocks);
        return null;
    }

    public void Dispose() => _jobs.Dispose();
}

public static class Extractor
{
    static bool IsPasswordError(ArchiveException e) => e.Code is ArchiveErrorCode.PasswordRequired or ArchiveErrorCode.WrongPassword;

    /// <summary>Extracts entries to disk. Never writes outside <c>options.Destination</c>.</summary>
    public static JobReport Extract(Archive archive, ExtractOptions options, JobCallbacks callbacks)
    {
        var report = new JobReport();
        var dest = Path.GetFullPath(options.Destination);
        try { Directory.CreateDirectory(dest); }
        catch (Exception e)
        {
            report.Errors.Add($"Cannot create {dest}: {e.Message}");
            return report;
        }

        var selected = (options.Entries ?? archive.Entries).OrderBy(e => e.Index).ToList();
        if (options.Entries is { } chosen && chosen.Count < archive.Entries.Count)
        {
            // include descendants of selected folders
            var folders = new ArchivePathSet(chosen.Where(e => e.IsDirectory).Select(e => e.Path));
            if (!folders.IsEmpty)
            {
                var have = selected.Select(e => e.Index).ToHashSet();
                selected.AddRange(archive.Entries.Where(e => !have.Contains(e.Index) && folders.Contains(e.Path, includeExact: false)));
                selected.Sort((a, b) => a.Index.CompareTo(b.Index));
            }
        }
        if (options.SkipSystemFiles) selected.RemoveAll(e => SystemFiles.IsSystemPath(e.Path));
        long total = selected.Sum(e => e.IsDirectory ? 0 : Math.Max(0, e.Size));
        long done = 0;
        var policy = options.Overwrite;
        var dirTimes = new List<(string, DateTime)>();
        var extracted = new Dictionary<string, string>();
        string? prefix = null;
        if (options.StripPrefix != null)
        {
            var n = ArchivePaths.Normalize(options.StripPrefix);
            prefix = n.Length == 0 ? null : n + "/";
        }

        using var ahead = prefix == null ? ZipReadAhead.Create(archive.Reader, selected) : null;
        for (int position = 0; position < selected.Count; position++)
        {
            var entry = selected[position];
            if (callbacks.IsCancelled()) { report.Cancelled = true; break; }
            callbacks.WaitIfPaused();

            var rel = entry.Path;
            if (prefix != null)
            {
                if (!rel.StartsWith(prefix, StringComparison.Ordinal)) continue;
                rel = rel[prefix.Length..];
            }
            if (options.Flatten)
            {
                if (entry.IsDirectory) continue;
                rel = entry.Name;
            }
            if (rel.Length == 0) continue;
            var target = PathSafety.Join(dest, rel);
            if (target == null)
            {
                report.Warnings.Add($"{entry.Path}: unsafe path skipped");
                callbacks.Message($"{entry.Path}: unsafe path skipped", false);
                continue;
            }

            if (entry.IsDirectory)
            {
                try { Directory.CreateDirectory(target); } catch { }
                if (options.RestoreTimes && entry.Modified is DateTime dm) dirTimes.Add((target, dm));
                continue;
            }
            try { Directory.CreateDirectory(Path.GetDirectoryName(target)!); } catch { }
            callbacks.Progress(done, total, entry.Path);

            // existing file?
            bool replace = false;
            if (Path.Exists(target))
            {
                var action = policy;
                if (action == OverwritePolicy.Ask)
                {
                    switch (callbacks.AskOverwrite(entry, target))
                    {
                        case OverwriteDecision.Overwrite: action = OverwritePolicy.Overwrite; break;
                        case OverwriteDecision.Skip: action = OverwritePolicy.Skip; break;
                        case OverwriteDecision.Rename: action = OverwritePolicy.Rename; break;
                        case OverwriteDecision.OverwriteAll: policy = action = OverwritePolicy.Overwrite; break;
                        case OverwriteDecision.SkipAll: policy = action = OverwritePolicy.Skip; break;
                        case OverwriteDecision.RenameAll: policy = action = OverwritePolicy.Rename; break;
                        case OverwriteDecision.Cancel: report.Cancelled = true; break;
                    }
                    if (report.Cancelled) break;
                }
                switch (action)
                {
                    case OverwritePolicy.Skip:
                        done += Math.Max(0, entry.Size);
                        continue;
                    case OverwritePolicy.Rename:
                        target = PathSafety.UniquePath(target);
                        break;
                    case OverwritePolicy.OverwriteIfNewer:
                        {
                            DateTime? existing = null;
                            try { existing = File.GetLastWriteTime(target); } catch { }
                            if (entry.Modified is DateTime m && existing is DateTime ex && m <= ex)
                            {
                                done += Math.Max(0, entry.Size);
                                continue;
                            }
                            replace = true;
                            break;
                        }
                    default:
                        replace = true;
                        break;
                }
            }

            // Write replacements beside the destination. A failed CRC, write
            // or cancellation must leave the existing file in place.
            string output = replace ? Path.Combine(Path.GetDirectoryName(target)!, $".binzip-{Guid.NewGuid():N}") : target;

            // hard links in tar
            if (entry.Method == "hardlink" && entry.LinkTarget is string link)
            {
                if (extracted.TryGetValue(ArchivePaths.Normalize(link), out var src))
                {
                    try
                    {
                        File.Copy(src, output);
                        if (replace) ReplaceOutput(output, target);
                    }
                    catch { report.Warnings.Add($"{entry.Path}: hard link could not be created"); }
                }
                continue;
            }

            // open + write, retrying with a new password when the archive says it is wrong
            int attempt = 0;
            var pw = archive.Password;
            using var saved = callbacks.SavedPasswords.GetEnumerator();
            while (true)
            {
                ZipReadAhead.Result? prepared;
                IReadStream? input;
                try
                {
                    prepared = ahead?.Open(position);
                    input = prepared == null ? archive.Reader.OpenEntry(entry, pw) : null;
                }
                catch (ArchiveException e) when (IsPasswordError(e))
                {
                    if (saved.MoveNext()) { pw = saved.Current; continue; }
                    var next = callbacks.AskPassword(entry, attempt);
                    if (next == null) { report.Cancelled = true; break; }
                    pw = next;
                    attempt++;
                    continue;
                }
                catch (Exception e)
                {
                    report.Errors.Add($"{entry.Path}: {e.Message}");
                    callbacks.Message($"{entry.Path}: {e.Message}", true);
                    break;
                }

                using var lease = prepared;
                if (entry.IsSymlink)
                {
                    report.Warnings.Add($"{entry.Path}: symbolic link skipped (symbolic links are not created on Windows)");
                    break;
                }

                long written = 0;
                bool created = false;
                try
                {
                    using (var out_ = new FileWriteStream(output))
                    {
                        created = true;
                        void Progress(int n)
                        {
                            written += n;
                            done += n;
                            callbacks.Progress(done, total, entry.Path);
                            if (callbacks.IsCancelled()) throw new JobCancelledException();
                            callbacks.WaitIfPaused();
                        }
                        if (prepared != null) prepared.CopyTo(out_, Progress);
                        else input!.CopyTo(out_, progress: Progress);
                        if (options.RestoreTimes && entry.Modified is DateTime mt) out_.RestoreTime(mt);
                    }
                    if (replace) ReplaceOutput(output, target);
                    if (pw != null) archive.Password = pw;
                    if (entry.WindowsAttributes is uint wa && (wa & 0x1) != 0)
                    {
                        try { File.SetAttributes(target, File.GetAttributes(target) | FileAttributes.ReadOnly); } catch { }
                    }
                    extracted[entry.Path] = target;
                    report.ProcessedFiles++;
                    break;
                }
                catch (JobCancelledException)
                {
                    if (created) TryDelete(output);
                    report.Cancelled = true;
                    break;
                }
                catch (ArchiveException e) when (e.Code == ArchiveErrorCode.WrongPassword && attempt < 10)
                {
                    // AES-CBC (7z) only reveals a wrong password while decoding.
                    if (created) TryDelete(output);
                    done -= written;
                    if (saved.MoveNext()) { pw = saved.Current; continue; }
                    var next = callbacks.AskPassword(entry, attempt);
                    if (next == null) { report.Cancelled = true; break; }
                    pw = next;
                    attempt++;
                }
                catch (Exception e)
                {
                    if (created) TryDelete(output);
                    report.Errors.Add($"{entry.Path}: {e.Message}");
                    callbacks.Message($"{entry.Path}: {e.Message}", true);
                    break;
                }
            }
            if (report.Cancelled) break;
        }
        for (int i = dirTimes.Count - 1; i >= 0; i--)
        {
            try { Directory.SetLastWriteTime(dirTimes[i].Item1, dirTimes[i].Item2); } catch { }
        }
        if (report.Ok) callbacks.Progress(total, total, "");
        report.OutputPaths = [dest];
        return report;
    }

    static void ReplaceOutput(string output, string target)
    {
        FileAttributes? restore = null;
        try
        {
            if (File.Exists(target))
            {
                var attrs = File.GetAttributes(target);
                if ((attrs & (FileAttributes.ReadOnly | FileAttributes.ReparsePoint)) == FileAttributes.ReadOnly)
                {
                    File.SetAttributes(target, attrs & ~FileAttributes.ReadOnly);
                    restore = attrs;
                }
            }
            File.Move(output, target, overwrite: true);
        }
        catch
        {
            if (restore.HasValue)
            {
                try { File.SetAttributes(target, restore.Value); } catch { }
            }
            TryDelete(output);
            throw;
        }
    }

    static void TryDelete(string path)
    {
        try { File.Delete(path); }
        catch (UnauthorizedAccessException)
        {
            try
            {
                var attrs = File.GetAttributes(path);
                if ((attrs & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.ReadOnly)) != FileAttributes.ReadOnly)
                    return;
                File.SetAttributes(path, attrs & ~FileAttributes.ReadOnly);
                File.Delete(path);
            }
            catch { }
        }
        catch { }
    }

    /// <summary>Verifies every entry (CRC / MAC) without writing anything.</summary>
    public static JobReport Test(Archive archive, JobCallbacks callbacks)
    {
        var report = new JobReport();
        var files = archive.Entries.Where(e => !e.IsDirectory).OrderBy(e => e.Index).ToList();
        long total = files.Sum(e => Math.Max(0, e.Size));
        long done = 0;
        using var ahead = ZipReadAhead.Create(archive.Reader, files, verifyOnly: true);
        for (int position = 0; position < files.Count; position++)
        {
            var entry = files[position];
            if (callbacks.IsCancelled()) { report.Cancelled = true; break; }
            int attempt = 0;
            var pw = archive.Password;
            using var saved = callbacks.SavedPasswords.GetEnumerator();
            while (true)
            {
                try
                {
                    void Progress(int n)
                    {
                        done += n;
                        callbacks.Progress(done, total, entry.Path);
                        if (callbacks.IsCancelled()) throw new JobCancelledException();
                        callbacks.WaitIfPaused();
                    }
                    using var prepared = ahead?.Open(position);
                    if (prepared != null) prepared.CopyTo(null, Progress);
                    else archive.Reader.OpenEntry(entry, pw).CopyTo(new NullWriteStream(), progress: Progress);
                    if (pw != null) archive.Password = pw;
                    report.ProcessedFiles++;
                    break;
                }
                catch (ArchiveException e) when (e.Code == ArchiveErrorCode.PasswordRequired || (e.Code == ArchiveErrorCode.WrongPassword && attempt < 5))
                {
                    if (saved.MoveNext()) { pw = saved.Current; continue; }
                    var next = callbacks.AskPassword(entry, attempt);
                    if (next == null) { report.Cancelled = true; break; }
                    pw = next;
                    attempt++;
                }
                catch (JobCancelledException)
                {
                    report.Cancelled = true;
                    break;
                }
                catch (Exception e)
                {
                    report.Errors.Add($"{entry.Path}: {e.Message}");
                    callbacks.Message($"{entry.Path}: {e.Message}", true);
                    break;
                }
            }
            if (report.Cancelled) break;
        }
        return report;
    }
}
