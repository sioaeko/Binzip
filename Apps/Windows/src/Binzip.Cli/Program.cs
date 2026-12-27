// SPDX-License-Identifier: MIT
// binzip - command line front end for the BinzipEngine engine.

using System.Globalization;
using System.Text;
using Binzip.Engine;

namespace Binzip.Cli;

static class Program
{
    enum Exit { Ok = 0, Warnings = 1, Errors = 2, Cancelled = 3, Usage = 7 }

    static void Err(string s) => Console.Error.WriteLine(s);

    // Redraw the progress line in place only on a console; redirected output gets plain lines.
    static readonly bool Interactive = !Console.IsErrorRedirected;
    static readonly string ClearLine = Interactive ? "\r\u001b[K" : "";

    static void Usage() => Console.WriteLine($"""
        Binzip {typeof(Program).Assembly.GetName().Version?.ToString(3)}

        Usage: binzip <command> [switches] <archive> [files...]

        Commands:
          x     extract with full paths
          e     extract without folders
          a     add files (creates the archive if it does not exist)
          d     delete files or folders from an archive
          l     list contents
          t     test integrity

        Switches:
          -o:<dir>       output folder
          -target:auto   smart folder: a new folder unless the archive has a single top-level item
          -target:name   always extract into a folder named after the archive
          -p:<password>  password
          -y | -aoa      overwrite all      -aos  skip existing      -aou  rename extracted files
          -cp:<cp>       code page for names: auto, utf8, 949, 932, 936, 950, 437 ...
          -fmt:<fmt>     zip, 7z, tar, tgz, tbz, txz, gz, bz2, xz (default: from the file name, else zip)
          -l:<0-9>       compression level (default 6)
          -enc:<m>       zip encryption: aes256 (default), aes128, zipcrypto
          -ms:off        7z: compress each file on its own (non-solid)
          -mhe           7z: also encrypt file names (needs -p)
          -v:<size>      split into volumes, e.g. -v:100m, -v:4g
          -q             quiet

        Reads: ZIP (incl. ZIP64, split, AES, ZipCrypto), 7Z (incl. AES, BCJ/BCJ2, PPMd), RAR (RAR5, 2.9-4.x),
               ALZ, EGG, TAR, TGZ/TBZ/TXZ, GZ, BZ2, XZ, LZMA and .001 split archives.
        Writes: ZIP, 7Z (LZMA2, AES-256), TAR, TGZ, TBZ, TXZ, GZ, BZ2, XZ.
        """);

    static string? ReadSecret(string prompt)
    {
        Console.Error.Write(prompt);
        if (Console.IsInputRedirected) return Console.ReadLine();
        var sb = new StringBuilder();
        while (true)
        {
            var k = Console.ReadKey(true);
            if (k.Key == ConsoleKey.Enter) break;
            if (k.Key == ConsoleKey.Backspace) { if (sb.Length > 0) sb.Length--; continue; }
            if (k.Key == ConsoleKey.Escape) { Console.Error.WriteLine(); return null; }
            if (!char.IsControl(k.KeyChar)) sb.Append(k.KeyChar);
        }
        Console.Error.WriteLine();
        return sb.ToString();
    }

    static long? ParseSize(string s)
    {
        var t = s.ToLowerInvariant();
        double mul = 1;
        if (t.EndsWith('k')) { mul = 1024; t = t[..^1]; }
        else if (t.EndsWith('m')) { mul = 1 << 20; t = t[..^1]; }
        else if (t.EndsWith('g')) { mul = 1 << 30; t = t[..^1]; }
        return double.TryParse(t, NumberStyles.Float, CultureInfo.InvariantCulture, out var v) ? (long)(v * mul) : null;
    }

    static string Human(long n)
    {
        string[] u = ["B", "KB", "MB", "GB", "TB"];
        double v = n;
        int i = 0;
        while (v >= 1024 && i < u.Length - 1) { v /= 1024; i++; }
        return i == 0 ? $"{n} B" : v.ToString("0.0", CultureInfo.InvariantCulture) + " " + u[i];
    }

    static int Main(string[] argv)
    {
        Console.OutputEncoding = Encoding.UTF8;
        if (!Console.IsInputRedirected) Console.InputEncoding = Encoding.UTF8;
        var args = argv.ToList();
        if (args.Count == 0) { Usage(); return (int)Exit.Usage; }
        var command = args[0].ToLowerInvariant();
        if (command is "-h" or "--help" or "help" or "/?") { Usage(); return 0; }
        args.RemoveAt(0);

        string? outDir = null;
        string target = "";
        string? password = null;
        var overwrite = OverwritePolicy.Ask;
        int codePage = 0;
        var compress = new CompressOptions();
        bool formatGiven = false;
        bool quiet = false;
        var positional = new List<string>();

        foreach (var a in args)
        {
            if (!a.StartsWith('-') || a.Length < 2) { positional.Add(a); continue; }
            var body = a[1..];
            int colon = body.IndexOf(':');
            var key = (colon >= 0 ? body[..colon] : body).ToLowerInvariant();
            var value = colon >= 0 ? body[(colon + 1)..] : "";
            switch (key)
            {
                case "o": outDir = value; break;
                case "target": target = value.ToLowerInvariant(); break;
                case "p": password = value; compress.Password = value; break;
                case "y":
                case "aoa": overwrite = OverwritePolicy.Overwrite; break;
                case "aos": overwrite = OverwritePolicy.Skip; break;
                case "aou": overwrite = OverwritePolicy.Rename; break;
                case "cp":
                    codePage = value.ToLowerInvariant() switch
                    {
                        "" or "auto" => 0,
                        "utf8" or "utf-8" => 65001,
                        "kor" => 949,
                        "jpn" => 932,
                        var v => int.TryParse(v.Replace("cp", ""), out var n) ? n : 0,
                    };
                    break;
                case "fmt":
                    if (OutputFormats.Parse(value) is not OutputFormat f) { Err($"Unknown format: {value}"); return (int)Exit.Usage; }
                    compress.Format = f;
                    formatGiven = true;
                    break;
                case "l": compress.Level = Math.Clamp(int.TryParse(value, out var l) ? l : 6, 0, 9); break;
                case "enc":
                    compress.Encryption = value.ToLowerInvariant() switch
                    {
                        "zipcrypto" => ZipEncryption.ZipCrypto,
                        "aes128" => ZipEncryption.Aes128,
                        _ => ZipEncryption.Aes256,
                    };
                    break;
                case "ms": compress.Solid = value.ToLowerInvariant() is not ("off" or "-" or "0" or "false"); break;
                case "mhe": compress.EncryptHeaders = value.ToLowerInvariant() is not ("off" or "-" or "0" or "false"); break;
                case "v":
                    if (ParseSize(value) is not long s) { Err($"Bad size: {value}"); return (int)Exit.Usage; }
                    compress.SplitSize = s;
                    break;
                case "q": quiet = true; break;
                default:
                    Err($"Unknown switch: {a}");
                    return (int)Exit.Usage;
            }
        }

        if (positional.Count == 0) { Err("Missing archive name."); return (int)Exit.Usage; }
        var archivePath = Path.GetFullPath(positional[0]);
        positional.RemoveAt(0);

        bool givenPasswordUsed = false;
        var lastPrint = DateTime.MinValue;
        var lastItem = "";
        var callbacks = new JobCallbacks
        {
            Progress = (done, total, item) =>
            {
                if (quiet) return;
                if (item != lastItem && item.Length > 0)
                {
                    lastItem = item;
                    Console.Error.Write($"{ClearLine}  {item}\n");
                }
                if (Interactive && total > 0 && (DateTime.Now - lastPrint).TotalSeconds > 0.2)
                {
                    lastPrint = DateTime.Now;
                    Console.Error.Write($"{ClearLine}  {done * 100 / Math.Max(total, 1)}%  {Human(done)} / {Human(total)}");
                }
            },
            AskPassword = (entry, attempt) =>
            {
                if (password != null && !givenPasswordUsed) { givenPasswordUsed = true; return password; }
                if (attempt > 0) Err("\rWrong password.");
                var what = entry?.Path ?? Path.GetFileName(archivePath);
                var pw = ReadSecret($"Password for {what}: ");
                return string.IsNullOrEmpty(pw) ? null : pw;
            },
            AskOverwrite = (_, existing) =>
            {
                while (true)
                {
                    Console.Error.Write($"\nFile exists: {existing}\n[y]es [n]o [A]lways [N]ever [r]ename [R]ename all [q]uit? ");
                    switch (Console.ReadLine() ?? "q")
                    {
                        case "y": return OverwriteDecision.Overwrite;
                        case "n": return OverwriteDecision.Skip;
                        case "A": return OverwriteDecision.OverwriteAll;
                        case "N": return OverwriteDecision.SkipAll;
                        case "r": return OverwriteDecision.Rename;
                        case "R": return OverwriteDecision.RenameAll;
                        case "q": return OverwriteDecision.Cancel;
                    }
                }
            },
            Message = (text, isError) => Err($"{ClearLine}{(isError ? "ERROR" : "WARNING")}: {text}"),
        };
        Console.CancelKeyPress += (_, e) =>
        {
            e.Cancel = true;
            callbacks.IsCancelled = () => true;
        };

        int Finish(JobReport r)
        {
            if (!quiet) Console.Error.Write(ClearLine);
            if (r.Cancelled) { Err("Cancelled."); return (int)Exit.Cancelled; }
            if (r.Errors.Count > 0) { Err($"{r.Errors.Count} error(s)."); return (int)Exit.Errors; }
            if (r.Warnings.Count > 0) { Err($"Done with {r.Warnings.Count} warning(s)."); return (int)Exit.Warnings; }
            Err("Everything is OK.");
            return (int)Exit.Ok;
        }

        Archive? OpenArchive()
        {
            try
            {
                var a = Archive.Open(archivePath, codePage, password, (e, n) => callbacks.AskPassword(e, n));
                a.Password ??= password;
                return a;
            }
            catch (Exception e)
            {
                Err($"Cannot open {archivePath}: {e.Message}");
                return null;
            }
        }

        switch (command)
        {
            case "l":
                {
                    using var a = OpenArchive();
                    if (a == null) return (int)Exit.Errors;
                    Console.WriteLine($"Archive: {a.Path}");
                    Console.WriteLine($"Format:  {a.FormatName}{(a.IsSolid ? " (solid)" : "")}{(a.IsEncrypted ? " (encrypted)" : "")}{(a.Volumes.Count > 1 ? $", {a.Volumes.Count} volumes" : "")}");
                    if (a.CodePage != 0 && a.CodePage != 65001) Console.WriteLine($"Names:   code page {a.CodePage}");
                    if (!string.IsNullOrEmpty(a.Comment)) Console.WriteLine($"Comment: {a.Comment}");
                    Console.WriteLine();
                    Console.WriteLine("   Date      Time          Size      Packed  Attr  Method            Name");
                    Console.WriteLine("------------------- ----------- ----------- ----- ----------------- ----------------");
                    int files = 0, dirs = 0;
                    long size = 0;
                    foreach (var e in a.Entries)
                    {
                        var date = e.Modified?.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture) ?? new string(' ', 19);
                        var attr = (e.IsDirectory ? "D" : ".") + (e.IsEncrypted ? "*" : ".") + (e.IsSymlink ? "L" : ".") + "..";
                        var s = e.IsDirectory ? "" : e.Size.ToString(CultureInfo.InvariantCulture);
                        var p = e.CompressedSize >= 0 && !e.IsDirectory ? e.CompressedSize.ToString(CultureInfo.InvariantCulture) : "";
                        var m = e.Method.Length > 17 ? e.Method[..17] : e.Method.PadRight(17);
                        Console.WriteLine($"{date} {s,11} {p,11} {attr} {m} {e.Path}{(e.IsDirectory ? "/" : "")}");
                        if (e.IsDirectory) dirs++;
                        else { files++; size += Math.Max(0, e.Size); }
                    }
                    Console.WriteLine("------------------- ----------- ----------- ----- ----------------- ----------------");
                    Console.WriteLine($"{new string(' ', 19)} {size,11}                                     {files} files, {dirs} folders");
                    return 0;
                }

            case "t":
                {
                    using var a = OpenArchive();
                    if (a == null) return (int)Exit.Errors;
                    if (!quiet) Err($"Testing {Path.GetFileName(a.Path)} ({a.FormatName})");
                    return Finish(Extractor.Test(a, callbacks));
                }

            case "x":
            case "e":
                {
                    using var a = OpenArchive();
                    if (a == null) return (int)Exit.Errors;
                    var bse = Path.GetFullPath(outDir ?? Environment.CurrentDirectory);
                    if (target == "auto") bse = PathSafety.SmartDestination(a.Path, a.Entries, bse);
                    else if (target == "name") bse = PathSafety.FolderNamedAfter(a.Path, bse);
                    var o = new ExtractOptions(bse) { Overwrite = overwrite, Flatten = command == "e" };
                    if (positional.Count > 0)
                    {
                        var wanted = positional.Select(ArchivePaths.Normalize).ToList();
                        var entries = a.Entries.Where(e => wanted.Any(w => e.Path == w || e.Path.StartsWith(w + "/", StringComparison.Ordinal))).ToList();
                        if (entries.Count == 0) { Err("No matching files in archive."); return (int)Exit.Errors; }
                        o.Entries = entries;
                    }
                    if (!quiet) Err($"Extracting {Path.GetFileName(a.Path)} -> {bse}");
                    return Finish(Extractor.Extract(a, o, callbacks));
                }

            case "a":
                {
                    if (positional.Count == 0) { Err("Nothing to add."); return (int)Exit.Usage; }
                    var sources = positional.Select(Path.GetFullPath).ToList();
                    var path = archivePath;
                    if (!formatGiven) compress.Format = OutputFormats.ForPath(path) ?? OutputFormat.Zip;
                    if (OutputFormats.ForPath(path) == null) path += "." + compress.Format.FileExtension();
                    if (File.Exists(path))
                    {
                        Archive a;
                        try { a = Archive.Open(path, 0, password, (e, n) => callbacks.AskPassword(e, n)); }
                        catch (Exception e) { Err($"Cannot open {path}: {e.Message}"); return (int)Exit.Errors; }
                        if (!quiet) Err($"Updating {Path.GetFileName(path)}");
                        using (a) return Finish(ArchiveEditor.Modify(a, sources, "", null, compress, callbacks));
                    }
                    if (!quiet) Err($"Creating {Path.GetFileName(path)} ({compress.Format.DisplayName()})");
                    return Finish(Compressor.Create(path, sources, compress, callbacks));
                }

            case "d":
                {
                    if (positional.Count == 0) { Err("Nothing to delete."); return (int)Exit.Usage; }
                    using var a = OpenArchive();
                    if (a == null) return (int)Exit.Errors;
                    return Finish(ArchiveEditor.Modify(a, [], "", positional, compress, callbacks));
                }

            default:
                Err($"Unknown command: {command}");
                Usage();
                return (int)Exit.Usage;
        }
    }
}
