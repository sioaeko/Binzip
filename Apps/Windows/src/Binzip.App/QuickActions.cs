// SPDX-License-Identifier: MIT
// Binzip for Windows - one-shot operations started from Explorer's context menu: extract here
// / smart / to a folder, compress to ZIP or 7Z. Each shows its own progress window.

using Binzip.App.Jobs;
using Binzip.App.Services;
using Binzip.Engine;
using Binzip.Core;

namespace Binzip.App;

public enum ExtractMode { Here, Smart, Folder }

public static class QuickActions
{
    public static void Extract(string path, ExtractMode mode, string? destination = null)
    {
        var settings = Settings.Shared;
        var w = new ProgressWindow(JobKind.Extract, Strings.T("Extracting %@", Path.GetFileName(path)));
        App.Current.Track(w);
        w.Start(cb =>
        {
            Archive a;
            try { a = Archive.Open(path, settings.CodePage, null, (e, n) => cb.AskPassword(e, n), cb.SavedPasswords); }
            catch (Exception e)
            {
                var r = new JobReport();
                r.Errors.Add($"{Path.GetFileName(path)}: {e.Message}");
                return r;
            }
            using (a)
            {
                var bse = destination ?? Path.GetDirectoryName(a.Path)!;
                var dest = mode switch
                {
                    ExtractMode.Here => bse,
                    ExtractMode.Folder => PathSafety.FolderNamedAfter(a.Path, bse),
                    _ => PathSafety.SmartDestination(a.Path, a.Entries, bse),
                };
                var o = new ExtractOptions(dest) { Overwrite = settings.Overwrite, SkipSystemFiles = settings.SkipSystemFiles };
                var report = Extractor.Extract(a, o, cb);
                w.DispatcherQueue.TryEnqueue(() => w.ResultFolder = dest);
                return report;
            }
        }, r =>
        {
            if (r.Ok && settings.OpenFolderAfterExtract && r.OutputPaths.FirstOrDefault() is string d) Shell.ShowInExplorer(d, false);
        });
    }

    public static void ExtractTo(string path)
    {
        var folders = FileDialogs.PickFolders(IntPtr.Zero, Strings.T("Choose a destination folder"), false, Path.GetDirectoryName(path));
        if (folders.Count == 0) return;
        var mode = Settings.Shared.FolderMode switch
        {
            FolderMode.Always => ExtractMode.Folder,
            FolderMode.Never => ExtractMode.Here,
            _ => ExtractMode.Smart,
        };
        Extract(path, mode, folders[0]);
    }

    /// <summary>Output name used by "Compress to ZIP": next to the first item, never overwriting.</summary>
    public static string DefaultArchivePath(IReadOnlyList<string> sources, OutputFormat format)
    {
        var first = sources[0].TrimEnd('\\');
        var dir = Path.GetDirectoryName(first) ?? first;
        var bse = sources.Count == 1
            ? (Directory.Exists(first) ? Path.GetFileName(first) : Path.GetFileNameWithoutExtension(first))
            : Path.GetFileName(dir.TrimEnd('\\'));
        if (string.IsNullOrEmpty(bse)) bse = "Archive";
        return PathSafety.UniquePath(Path.Combine(dir, bse + "." + format.FileExtension()));
    }

    public static void Compress(IReadOnlyList<string> sources, OutputFormat format)
    {
        if (sources.Count == 0) return;
        var settings = Settings.Shared;
        var out_ = DefaultArchivePath(sources, format);
        var o = new CompressOptions { Format = format, Level = settings.DefaultLevel, Encryption = settings.Encryption, SkipSystemFiles = settings.SkipSystemFiles };
        var w = new ProgressWindow(JobKind.Compress, Strings.T("Compressing %@", Path.GetFileName(out_)));
        App.Current.Track(w);
        w.ResultFolder = out_;
        w.Start(cb => Compressor.Create(out_, sources, o, cb), r =>
        {
            if (r.Ok) Shell.ShowInExplorer(r.OutputPaths.FirstOrDefault() ?? out_);
        });
    }
}
