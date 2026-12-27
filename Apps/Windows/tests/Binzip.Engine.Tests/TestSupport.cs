using System.Diagnostics;
using System.Text;
using Binzip.Engine;

namespace Binzip.Engine.Tests;

internal static class TestData
{
    public static byte[] Random(int n, ulong seed = 42)
    {
        ulong x = seed;
        var out_ = new byte[n];
        for (int i = 0; i < n; i++)
        {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            out_[i] = (byte)x;
        }
        return out_;
    }

    /// <summary>Compressible text-like data.</summary>
    public static byte[] Text(int n)
    {
        string[] words = ["archive", "binzip", "압축", "deflate", "the", "quick", "brown", "fox", "jumps", "over",
                          "lazy", "dog", "한글", "파일", "0123456789", "\n", "lorem", "ipsum"];
        var out_ = new List<byte>(n + 32);
        ulong x = 7;
        while (out_.Count < n)
        {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            out_.AddRange(Encoding.UTF8.GetBytes(words[(int)(x % (ulong)words.Length)]));
            out_.Add(32);
        }
        return out_.GetRange(0, n).ToArray();
    }

    public static string Fixture(string name) => Path.Combine(AppContext.BaseDirectory, "Fixtures", name.Replace('/', Path.DirectorySeparatorChar));

    public static byte[] FixtureBytes(string name) => File.ReadAllBytes(Fixture(name));

    public static string TempDir()
    {
        var p = Path.Combine(Path.GetTempPath(), "binzip-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(p);
        return p;
    }

    public static IReadStream Stream(string fixture)
    {
        var f = new FileSource(Fixture(fixture));
        return f.Stream(0);
    }

    public static string? SevenZip()
    {
        string? configured = Environment.GetEnvironmentVariable("BINZIP_7Z");
        if (!string.IsNullOrEmpty(configured) && Path.IsPathFullyQualified(configured) && File.Exists(configured))
            return configured;
        foreach (var p in new[] { @"C:\Program Files\7-Zip\7z.exe", @"C:\Program Files (x86)\7-Zip\7z.exe" })
            if (File.Exists(p)) return p;
        return null;
    }

    public static int Run(string exe, params string[] args)
    {
        var psi = new ProcessStartInfo(exe)
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (var a in args) psi.ArgumentList.Add(a);
        using var p = Process.Start(psi)!;
        p.StandardOutput.ReadToEnd();
        p.StandardError.ReadToEnd();
        p.WaitForExit();
        return p.ExitCode;
    }

    /// <summary>Relative path -> "dir" or CRC32 hex, for comparing extracted trees.</summary>
    public static Dictionary<string, string> Snapshot(string root)
    {
        var m = new Dictionary<string, string>();
        foreach (var p in Directory.EnumerateFileSystemEntries(root, "*", SearchOption.AllDirectories))
        {
            var rel = Path.GetRelativePath(root, p).Replace('\\', '/').Normalize(NormalizationForm.FormC);
            m[rel] = Directory.Exists(p) ? "dir" : Crc32.Checksum(File.ReadAllBytes(p)).ToString("x");
        }
        return m;
    }

    public static ArchiveErrorCode Code(Action a)
    {
        try { a(); }
        catch (ArchiveException e) { return e.Code; }
        throw new Xunit.Sdk.XunitException("expected an ArchiveException");
    }
}
