using System.Text;
using Xunit;

namespace Binzip.Engine.Tests;

/// <summary>Creating, extracting, testing and modifying archives through the job layer.</summary>
public sealed class JobTests : IDisposable
{
    readonly string _dir;
    string Src => Path.Combine(_dir, "src");

    public JobTests()
    {
        _dir = TestData.TempDir();
        Directory.CreateDirectory(Path.Combine(Src, "한글 폴더", "깊은"));
        Directory.CreateDirectory(Path.Combine(Src, "empty"));
        File.WriteAllBytes(Path.Combine(Src, "text.txt"), TestData.Text(300_000));
        File.WriteAllBytes(Path.Combine(Src, "한글 폴더", "문서.bin"), TestData.Random(100_000));
        File.WriteAllBytes(Path.Combine(Src, "한글 폴더", "깊은", "mixed.dat"), [.. TestData.Text(5000), .. TestData.Random(3000)]);
        File.WriteAllBytes(Path.Combine(Src, "zero.txt"), []);
        File.SetLastWriteTime(Path.Combine(Src, "text.txt"), new DateTime(2020, 9, 13, 12, 26, 40, DateTimeKind.Local));
    }

    public void Dispose()
    {
        try { Directory.Delete(_dir, true); } catch { }
    }

    static JobCallbacks Cb(string? password) => new() { AskPassword = (_, attempt) => attempt == 0 ? password : null };

    (string Path, Archive Archive) RoundTrip(string name, Action<CompressOptions> configure)
    {
        var o = new CompressOptions();
        configure(o);
        var out_ = Path.Combine(_dir, name);
        var r = Compressor.Create(out_, [Src], o, new JobCallbacks());
        Assert.True(r.Ok, $"{name}: {string.Join("; ", r.Errors)}");
        var cb = Cb(o.Password);
        var first = r.OutputPaths.FirstOrDefault() ?? out_;
        var archive = Archive.Open(first, 0, null, (e, a) => cb.AskPassword(e, a));
        var dest = Path.Combine(_dir, "x-" + name);
        var e = Extractor.Extract(archive, new ExtractOptions(dest), cb);
        Assert.True(e.Ok, $"{name}: {string.Join("; ", e.Errors)}");
        Assert.Equal(TestData.Snapshot(Src).OrderBy(k => k.Key), TestData.Snapshot(Path.Combine(dest, "src")).OrderBy(k => k.Key));
        Assert.True(Extractor.Test(archive, cb).Ok, name);
        return (first, archive);
    }

    void SevenZipCheck(string path, string? password = null)
    {
        var tool = TestData.SevenZip();
        if (tool == null) return;
        var pw = password != null ? new[] { "-p" + password } : ["-p-"];
        Assert.Equal(0, TestData.Run(tool, ["t", path, .. pw]));
        var dest = Path.Combine(_dir, "7z-" + Path.GetFileName(path));
        Assert.Equal(0, TestData.Run(tool, ["x", "-y", "-o" + dest, path, .. pw]));
        if (path.EndsWith(".tar.xz") || path.EndsWith(".tar.gz") || path.EndsWith(".tar.bz2"))
        {
            var tar = Path.Combine(dest, Path.GetFileNameWithoutExtension(path));
            Assert.Equal(0, TestData.Run(tool, "x", "-y", "-o" + dest, tar));
            File.Delete(tar);
        }
        Assert.Equal(TestData.Snapshot(Src).OrderBy(k => k.Key), TestData.Snapshot(Path.Combine(dest, "src")).OrderBy(k => k.Key));
    }

    [Fact]
    public void ZipRoundTrip()
    {
        var (p, a) = RoundTrip("out.zip", o => o.Format = OutputFormat.Zip);
        using (a)
        {
            var text = a.Entries.First(e => e.Path == "src/text.txt");
            Assert.Equal(new DateTime(2020, 9, 13, 12, 26, 40), text.Modified);
            Assert.Equal("Deflate", text.Method);
        }
        SevenZipCheck(p);
    }

    [Fact]
    public void TarFamiliesRoundTrip()
    {
        foreach (var f in new[] { OutputFormat.Tar, OutputFormat.Tgz, OutputFormat.Tbz, OutputFormat.Txz })
        {
            var (p, a) = RoundTrip("out." + f.FileExtension(), o => o.Format = f);
            a.Dispose();
            SevenZipCheck(p);
        }
    }

    [Fact]
    public void EncryptedZip()
    {
        RoundTrip("utf8pw.zip", o => o.Password = "비밀 pw").Archive.Dispose();
        var (p, a) = RoundTrip("aes.zip", o => o.Password = "secret pw");
        a.Dispose();
        SevenZipCheck(p, "secret pw");
    }

    [Fact]
    public void ZipCryptoAndSplit()
    {
        var o = new CompressOptions { Password = "secret", Encryption = ZipEncryption.ZipCrypto, SplitSize = 128 * 1024 };
        var out_ = Path.Combine(_dir, "split.zip");
        var r = Compressor.Create(out_, [Src], o, new JobCallbacks());
        Assert.True(r.Ok, string.Join("; ", r.Errors));
        Assert.True(r.OutputPaths.Count > 1);
        Assert.True(File.Exists(Path.Combine(_dir, "split.z01")));
        using var archive = Archive.Open(Path.Combine(_dir, "split.z01"));
        Assert.Equal(r.OutputPaths.Count, archive.Volumes.Count);
        var dest = Path.Combine(_dir, "xs");
        Assert.True(Extractor.Extract(archive, new ExtractOptions(dest), new JobCallbacks { AskPassword = (_, _) => "secret" }).Ok);
        Assert.Equal(TestData.Snapshot(Src).OrderBy(k => k.Key), TestData.Snapshot(Path.Combine(dest, "src")).OrderBy(k => k.Key));
        SevenZipCheck(out_, "secret");
    }

    [Fact]
    public void SevenZipVariants()
    {
        var (p, a) = RoundTrip("solid.7z", o => o.Format = OutputFormat.SevenZip);
        using (a)
        {
            Assert.Equal("7Z", a.FormatName);
            Assert.True(a.IsSolid);
            var text = a.Entries.First(e => e.Path == "src/text.txt");
            Assert.Equal("LZMA2", text.Method);
            Assert.Equal(new DateTime(2020, 9, 13, 12, 26, 40), text.Modified);
            Assert.True(a.Entries.First(e => e.Path == "src/empty").IsDirectory);
            Assert.Equal(0, a.Entries.First(e => e.Path == "src/zero.txt").Size);
        }
        SevenZipCheck(p);

        (p, a) = RoundTrip("nonsolid.7z", o => { o.Format = OutputFormat.SevenZip; o.Solid = false; o.Level = 9; });
        Assert.False(a.IsSolid);
        a.Dispose();
        SevenZipCheck(p);

        (p, a) = RoundTrip("store.7z", o => { o.Format = OutputFormat.SevenZip; o.Level = 0; });
        Assert.Equal("Copy", a.Entries.First(e => e.Path == "src/text.txt").Method);
        a.Dispose();
        SevenZipCheck(p);
    }

    [Fact]
    public void SevenZipEncrypted()
    {
        var (p, a) = RoundTrip("aes.7z", o => { o.Format = OutputFormat.SevenZip; o.Password = "비밀 pw"; });
        Assert.True(a.IsEncrypted);
        a.Dispose();
        SevenZipCheck(p, "비밀 pw");

        (p, a) = RoundTrip("aes-header.7z", o => { o.Format = OutputFormat.SevenZip; o.Password = "secret"; o.EncryptHeaders = true; o.Solid = false; });
        a.Dispose();
        Assert.True(new SevenZipReader(new FileSource(p), "secret").HeaderEncrypted);
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => new SevenZipReader(new FileSource(p))));
        Assert.Throws<ArchiveException>(() => new SevenZipReader(new FileSource(p), "wrong"));
        // the file list must not be readable without the password
        Assert.True(File.ReadAllBytes(p).AsSpan().IndexOf(Encoding.Unicode.GetBytes("text.txt")) < 0);
        SevenZipCheck(p, "secret");
    }

    [Fact]
    public void SevenZipSplit()
    {
        var (p, a) = RoundTrip("split.7z", o => { o.Format = OutputFormat.SevenZip; o.Level = 0; o.SplitSize = 128 * 1024; });
        Assert.Equal("split.7z.001", Path.GetFileName(p));
        Assert.True(a.Volumes.Count > 1);
        a.Dispose();
        SevenZipCheck(p);
    }

    [Fact]
    public void SingleFileFormats()
    {
        var file = Path.Combine(Src, "text.txt");
        foreach (var f in new[] { OutputFormat.Gz, OutputFormat.Bz2, OutputFormat.Xz })
        {
            var o = new CompressOptions { Format = f };
            var out_ = Path.Combine(_dir, "text.txt." + f.FileExtension());
            Assert.True(Compressor.Create(out_, [file], o, new JobCallbacks()).Ok);
            using (var a = Archive.Open(out_))
            {
                Assert.Equal(["text.txt"], a.Entries.Select(e => e.Path).ToArray());
                Assert.Equal(File.ReadAllBytes(file), a.Reader.OpenEntry(a.Entries[0], null).ReadAll());
            }
            Assert.False(Compressor.Create(Path.Combine(_dir, "bad." + f.FileExtension()), [Src], o, new JobCallbacks()).Ok);
        }
    }

    [Fact]
    public void Modify()
    {
        var (p, a) = RoundTrip("mod.zip", o => o.Format = OutputFormat.Zip);
        var extra = Path.Combine(_dir, "added.txt");
        File.WriteAllText(extra, "new");
        var r = ArchiveEditor.Modify(a, [extra], "src", ["src/한글 폴더"]);
        Assert.True(r.Ok, string.Join("; ", r.Errors));
        using var b = Archive.Open(p);
        var paths = b.Entries.Select(e => e.Path).ToHashSet();
        Assert.Contains("src/added.txt", paths);
        Assert.Contains("src/text.txt", paths);
        Assert.DoesNotContain(paths, x => x.StartsWith("src/한글 폴더"));
        Assert.True(Extractor.Test(b, new JobCallbacks()).Ok);
    }

    [Fact]
    public void OverwritePoliciesAndSelection()
    {
        var (_, archive) = RoundTrip("ow.zip", o => o.Format = OutputFormat.Zip);
        using var _a = archive;
        var dest = Path.Combine(_dir, "ow");
        Extractor.Extract(archive, new ExtractOptions(dest), new JobCallbacks());
        var txt = Path.Combine(dest, "src", "text.txt");
        File.WriteAllText(txt, "local");

        int asks = 0;
        var cb = new JobCallbacks { AskOverwrite = (_, _) => { asks++; return OverwriteDecision.SkipAll; } };
        Assert.True(Extractor.Extract(archive, new ExtractOptions(dest), cb).Ok);
        Assert.Equal(1, asks);
        Assert.Equal("local", File.ReadAllText(txt));

        Assert.True(Extractor.Extract(archive, new ExtractOptions(dest) { Overwrite = OverwritePolicy.Rename }, new JobCallbacks()).Ok);
        Assert.True(File.Exists(Path.Combine(dest, "src", "text (2).txt")));

        var folder = archive.Entries.First(e => e.Path == "src/한글 폴더");
        var sel = new ExtractOptions(Path.Combine(_dir, "sel")) { Entries = [folder], StripPrefix = "src" };
        Assert.True(Extractor.Extract(archive, sel, new JobCallbacks()).Ok);
        Assert.True(File.Exists(Path.Combine(_dir, "sel", "한글 폴더", "문서.bin")));
    }

    [Fact]
    public void ZipSlipIsBlocked()
    {
        var out_ = Path.Combine(_dir, "evil.zip");
        var w = new ZipWriter(out_);
        foreach (var name in new[] { "../escape.txt", "ok.txt", "a/../../escape2.txt" })
            w.AddStream(name, 4, DateTime.Now, () => new MemoryReadStream("evil"u8.ToArray()));
        w.Finish();
        using var archive = Archive.Open(out_);
        var dest = Path.Combine(_dir, "inner", "out");
        var r = Extractor.Extract(archive, new ExtractOptions(dest), new JobCallbacks());
        Assert.True(File.Exists(Path.Combine(dest, "ok.txt")));
        Assert.False(File.Exists(Path.Combine(_dir, "inner", "escape.txt")));
        Assert.False(File.Exists(Path.Combine(_dir, "escape2.txt")));
        Assert.Equal(2, r.Warnings.Count);
    }

    [Fact]
    public void SmartDestination()
    {
        var a = new ArchiveEntry(0, "top", true, 0, 0);
        var b = new ArchiveEntry(1, "top/f.txt", false, 1, 1);
        Assert.Equal(@"C:\out", PathSafety.SmartDestination(@"C:\x\arc.zip", [a, b], @"C:\out"));
        a.Path = "a.txt"; b.Path = "b.txt";
        Assert.Equal(@"C:\out\arc", PathSafety.SmartDestination(@"C:\x\arc.tar.gz", [a, b], @"C:\out"));
    }

    [Fact]
    public void OpenAllFixtures()
    {
        string[] names = ["py_deflate.zip", "7z_lzma2.7z", "tree.tar.xz", "tree.tar.bz2", "gnu.tar", "text.txt.xz", "text.txt.bz2",
                          "text.txt.gz", "text.txt.lzma", "split.7z.003", "alz/normal.alz", "alz/split_store.a01", "egg/lzma_simple.egg"];
        foreach (var n in names)
        {
            using var a = Archive.Open(TestData.Fixture(n));
            Assert.NotEmpty(a.Entries);
            Assert.True(Extractor.Test(a, new JobCallbacks()).Ok, n);
        }
    }

    [Fact]
    public void FormatNames()
    {
        Assert.Equal(OutputFormat.SevenZip, OutputFormats.Parse("7z"));
        Assert.Equal(OutputFormat.Txz, OutputFormats.Parse("tar.xz"));
        Assert.Equal(OutputFormat.Xz, OutputFormats.Parse("XZ"));
        Assert.Equal(OutputFormat.Txz, OutputFormats.ForPath(@"C:\a\b.tar.xz"));
        Assert.Equal(OutputFormat.Txz, OutputFormats.ForPath(@"C:\a\b.txz"));
        Assert.Equal(OutputFormat.SevenZip, OutputFormats.ForPath(@"C:\a\b.7z"));
    }
}
