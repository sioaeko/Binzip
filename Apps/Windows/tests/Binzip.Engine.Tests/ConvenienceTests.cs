using System.Text;
using Xunit;

namespace Binzip.Engine.Tests;

/// <summary>NFC archive names, saved passwords and skipping system files.</summary>
public sealed class ConvenienceTests : IDisposable
{
    readonly string _dir = TestData.TempDir();

    public void Dispose()
    {
        try { Directory.Delete(_dir, true); } catch { }
    }

    string Write(string relative, string text = "x")
    {
        var path = Path.Combine(_dir, relative.Replace('/', Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, text);
        return path;
    }

    [Fact]
    public void ArchiveNamesAreNfc()
    {
        // Names copied from macOS keep Hangul decomposed (NFD); everything else expects NFC.
        var nfd = "한글 문서.txt".Normalize(NormalizationForm.FormD);
        var nfc = "한글 문서.txt".Normalize(NormalizationForm.FormC);
        Assert.NotEqual(nfd, nfc);
        var file = Write("in/" + nfd, "hello");
        Assert.Equal([nfc], Compressor.Expand([file]).Select(i => i.ArchivePath));

        var zip = Path.Combine(_dir, "names.zip");
        Assert.True(Compressor.Create(zip, [file], new CompressOptions(), new JobCallbacks()).Ok);
        var bytes = File.ReadAllBytes(zip);
        Assert.True(bytes.AsSpan().IndexOf(Encoding.UTF8.GetBytes(nfc)) >= 0, "the ZIP stores the composed name");
        Assert.True(bytes.AsSpan().IndexOf(Encoding.UTF8.GetBytes(nfd)) < 0, "no decomposed name in the ZIP");
    }

    [Theory]
    [InlineData("a/.DS_Store", true)]
    [InlineData("__MACOSX/b.txt", true)]
    [InlineData("a/__macosx/c", true)]
    [InlineData("a/._b.txt", true)]
    [InlineData("THUMBS.DB", true)]
    [InlineData("x/desktop.ini", true)]
    [InlineData("a/b.txt", false)]
    [InlineData(".gitignore", false)]
    [InlineData("a._b.txt", false)]
    [InlineData("thumbs.dbx", false)]
    public void SystemFileNames(string path, bool system) => Assert.Equal(system, SystemFiles.IsSystemPath(path));

    [Fact]
    public void SystemFilesAreSkipped()
    {
        var root = Path.Combine(_dir, "folder");
        foreach (var name in new[] { "a.txt", ".DS_Store", "._a.txt", "Thumbs.db", "__MACOSX/._b.txt", "sub/desktop.ini", "sub/b.txt" })
            Write("folder/" + name);

        var clean = Path.Combine(_dir, "clean.zip");
        Assert.True(Compressor.Create(clean, [root], new CompressOptions { SkipSystemFiles = true }, new JobCallbacks()).Ok);
        using (var a = Archive.Open(clean))
            Assert.Equal(["folder/a.txt", "folder/sub/b.txt"], a.Entries.Where(e => !e.IsDirectory).Select(e => e.Path).Order(StringComparer.Ordinal));

        // An archive that has them (e.g. made by Finder) extracts without them on request.
        var full = Path.Combine(_dir, "full.zip");
        Assert.True(Compressor.Create(full, [root], new CompressOptions(), new JobCallbacks()).Ok);
        var outDir = Path.Combine(_dir, "out");
        using (var a = Archive.Open(full))
        {
            Assert.Contains(a.Entries, e => e.Path == "folder/__MACOSX/._b.txt");
            Assert.True(Extractor.Extract(a, new ExtractOptions(outDir) { SkipSystemFiles = true }, new JobCallbacks()).Ok);
        }
        Assert.True(File.Exists(Path.Combine(outDir, "folder", "a.txt")));
        Assert.True(File.Exists(Path.Combine(outDir, "folder", "sub", "b.txt")));
        foreach (var junk in new[] { ".DS_Store", "._a.txt", "Thumbs.db", "__MACOSX", "sub/desktop.ini" })
            Assert.False(Path.Exists(Path.Combine(outDir, "folder", junk)), junk);
    }

    [Fact]
    public void ChosenItemsAreKeptAndSmartFolderIgnoresLeftovers()
    {
        // Something the user picked is compressed even when it looks like system metadata.
        var picked = Write("pick/Thumbs.db");
        Assert.Equal(["Thumbs.db"], Compressor.Expand([picked], skipSystemFiles: true).Select(i => i.ArchivePath));

        // "a.txt" plus Finder's "._a.txt" and "__MACOSX" is still one item: no extra folder.
        var entries = new[] { "a.txt", "._a.txt", "__MACOSX/._a.txt" }.Select((p, i) => new ArchiveEntry(i, p, false, 1, 1)).ToList();
        var dest = Path.Combine(_dir, "dest");
        Assert.Equal(dest, PathSafety.SmartDestination(Path.Combine(_dir, "x.zip"), entries, dest));
    }

    [Fact]
    public void SavedPasswordsAreTriedBeforeAsking()
    {
        var file = Write("secret.txt", string.Concat(Enumerable.Repeat("secret ", 1000)));
        var zip = Path.Combine(_dir, "aes.zip");
        Assert.True(Compressor.Create(zip, [file], new CompressOptions { Password = "right" }, new JobCallbacks()).Ok);

        // A saved password opens it without asking.
        var asked = new List<int>();
        var cb = new JobCallbacks { SavedPasswords = ["wrong", "right"], AskPassword = (_, attempt) => { asked.Add(attempt); return null; } };
        using (var a = Archive.Open(zip)) Assert.True(Extractor.Test(a, cb).Ok);
        Assert.Empty(asked);

        // When none fits, the user is asked, and the saved ones did not count as attempts.
        cb = new JobCallbacks { SavedPasswords = ["no", "nope", "neither"], AskPassword = (_, attempt) => { asked.Add(attempt); return "right"; } };
        using (var a = Archive.Open(zip)) Assert.True(Extractor.Extract(a, new ExtractOptions(Path.Combine(_dir, "x")), cb).Ok);
        Assert.Equal([0], asked);

        // Encrypted 7z headers open with a saved password, and modifying uses them too.
        var sevenZip = Path.Combine(_dir, "names.7z");
        var o = new CompressOptions { Format = OutputFormat.SevenZip, Password = "right", EncryptHeaders = true };
        Assert.True(Compressor.Create(sevenZip, [file], o, new JobCallbacks()).Ok);
        Assert.ThrowsAny<ArchiveException>(() => Archive.Open(sevenZip));
        using (var a = Archive.Open(sevenZip, savedPasswords: ["x", "right"])) Assert.Single(a.Entries);

        var extra = Write("extra.txt");
        cb = new JobCallbacks { SavedPasswords = ["right"], AskPassword = (_, _) => throw new InvalidOperationException("should not ask") };
        var editable = Archive.Open(zip);
        Assert.True(ArchiveEditor.Modify(editable, [extra], callbacks: cb).Ok);
        using (var a = Archive.Open(zip)) Assert.Equal(2, a.Entries.Count);
    }
}
