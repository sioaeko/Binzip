using System.Text;
using Xunit;

namespace Binzip.Engine.Tests;

public class CodecTests
{
    [Fact]
    public void Crc32Values()
    {
        Assert.Equal(0xCBF43926u, Crc32.Checksum("123456789"u8));
        Assert.Equal(0u, Crc32.Checksum([]));
        var big = TestData.Random(100_003);
        var a = new Crc32();
        a.Update(big.AsSpan(0, 5));
        a.Update(big.AsSpan(5));
        Assert.Equal(Crc32.Checksum(big), a.Value);
    }

    [Fact]
    public void ZipCrcMatchesByteUpdatesAcrossLaneBoundaries()
    {
        var data = TestData.Random(1024 * 1024 + 137);
        foreach (int offset in new[] { 0, 1, 7, 15, 32 })
        foreach (int n in Enumerable.Range(480, 193).Concat(new[] { 1023, 1024, 1025, 65535, 1 << 20 }))
        {
            var raw = data.AsSpan(offset, n);
            uint seed = (uint)(n * 7919 + offset);
            uint reference = seed;
            foreach (var b in raw) reference = Crc32.Table[(reference ^ b) & 255] ^ (reference >> 8);
            Assert.Equal(reference, Crc32Fast.UpdateTable(seed, raw));
            Assert.Equal(reference, Crc32Fast.Update(seed, raw));
        }
    }

    public static IEnumerable<object[]> Levels() => Enumerable.Range(0, 10).Select(l => new object[] { l });

    [Theory]
    [MemberData(nameof(Levels))]
    public void DeflateRoundTrip(int level)
    {
        byte[][] inputs =
        [
            [], [65], "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"u8.ToArray(),
            TestData.Text(300_000), TestData.Random(150_000), new byte[200_000],
            [.. TestData.Text(70_000), .. TestData.Random(70_000), .. TestData.Text(70_000)],
        ];
        foreach (var input in inputs)
        {
            var packed = Deflate.Compress(input, level);
            Assert.Equal(input, Inflate.Decompress(packed));
        }
    }

    [Fact]
    public void DeflateCompresses()
    {
        var text = TestData.Text(500_000);
        Assert.True(Deflate.Compress(text, 6).Length < text.Length / 3);
        var random = TestData.Random(100_000);
        Assert.True(Deflate.Compress(random, 9).Length < random.Length + 100);
    }

    [Fact]
    public void DeflateInteropWithSystemZlib()
    {
        var input = TestData.Text(400_000).Concat(TestData.Random(20_000)).ToArray();
        // ours -> system
        var ours = Deflate.Compress(input, 6);
        using (var ds = new System.IO.Compression.DeflateStream(new MemoryStream(ours), System.IO.Compression.CompressionMode.Decompress))
        {
            var ms = new MemoryStream();
            ds.CopyTo(ms);
            Assert.Equal(input, ms.ToArray());
        }
        // system -> ours
        var sys = new MemoryStream();
        using (var ds = new System.IO.Compression.DeflateStream(sys, System.IO.Compression.CompressionLevel.Optimal, true)) ds.Write(input);
        Assert.Equal(input, Inflate.Decompress(sys.ToArray()));
    }

    [Fact]
    public void InflateSmallReads()
    {
        var text = TestData.Text(100_000);
        var s = new InflateStream(new MemoryReadStream(Deflate.Compress(text, 9)));
        var out_ = new List<byte>();
        var buf = new byte[7];
        int n;
        while ((n = s.Read(buf)) > 0) out_.AddRange(buf.AsSpan(0, n).ToArray());
        Assert.Equal(text, out_.ToArray());
    }

    [Fact]
    public void InflateRejectsGarbage()
    {
        Assert.Throws<ArchiveException>(() => Inflate.Decompress([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]));
        var packed = Deflate.Compress(TestData.Text(10_000), 6);
        Assert.Throws<ArchiveException>(() => Inflate.Decompress(packed[..(packed.Length / 2)]));
    }

    [Fact]
    public void BZip2RoundTrip()
    {
        byte[][] inputs =
        [
            [], [7], new byte[300_000], TestData.Text(1_200_000), TestData.Random(150_000),
            "abababababababababababab"u8.ToArray(), [.. Enumerable.Repeat((byte)65, 1000), .. TestData.Random(100)],
        ];
        foreach (var input in inputs)
        {
            foreach (var level in new[] { 1, 9 })
            {
                var packed = BZip2.Compress(input, level);
                Assert.Equal(input, new BZip2DecodeStream(new MemoryReadStream(packed)).ReadAll());
            }
        }
        var text = TestData.Text(500_000);
        Assert.True(BZip2.Compress(text).Length < text.Length / 3);
    }

    [Fact]
    public void RotationSort()
    {
        var data = "banana"u8.ToArray();
        var sa = BZip2WriteStream.SortRotations(data);
        var rotations = sa.Select(s => Encoding.ASCII.GetString(data[s..]) + Encoding.ASCII.GetString(data[..s])).ToList();
        Assert.Equal(rotations.OrderBy(r => r, StringComparer.Ordinal).ToList(), rotations);
    }

    // MARK: LZMA

    static (byte[] Packed, byte Prop) Lzma2(byte[] data, int level, bool fit = true)
    {
        var o = new LzmaEncoderOptions(level);
        if (fit) o.Fit(data.Length);
        var sink = new MemoryWriteStream();
        using var enc = new Lzma2EncodeStream(sink, o);
        // uneven writes exercise the window handling
        int off = 0, step = 1;
        while (off < data.Length)
        {
            int n = Math.Min(step, data.Length - off);
            enc.Write(data.AsSpan(off, n));
            off += n;
            step = step * 3 + 7;
        }
        enc.Finish();
        return (sink.Data, enc.DictionaryProperty);
    }

    static byte[] DecodeLzma2(byte[] packed, byte prop)
        => new Lzma2DecodeStream(new MemoryReadStream(packed), Lzma2DecodeStream.DictionarySize(prop)).ReadAll();

    static readonly byte[] Mixed = BuildMixed();

    static byte[] BuildMixed()
    {
        var d = new List<byte>(TestData.Text(150_000));
        d.AddRange(TestData.Random(90_000, 9));
        d.AddRange(Enumerable.Repeat((byte)0x41, 70_000));
        d.AddRange(d.GetRange(1000, 40_000));
        d.AddRange(TestData.Random(3000, 3));
        d.AddRange(d.GetRange(5, 5995));
        d.AddRange(TestData.Text(20_000));
        return d.ToArray();
    }

    [Theory]
    [MemberData(nameof(Levels))]
    public void Lzma2RoundTripAllLevels(int level)
    {
        var (packed, prop) = Lzma2(Mixed, level);
        Assert.Equal(Mixed, DecodeLzma2(packed, prop));
        Assert.True(packed.Length < Mixed.Length * 6 / 10, $"level {level}: {packed.Length}");
    }

    [Fact]
    public void Lzma2SmallAndEdgeInputs()
    {
        byte[][] inputs = [[], [7], [1, 2], [0, 0, 0], "abcabcabcabc"u8.ToArray(), new byte[1000], TestData.Random(10, 1), TestData.Random(70_000, 2)];
        foreach (var d in inputs)
            foreach (var level in new[] { 0, 3, 6, 9 })
            {
                var (packed, prop) = Lzma2(d, level);
                Assert.Equal(d, DecodeLzma2(packed, prop));
            }
    }

    [Fact]
    public void Lzma2ChunkingAndStoredChunks()
    {
        var d = new List<byte>(TestData.Text(1_500_000));
        d.AddRange(TestData.Random(300_000, 5));
        d.AddRange(TestData.Text(1_200_000));
        d.AddRange(d.GetRange(0, 400_000));
        var data = d.ToArray();
        foreach (var level in new[] { 1, 6 })
        {
            var (packed, prop) = Lzma2(data, level, false);
            Assert.Equal(data, DecodeLzma2(packed, prop));
        }
    }

    [Fact]
    public void Lzma2SmallDictionarySlidesWindow()
    {
        var o = new LzmaEncoderOptions(6) { DictionarySize = 64 * 1024 };
        var d = TestData.Text(2_000_000).Concat(TestData.Random(200_000)).Concat(TestData.Text(600_000)).ToArray();
        var sink = new MemoryWriteStream();
        using var enc = new Lzma2EncodeStream(sink, o);
        enc.Write(d);
        enc.Finish();
        Assert.Equal(d, DecodeLzma2(sink.Data, enc.DictionaryProperty));
    }

    static byte[] Xz(byte[] data, int level)
    {
        var sink = new MemoryWriteStream();
        var o = new LzmaEncoderOptions(level);
        o.Fit(data.Length);
        var w = new XzWriteStream(sink, o);
        w.Write(data);
        w.Finish();
        return sink.Data;
    }

    [Fact]
    public void XzRoundTrip()
    {
        foreach (var d in new[] { Array.Empty<byte>(), [42], TestData.Text(100_000), Mixed })
            Assert.Equal(d, new XzDecodeStream(new MemoryReadStream(Xz(d, 6))).ReadAll());
    }

    [Fact]
    public void PythonReadsOurXz()
    {
        string? python = null;
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';'))
        {
            var p = Path.Combine(dir, "python.exe");
            if (File.Exists(p) && !p.Contains("WindowsApps")) { python = p; break; }
        }
        if (python == null) return;
        var tmp = TestData.TempDir();
        try
        {
            var packed = Path.Combine(tmp, "mixed.xz");
            File.WriteAllBytes(packed, Xz(Mixed, 9));
            var outFile = Path.Combine(tmp, "mixed.out");
            Assert.Equal(0, TestData.Run(python, "-I", "-c", "import lzma,sys; open(sys.argv[2],'wb').write(lzma.open(sys.argv[1]).read())", packed, outFile));
            Assert.Equal(Mixed, File.ReadAllBytes(outFile));
        }
        finally { Directory.Delete(tmp, true); }
    }
}

public class CryptoTests
{
    static byte[] Unhex(string s) => Convert.FromHexString(s);

    [Fact]
    public void ZipCryptoRoundTrip()
    {
        var data = TestData.Text(50_000);
        var sink = new MemoryWriteStream();
        var enc = new ZipCryptoEncryptStream(sink, "pw"u8.ToArray(), 0xAB);
        enc.Write(data);
        var dec = new ZipCryptoDecryptStream(new MemoryReadStream(sink.Data), "pw"u8.ToArray(), [0xAB]);
        Assert.Equal(data, dec.ReadAll());
        Assert.Throws<ArchiveException>(() => new ZipCryptoDecryptStream(new MemoryReadStream(sink.Data), "nope"u8.ToArray(), [0xAB]));
    }

    [Fact]
    public void WinZipAesRoundTrip()
    {
        var data = TestData.Random(70_001);
        var pw = Encoding.UTF8.GetBytes("비밀");
        for (int strength = 1; strength <= 3; strength++)
        {
            var sink = new MemoryWriteStream();
            var enc = new WinZipAesEncryptStream(sink, pw, strength);
            enc.Write(data);
            enc.Finish();
            var bytes = sink.Data;
            var dec = new WinZipAesDecryptStream(new MemoryReadStream(bytes), pw, strength, bytes.Length);
            Assert.Equal(data, dec.ReadAll());
            bytes[30] ^= 1;
            var bad = new WinZipAesDecryptStream(new MemoryReadStream(bytes), pw, strength, bytes.Length);
            Assert.Throws<ArchiveException>(() => bad.ReadAll());
        }
    }

    [Fact]
    public void LeaVectors()
    {
        Assert.Equal(Unhex("9fc84e3528c6c6185532c7a704648bfd"), new Lea(Unhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0")).Encrypt(Unhex("101112131415161718191a1b1c1d1e1f")));
        Assert.Equal(Unhex("6fb95e325aad1b878cdcf5357674c6f2"), new Lea(Unhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0f0e1d2c3b4a59687")).Encrypt(Unhex("202122232425262728292a2b2c2d2e2f")));
        Assert.Equal(Unhex("d651aff647b189c13a8900ca27f9e197"), new Lea(Unhex("0f1e2d3c4b5a69788796a5b4c3d2e1f0f0e1d2c3b4a5968778695a4b3c2d1e0f")).Encrypt(Unhex("303132333435363738393a3b3c3d3e3f")));
    }

    [Fact]
    public void Blake2spEmpty()
    {
        Assert.Equal("dd0e891776933f43c7d032b08a917e25741f8aa9a12c12e1cac8801500f2ca4f", Convert.ToHexString(Blake2sp.Hash([])).ToLowerInvariant());
    }
}
