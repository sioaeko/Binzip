using System.IO.Compression;
using Xunit;

namespace Binzip.Engine.Tests;

public class DeflateCompatibilityTests
{
    [Theory]
    [InlineData(7, 19)]
    [InlineData(15, 24)]
    [InlineData(17, 26)]
    public void LimitedHuffmanTreeIsComplete(int limit, int symbols)
    {
        var frequencies = new int[symbols + 3];
        frequencies[0] = frequencies[1] = 1;
        for (int i = 2; i < symbols; i++) frequencies[i] = frequencies[i - 1] + frequencies[i - 2];
        var lengths = HuffmanBuilder.Lengths(frequencies, limit);
        long slots = 0;
        for (int i = 0; i < symbols; i++)
        {
            Assert.InRange((int)lengths[i], 1, limit);
            slots += 1L << (limit - lengths[i]);
        }
        Assert.Equal(1L << limit, slots);
        Assert.All(lengths.Skip(symbols), length => Assert.Equal(0, length));
    }

    [Theory]
    [InlineData(1)]
    [InlineData(6)]
    [InlineData(9)]
    public void SkewedInputDecodesWithSystemZlib(int level)
    {
        var input = TestData.FixtureBytes("regressions/deflate-length-limit.bin");
        var packed = Deflate.Compress(input, level);
        using var decoder = new DeflateStream(new MemoryStream(packed), CompressionMode.Decompress);
        using var output = new MemoryStream();
        decoder.CopyTo(output);
        Assert.Equal(input, output.ToArray());
    }

    [Fact]
    public void PlainZipDecodesWithIndependentReaders()
    {
        var input = TestData.FixtureBytes("regressions/deflate-length-limit.bin");
        string dir = TestData.TempDir();
        try
        {
            string source = Path.Combine(dir, "skewed.bin"), archive = Path.Combine(dir, "plain.zip");
            File.WriteAllBytes(source, input);
            var writer = new ZipWriter(archive);
            writer.AddFile(source, "skewed.bin");
            writer.Finish();
            using (var zip = System.IO.Compression.ZipFile.OpenRead(archive))
            using (var stream = zip.GetEntry("skewed.bin")!.Open())
            using (var output = new MemoryStream())
            {
                stream.CopyTo(output);
                Assert.Equal(input, output.ToArray());
            }
            foreach (var tool in new[] { @"C:\Program Files\Bandizip\bz.exe", TestData.SevenZip() })
                if (tool != null && File.Exists(tool)) Assert.Equal(0, TestData.Run(tool, "t", archive));
        }
        finally { Directory.Delete(dir, true); }
    }
}
