using System.Text;
using Xunit;

namespace Binzip.Engine.Tests;

/// <summary>Reads files produced by independent tools (Python, bsdtar, 7-Zip, ALZip, RAR).</summary>
public class InteropTests
{
    internal static readonly byte[] Text = TestData.FixtureBytes("text.txt");
    internal static readonly byte[] RandomBytes = TestData.FixtureBytes("random.bin");
    internal static readonly byte[] Korean = TestData.FixtureBytes("korean.txt");

    [Fact]
    public void BZip2()
    {
        Assert.Equal(Text, new BZip2DecodeStream(TestData.Stream("text.txt.bz2")).ReadAll());
        Assert.Equal(Text[..5000], new BZip2DecodeStream(TestData.Stream("multi.txt.bz2")).ReadAll());
    }

    [Fact]
    public void Gzip()
    {
        Assert.Equal(Text, new GzipDecodeStream(TestData.Stream("text.txt.gz")).ReadAll());
        Assert.Equal(Text[..5000], new GzipDecodeStream(TestData.Stream("multi.txt.gz")).ReadAll());
    }

    [Fact]
    public void Xz()
    {
        foreach (var name in new[] { "text.txt.xz", "crc32.txt.xz", "sha256.txt.xz" })
            Assert.Equal(Text, new XzDecodeStream(TestData.Stream(name)).ReadAll());
        Assert.Equal(Text[..9000], new XzDecodeStream(TestData.Stream("multi.txt.xz")).ReadAll());
        Assert.Equal(TestData.FixtureBytes("x86.bin"), new XzDecodeStream(TestData.Stream("x86.bin.xz")).ReadAll());
        Assert.Equal(RandomBytes, new XzDecodeStream(TestData.Stream("delta.bin.xz")).ReadAll());
    }

    [Fact]
    public void LzmaAloneFile() => Assert.Equal(Text, LzmaAlone.Open(TestData.Stream("text.txt.lzma")).ReadAll());

    internal static void CheckTree(IArchiveFormatReader reader, string? password = null)
    {
        var paths = reader.Entries.Select(e => e.Path).ToHashSet();
        Assert.Contains("tree/text.txt", paths);
        byte[] Content(string p)
        {
            var e = reader.Entries.FirstOrDefault(x => x.Path == p) ?? throw new Xunit.Sdk.XunitException($"missing {p} in {string.Join(", ", paths)}");
            return reader.OpenEntry(e, password).ReadAll();
        }
        Assert.Equal(Text, Content("tree/text.txt"));
        Assert.Equal(RandomBytes, Content("tree/sub/random.bin"));
        Assert.Equal(Korean, Content("tree/sub/깊은 폴더/한글.txt"));
        Assert.Empty(Content("tree/zero.txt"));
    }

    [Fact]
    public void ZipFromPython()
    {
        foreach (var name in new[] { "py_deflate.zip", "py_stored.zip", "py_bzip2.zip", "py_lzma.zip" })
        {
            var r = new ZipReader(new FileSource(TestData.Fixture(name)));
            CheckTree(r);
            Assert.Contains(r.Entries, e => e.Path == "tree/empty" && e.IsDirectory);
        }
    }

    [Fact]
    public void ZipFrom7Zip()
    {
        CheckTree(new ZipReader(new FileSource(TestData.Fixture("7z_zip_deflate64.zip"))));
        CheckTree(new ZipReader(new FileSource(TestData.Fixture("7z_zip_aes.zip"))), "secret");
    }

    [Fact]
    public void ZipEncryptedByBsdtar()
    {
        var zc = new ZipReader(new FileSource(TestData.Fixture("zipcrypto.zip")));
        CheckTree(zc, "secret");
        var e = zc.Entries.First(x => x.Path == "tree/text.txt");
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => zc.OpenEntry(e, null)));
        Assert.Throws<ArchiveException>(() => zc.OpenEntry(e, "wrong").ReadAll());

        var aes = new ZipReader(new FileSource(TestData.Fixture("aes256.zip")));
        CheckTree(aes, "비밀번호");
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => aes.OpenEntry(aes.Entries.First(x => x.Path == "tree/text.txt"), "nope")));
    }

    [Fact]
    public void LegacyCp949Zip()
    {
        var r = new ZipReader(new FileSource(TestData.Fixture("cp949.zip")));
        Assert.Equal(949, r.CodePage);
        CheckTree(r);
    }

    [Fact]
    public void Tar()
    {
        foreach (var name in new[] { "ustar.tar", "gnu.tar", "pax.tar" })
        {
            var src = new FileSource(TestData.Fixture(name));
            var r = new TarReader(src, null, () => src.Stream(0));
            CheckTree(r);
            if (name != "ustar.tar") Assert.Contains(r.Entries, e => e.Path.EndsWith("/file.txt") && e.Path.Length > 100);
        }
    }

    [Fact]
    public void CompressedTar()
    {
        var cases = new (string Name, string Comp, Func<IReadStream, IReadStream> Make)[]
        {
            ("tree.tar.gz", "gz", s => new GzipDecodeStream(s)),
            ("tree.tar.bz2", "bz2", s => new BZip2DecodeStream(s)),
            ("tree.tar.xz", "xz", s => new XzDecodeStream(s)),
        };
        foreach (var (name, comp, make) in cases)
        {
            var src = new FileSource(TestData.Fixture(name));
            CheckTree(new TarReader(src, comp, () => make(src.Stream(0))));
        }
    }
}

public class SevenZipTests
{
    static SevenZipReader Reader(string name, string? password = null) => new(new FileSource(TestData.Fixture(name)), password);

    [Fact]
    public void Methods()
    {
        foreach (var name in new[] { "7z_lzma2.7z", "7z_lzma.7z", "7z_bzip2.7z", "7z_deflate.7z", "7z_copy.7z", "7z_nonsolid.7z", "7z_bcj.7z" })
        {
            var r = Reader(name);
            InteropTests.CheckTree(r);
            Assert.Contains(r.Entries, e => e.Path == "tree/empty" && e.IsDirectory);
        }
        Assert.True(Reader("7z_lzma2.7z").IsSolid);
        Assert.False(Reader("7z_nonsolid.7z").IsSolid);
    }

    [Fact]
    public void Bcj2()
    {
        var r = Reader("7z_bcj2.7z");
        Assert.Equal(TestData.FixtureBytes("x86.bin"), r.OpenEntry(r.Entries[0], null).ReadAll());
    }

    [Fact]
    public void Encrypted()
    {
        var r = Reader("7z_aes.7z");
        Assert.True(r.IsEncrypted);
        var e = r.Entries.First(x => x.Path == "tree/text.txt");
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => r.OpenEntry(e, null)));
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => r.OpenEntry(e, "wrong").ReadAll()));
        InteropTests.CheckTree(r, "secret");
    }

    [Fact]
    public void EncryptedHeader()
    {
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => Reader("7z_aes_header.7z")));
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => Reader("7z_aes_header.7z", "bad")));
        var r = Reader("7z_aes_header.7z", "secret");
        Assert.True(r.HeaderEncrypted);
        InteropTests.CheckTree(r, "secret");
    }

    [Fact]
    public void SplitVolumes()
    {
        var parts = Enumerable.Range(1, 6).Select(i => (IRandomAccessSource)new FileSource(TestData.Fixture($"split.7z.{i:000}"))).ToList();
        InteropTests.CheckTree(new SevenZipReader(new MultiFileSource(parts)));
    }

    [Fact]
    public void RandomAccessOrder()
    {
        var r = Reader("7z_lzma2.7z");
        foreach (var e in r.Entries.Where(x => !x.IsDirectory).Reverse()) r.OpenEntry(e, null).ReadAll();
    }

    [Fact]
    public void Ppmd()
    {
        foreach (var name in new[] { "ppmd.7z", "ppmd_small.7z", "ppmd_o2.7z" })
        {
            using var a = Archive.Open(TestData.Fixture(name));
            Assert.Contains(a.Entries, e => e.Method.Contains("PPMd"));
            var r = Extractor.Test(a, new JobCallbacks());
            Assert.True(r.Ok, $"{name}: {string.Join("; ", r.Errors)}");
            Assert.Equal(4, r.ProcessedFiles);
        }
    }
}

public class AlzTests
{
    static AlzReader Open(string name) => new(AlzReader.VolumeSource(TestData.Fixture($"alz/{name}")));

    static Dictionary<string, int> ReadAll(AlzReader r, string? password = null)
        => r.Entries.Where(e => !e.IsDirectory).ToDictionary(e => e.Path, e => r.OpenEntry(e, password).ReadAll().Length);

    [Fact]
    public void Deflate()
    {
        Assert.Equal(new Dictionary<string, int> { ["text.txt"] = 9000 }, ReadAll(Open("deflate_pure.alz")));
        Assert.Equal(new Dictionary<string, int> { ["empty.txt"] = 0, ["precompressed.gz"] = 95, ["prog.sys"] = 2060, ["random.bin"] = 4096, ["text.txt"] = 3150 },
                     ReadAll(Open("deflate_empty.alz")));
    }

    [Fact]
    public void BZip2Variant()
    {
        Assert.Equal(new Dictionary<string, int> { ["a.txt"] = 2340, ["b.txt"] = 2160 }, ReadAll(Open("bzip2.alz")));
        Assert.Equal(new Dictionary<string, int> { ["text.txt"] = 3600 }, ReadAll(Open("bzip2_dlz.alz")));
    }

    [Fact]
    public void DirectoriesAndKoreanNames()
    {
        var tree = Open("dir_tree.alz");
        Assert.Contains(tree.Entries, e => e.Path == "work/tree/empty_folder" && e.IsDirectory);
        ReadAll(tree);
        var r = Open("normal.alz");
        Assert.Equal(949, r.CodePage);
        Assert.Contains(r.Entries, e => e.Path == "한글파일.txt");
        Assert.Equal(131_364, ReadAll(r)["large.txt"]);
        ReadAll(Open("low.alz"));
    }

    [Fact]
    public void Encrypted()
    {
        var r = Open("enc_deflate.alz");
        Assert.True(((IArchiveFormatReader)r).IsEncrypted);
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => ReadAll(r)));
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => ReadAll(r, "wrong")));
        Assert.Equal(new Dictionary<string, int> { ["a.txt"] = 3150, ["b.bin"] = 512 }, ReadAll(r, "test1234"));
        Assert.Equal(new Dictionary<string, int> { ["text.txt"] = 3600 }, ReadAll(Open("enc_store.alz"), "test1234"));
    }

    [Fact]
    public void SplitVolumes()
    {
        var r = Open("split_store.alz");
        var sizes = ReadAll(r);
        Assert.Equal(r.Entries.Count(e => !e.IsDirectory), sizes.Count);
        Assert.Equal(40000, sizes["part0.bin"]);
        Assert.Equal(40000, sizes["part3.bin"]);
    }
}

public class EggTests
{
    static EggReader Open(string name) => new(EggReader.VolumeSource(TestData.Fixture($"egg/{name}")));

    static Dictionary<string, byte[]> Contents(EggReader r, string? password = null)
        => r.Entries.Where(e => !e.IsDirectory).ToDictionary(e => e.Path, e => r.OpenEntry(e, password).ReadAll());

    [Fact]
    public void Basic()
    {
        var posix = Contents(Open("posix_small.egg"));
        Assert.Equal(["posix.txt"], posix.Keys.ToArray());
        Assert.Equal(17, posix["posix.txt"].Length);
        var dirs = Open("directories.egg");
        Assert.Equal(["dir1/dir2/dir3/test.txt"], dirs.Entries.Select(e => e.Path).ToArray());
        Contents(dirs);
        Contents(Open("extattr.egg"));
        Contents(Open("lorem_short_readonlyhidden.egg"));
    }

    [Fact]
    public void Lzma()
    {
        var c = Contents(Open("lzma_simple.egg"));
        Assert.Equal(15, c["test.txt"].Length);
        Assert.Equal(34446, c["lorem_ipsum.txt"].Length);
    }

    [Fact]
    public void KoreanLocaleName()
    {
        var r = Open("small_kor.egg");
        Assert.Single(r.Entries);
        Assert.DoesNotContain('�', r.Entries[0].Path);
        Contents(r);
    }

    [Fact]
    public void Comments()
    {
        Assert.Equal("Global comment", Open("globalcomment.egg").Comment);
        Assert.Equal("This file is encrypted using ZIP.", Open("lorem_long_zipEnc.egg").Entries[0].Comment);
    }

    [Fact]
    public void Encryption()
    {
        foreach (var name in new[] { "lorem_long_zipEnc.egg", "lorem_long_aes128.egg", "lorem_long_aes256.egg", "globalencrypt.egg" })
        {
            var r = Open(name);
            Assert.True(((IArchiveFormatReader)r).IsEncrypted, name);
            Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => Contents(r)));
            Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => Contents(r, "nope")));
            Assert.NotEmpty(Contents(r, "password12345!"));
        }
    }

    [Fact]
    public void LeaEncryption()
    {
        foreach (var name in new[] { "lorem_long_store_lea128.egg", "lorem_long_store_lea256.egg" })
        {
            var r = Open(name);
            Assert.Contains("LEA", r.Entries[0].Method);
            Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => Contents(r, "nope")));
            Assert.Equal(15238, Contents(r, "password12345!")["lorem_ipsum_long.txt"].Length);
        }
    }

    [Fact]
    public void UnsupportedMethodsReportClearly()
        => Assert.Equal(ArchiveErrorCode.UnsupportedMethod, TestData.Code(() => Contents(Open("azoshort_txt.egg"))));
}

public class RarTests
{
    const string Password = "test1234";
    static string Url(string name) => TestData.Fixture($"rar/{name}");
    static Archive Open(string name, string? password = null) => Archive.Open(Url(name), 0, password);

    static readonly Dictionary<string, byte[]> Expected = new()
    {
        ["text.txt"] = InteropTests.Text,
        ["random.bin"] = InteropTests.RandomBytes,
        ["x86.bin"] = TestData.FixtureBytes("x86.bin"),
        ["tree/한글.txt"] = InteropTests.Korean,
        ["tree/sub/small.txt"] = InteropTests.Text[..3000],
        ["tree/sub/deeper/tail.bin"] = InteropTests.RandomBytes[..777],
        ["tree/empty.txt"] = [],
        ["links/target.txt"] = "link target\n"u8.ToArray(),
    };

    static readonly string[] TreeFiles = ["tree/한글.txt", "tree/sub/small.txt", "tree/sub/deeper/tail.bin", "tree/empty.txt"];

    static Dictionary<string, byte[]> ReadAll(Archive a, string? password = null, bool reversed = false)
    {
        var files = a.Entries.Where(e => !e.IsDirectory).ToList();
        if (reversed) files.Reverse();
        var out_ = new Dictionary<string, byte[]>();
        foreach (var e in files) out_[e.Path] = a.Reader.OpenEntry(e, password).ReadAll();
        return out_;
    }

    static JobCallbacks Callbacks(string? password) => new() { AskPassword = (_, attempt) => attempt == 0 ? password : null };

    static void AssertContent(string name, string? password, params string[] files)
    {
        using var a = Open(name, password);
        var got = ReadAll(a, password);
        Assert.Equal(files.OrderBy(x => x), got.Keys.OrderBy(x => x));
        foreach (var f in files)
            if (Expected.TryGetValue(f, out var w)) Assert.Equal(w, got[f]);
        Assert.True(Extractor.Test(a, Callbacks(password)).Ok, name);
    }

    [Fact]
    public void Rar5CompressionLevels()
    {
        AssertContent("rar5_store.rar", null, ["random.bin", .. TreeFiles]);
        AssertContent("rar5_fastest.rar", null, "text.txt");
        AssertContent("rar5_normal.rar", null, ["text.txt", "random.bin", .. TreeFiles]);
        AssertContent("rar5_best.rar", null, "text.txt", "x86.bin");
        using var a = Open("rar5_normal.rar");
        Assert.Equal("RAR5", a.FormatName);
        Assert.False(a.IsSolid);
        Assert.Equal(new[] { "tree", "tree/empty_dir", "tree/sub", "tree/sub/deeper" }, a.Entries.Where(e => e.IsDirectory).Select(e => e.Path).OrderBy(x => x, StringComparer.Ordinal));
        var text = a.Entries.First(e => e.Path == "text.txt");
        Assert.Equal(0x470399ACu, text.Crc32);
        Assert.Equal("RAR5 Normal", text.Method);
        Assert.NotNull(text.Modified);
    }

    [Fact]
    public void Rar5SolidInAnyOrder()
    {
        AssertContent("rar5_solid.rar", null, ["text.txt", "random.bin", .. TreeFiles]);
        using var a = Open("rar5_solid.rar");
        Assert.True(a.IsSolid);
        foreach (var (k, v) in ReadAll(a, null, true)) Assert.Equal(Expected[k], v);
        var files = a.Entries.Where(e => !e.IsDirectory).ToList();
        a.Reader.OpenEntry(files[0], null).ReadUpTo(100);
        Assert.Equal(Expected[files[3].Path], a.Reader.OpenEntry(files[3], null).ReadAll());
    }

    [Fact]
    public void Rar5Blake2sp()
    {
        AssertContent("rar5_blake2.rar", null, ["text.txt", .. TreeFiles]);
        var bytes = File.ReadAllBytes(Url("rar5_blake2.rar"));
        var r = new RarReader([new MemorySource(bytes)]);
        var tail = r.Entries.First(e => e.Path == "tree/sub/deeper/tail.bin");
        Assert.Null(tail.Crc32);
        int at = bytes.AsSpan().IndexOf(InteropTests.RandomBytes.AsSpan(0, 16));
        bytes[at + 5] ^= 1;
        var bad = new RarReader([new MemorySource(bytes)]);
        Assert.Equal(ArchiveErrorCode.CrcMismatch, TestData.Code(() => bad.OpenEntry(tail, null).ReadAll()));
    }

    [Fact]
    public void Rar5Filters()
    {
        AssertContent("rar5_x86.rar", null, "x86.bin");
        AssertContent("rar5_e8e9.rar", null, "synth_x86.bin");
        AssertContent("rar5_delta.rar", null, "random.bin", "text.txt");
    }

    [Fact]
    public void Rar5Encryption()
    {
        using var a = Open("rar5_aes.rar");
        Assert.True(a.IsEncrypted);
        var e = a.Entries.First(x => x.Path == "text.txt");
        Assert.Equal("RAR5 Normal AES-256", e.Method);
        Assert.Null(e.Crc32);
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => a.Reader.OpenEntry(e, null)));
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => a.Reader.OpenEntry(e, "wrong")));
        AssertContent("rar5_aes.rar", Password, "text.txt", "random.bin");
    }

    [Fact]
    public void Rar5HeaderEncryption()
    {
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => Open("rar5_aes_headers.rar")));
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => Open("rar5_aes_headers.rar", "wrong")));
        AssertContent("rar5_aes_headers.rar", Password, ["text.txt", .. TreeFiles]);
    }

    [Fact]
    public void Rar5Volumes()
    {
        AssertContent("rar5_split.part1.rar", null, "text.txt", "random.bin");
        AssertContent("rar5_solid_split.part1.rar", null, ["text.txt", .. TreeFiles]);
        AssertContent("rar5_aes_split.part1.rar", Password, "text.txt");
        using var a = Archive.Open(Url("rar5_split.part3.rar"));
        Assert.Equal(new[] { "rar5_split.part1.rar", "rar5_split.part2.rar", "rar5_split.part3.rar" }, a.Volumes.Select(Path.GetFileName));
        Assert.True(Volumes.IsSecondaryVolume(Url("rar5_split.part2.rar")));
        Assert.False(Volumes.IsSecondaryVolume(Url("rar5_split.part1.rar")));
    }

    [Fact]
    public void MissingVolume()
    {
        var dir = TestData.TempDir();
        try
        {
            var copy = Path.Combine(dir, "rar5_split.part1.rar");
            File.Copy(Url("rar5_split.part1.rar"), copy);
            using var a = Archive.Open(copy);
            var e = a.Entries.First(x => x.Path == "text.txt");
            Assert.Equal(ArchiveErrorCode.MissingVolume, TestData.Code(() => a.Reader.OpenEntry(e, null).ReadAll()));
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void Rar5LinksAndComment()
    {
        using var a = Open("rar5_links.rar");
        var link = a.Entries.First(e => e.Path == "links/symlink.txt");
        Assert.True(link.IsSymlink);
        Assert.Equal("target.txt", link.LinkTarget);
        AssertContent("rar5_links.rar", null, "links/symlink.txt", "links/target.txt");
        using var s = Open("rar5_store.rar");
        Assert.Equal("Binzip RAR fixture comment\n", s.Comment);
    }

    [Fact]
    public void Rar4CompressionLevels()
    {
        AssertContent("rar4_store.rar", null, ["random.bin", .. TreeFiles]);
        AssertContent("rar4_normal.rar", null, ["text.txt", "random.bin", .. TreeFiles]);
        AssertContent("rar4_best.rar", null, "text.txt", "x86.bin");
        using var a = Open("rar4_normal.rar");
        Assert.Equal("RAR", a.FormatName);
        var text = a.Entries.First(e => e.Path == "text.txt");
        Assert.Equal("RAR2.9 Normal", text.Method);
        Assert.Equal(0x470399ACu, text.Crc32);
        Assert.Contains(a.Entries, e => e.Path == "tree/sub/deeper" && e.IsDirectory);
    }

    [Fact]
    public void Rar4Solid()
    {
        AssertContent("rar4_solid.rar", null, ["text.txt", "random.bin", .. TreeFiles]);
        using var a = Open("rar4_solid.rar");
        Assert.True(a.IsSolid);
        foreach (var (k, v) in ReadAll(a, null, true)) Assert.Equal(Expected[k], v);
    }

    [Fact]
    public void Rar4FiltersAndPpmd()
    {
        AssertContent("rar4_x86.rar", null, "x86.bin");
        AssertContent("rar4_e8e9.rar", null, "synth_x86.bin");
        AssertContent("rar4_delta.rar", null, "text.txt");
        AssertContent("rar4_ppmd.rar", null, "text.txt");
        foreach (var name in new[] { "rar4_audio.rar", "rar4_rgb.rar" })
        {
            using var a = Open(name);
            var r = Extractor.Test(a, new JobCallbacks());
            Assert.True(r.Ok, $"{name}: {string.Join("; ", r.Errors)}");
            Assert.Equal(1, r.ProcessedFiles);
        }
    }

    [Fact]
    public void Rar4Encryption()
    {
        using var a = Open("rar4_aes.rar");
        var e = a.Entries.First(x => x.Path == "random.bin");
        Assert.Equal("RAR2.9 Normal AES-128", e.Method);
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => a.Reader.OpenEntry(e, null)));
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => a.Reader.OpenEntry(e, "wrong").ReadAll()));
        AssertContent("rar4_aes.rar", Password, "text.txt", "random.bin");
        Assert.Equal(ArchiveErrorCode.PasswordRequired, TestData.Code(() => Open("rar4_aes_headers.rar")));
        Assert.Equal(ArchiveErrorCode.WrongPassword, TestData.Code(() => Open("rar4_aes_headers.rar", "wrong")));
        AssertContent("rar4_aes_headers.rar", Password, ["text.txt", .. TreeFiles]);
    }

    [Fact]
    public void Rar4VolumesLinksComment()
    {
        AssertContent("rar4_split.rar", null, "text.txt", "random.bin");
        using var a = Archive.Open(Url("rar4_split.r01"));
        Assert.Equal(new[] { "rar4_split.rar", "rar4_split.r00", "rar4_split.r01" }, a.Volumes.Select(Path.GetFileName));
        AssertContent("rar4_aes_solid_split.part1.rar", Password, ["text.txt", .. TreeFiles]);
        using var l = Open("rar4_links.rar");
        var link = l.Entries.First(e => e.Path == "links/symlink.txt");
        Assert.True(link.IsSymlink);
        Assert.Equal("target.txt", Encoding.UTF8.GetString(l.Reader.OpenEntry(link, null).ReadAll()));
        using var s = Open("rar4_store.rar");
        Assert.Equal("Binzip RAR fixture comment\n", s.Comment);
    }

    [Fact]
    public void Rar4UnicodeNameEncoding()
    {
        byte[] std = [.. "tree\\"u8, 0xED, 0x95, 0x9C, 0xEA, 0xB8, 0x80, .. ".txt"u8];
        byte[] enc = [0xD5, 0xD8, 0x03, 0x5C, 0x00, 0xAE, 0x2E, 0x00, 0x74, 0x78, 0x74];
        Assert.Equal("tree\\한글.txt", RarReader.DecodeUnicodeName(std, enc));
    }

    [Fact]
    public void EveryFixtureTestsClean()
    {
        var primaries = Directory.GetFiles(TestData.Fixture("rar"), "*.rar").Where(p => !Volumes.IsSecondaryVolume(p)).OrderBy(p => p).ToList();
        Assert.True(primaries.Count > 25);
        foreach (var p in primaries)
        {
            using var a = Archive.Open(p, 0, Password);
            var report = Extractor.Test(a, Callbacks(Password));
            Assert.True(report.Ok, $"{Path.GetFileName(p)}: {string.Join("; ", report.Errors)}");
        }
    }
}
