// SPDX-License-Identifier: MIT
using System.Buffers.Binary;
using System.IO.Compression;
using Xunit;

namespace Binzip.Engine.Tests;

[Collection("EngineThreads")]
public sealed class BlockEngineTests
{
    static byte[] Encode(byte[] input, bool lzma, int threads, int stride, int level)
    {
        int saved = EngineThreads.Count;
        EngineThreads.Count = threads;
        try
        {
            var sink = new MemoryWriteStream();
            var options = new LzmaEncoderOptions(level) { Lc = 2, Lp = 2, Pb = 4 };
            IWriteStream stream = lzma ? new Lzma2EncodeStream(sink, options) : new DeflateWriteStream(level, sink);
            for (int p = 0; p < input.Length; p += stride)
                stream.Write(input.AsSpan(p, Math.Min(stride, input.Length - p)));
            if (stream is Lzma2EncodeStream l)
            {
                l.Finish();
                l.Finish();
                Assert.Throws<ArchiveException>(() => l.Write([9]));
            }
            else
            {
                var d = (DeflateWriteStream)stream;
                d.Finish();
                d.Finish();
                Assert.Throws<InvalidOperationException>(() => d.Write([9]));
            }
            return sink.Data;
        }
        finally { EngineThreads.Count = saved; }
    }

    [Theory]
    [InlineData(false, 1)]
    [InlineData(false, 6)]
    [InlineData(false, 9)]
    [InlineData(true, 1)]
    [InlineData(true, 6)]
    public void EncoderOutputIndependentOfWriteBoundariesAndWorkers(bool lzma, int level)
    {
        int n = lzma ? 4 << 20 : DeflateEncoder.Unit;
        var period = TestData.Random(32501);
        var input = TestData.Random(2 * n + 33, 21);
        for (int i = n - 1024; i < input.Length; i++) input[i] = period[i % period.Length];
        // A compressible region then stored data, a shifted duplicate and a short tail.
        input.AsSpan(65536, 65536).Fill(23);
        var packed = Encode(input, lzma, 1, 65537, level);
        Assert.True(packed.AsSpan().SequenceEqual(Encode(input, lzma, 5, input.Length, level)));
        Assert.True(packed.Length < n + (n >> 1));
        if (lzma)
        {
            using var decoded = new MemoryStream();
            var decoder = new Lzma2DecodeStream(new MemoryReadStream(packed), new LzmaEncoderOptions(level).DictionarySize);
            var chunk = new byte[509];
            int count;
            while ((count = decoder.Read(chunk)) != 0) decoded.Write(chunk, 0, count);
            Assert.True(input.AsSpan().SequenceEqual(decoded.ToArray()));
        }
        else
        {
            using var z = new DeflateStream(new MemoryStream(packed), CompressionMode.Decompress);
            using var output = new MemoryStream();
            z.CopyTo(output);
            Assert.True(input.AsSpan().SequenceEqual(output.ToArray()));
        }
    }

    [Fact]
    public void LzmaOutputCrossesDictionaryAndReadBoundaries()
    {
        var options = new LzmaEncoderOptions(6) { DictionarySize = 4096 };
        var period = TestData.Random(4081);
        var input = TestData.Random(65536 + 196721, 71);
        for (int i = 0; i < input.Length - 65536; i++)
            input[65536 + i] = i % 18047 < 3141 ? (byte)(i % 7) : period[i % period.Length];
        var encoded = new MemoryWriteStream();
        using var encoder = new Lzma2EncodeStream(encoded, options);
        encoder.Write(input);
        encoder.Finish();
        foreach (int chunk in new[] { 1, 2, 17, 273, 4095, 4096, 4097, 65539, 262144 })
        {
            var decoder = new Lzma2DecodeStream(new MemoryReadStream(encoded.Data), options.DictionarySize);
            var output = new MemoryWriteStream();
            var buf = new byte[chunk];
            int n;
            while ((n = decoder.Read(buf)) > 0) output.Write(buf.AsSpan(0, n));
            Assert.True(input.AsSpan().SequenceEqual(output.Data), $"chunk {chunk}");
        }
    }

    [Fact]
    public void StoredProbeFindsShiftedRepeatsAndBytePairs()
    {
        var noise = TestData.Random(4 << 20);
        Assert.Equal(ulong.MaxValue, BlockProbe.StoredMask(noise, []));
        var moved = noise[123..];
        Assert.False(BlockProbe.PreferStored(moved, [noise]));
        for (int i = 1; i < noise.Length; i += 2) noise[i] = noise[i - 1];
        Assert.Equal(0UL, BlockProbe.StoredMask(noise, []));
    }

    [Fact]
    public void DeflateFullWindowAcrossBlocksAndFragmentedReads()
    {
        var period = TestData.Random(32768, 101);
        var bytes = new byte[DeflateEncoder.Unit * 2];
        for (int i = 0; i < bytes.Length; i++) bytes[i] = period[i % period.Length];
        var compressed = Deflate.Compress(bytes);
        Assert.True(compressed.Length < 60000);
        byte[] trailer = [7, 8, 9, 10, 11, 12, 13];
        foreach (int n in new[] { 3, 257, 258, 259, 4096, 65537, 131072 })
        {
            var src = new MemoryReadStream([.. compressed, .. trailer]);
            var inf = new InflateStream(src);
            var buf = new byte[n];
            int off = 0, count;
            while ((count = inf.Read(buf)) != 0)
            {
                Assert.True(buf.AsSpan(0, count).SequenceEqual(bytes.AsSpan(off, count)));
                off += count;
            }
            Assert.Equal(bytes.Length, off);
            Assert.Equal(trailer, inf.TakeUnusedInput().Concat(src.ReadAll()).ToArray());
        }
        Assert.Throws<ArchiveException>(() => Inflate.Decompress(compressed[..^1]));
    }

    [Fact]
    public void BufferedInflateHandlesReadAheadAndOverlaps()
    {
        byte[] raw = [.. TestData.Random(80000), .. TestData.Text(320000), .. new byte[200000], .. TestData.Random(90000)];
        byte[] tail = TestData.Random(49);
        byte[] encoded = Deflate.Compress(raw);
        foreach (int n in new[] { 258, 512, 8191, 32768, 262144 })
        {
            var src = new MemoryReadStream([.. encoded, .. tail]);
            var inf = new InflateStream(src);
            byte[] buf = new byte[n];
            int off = 0, count;
            while ((count = inf.Read(buf)) > 0)
            {
                Assert.True(buf.AsSpan(0, count).SequenceEqual(raw.AsSpan(off, count)));
                off += count;
            }
            Assert.Equal(raw.Length, off);
            Assert.Equal(tail, inf.TakeUnusedInput().Concat(src.ReadAll()).ToArray());
        }
    }

    [Fact]
    public void OutputCreationDoesNotTruncateAnExistingFile()
    {
        string dir = TestData.TempDir();
        try
        {
            string target = Path.Combine(dir, "already-here.bin");
            byte[] original = [19, 23, 31, 37];
            File.WriteAllBytes(target, original);
            Assert.Throws<ArchiveException>(() => new FileWriteStream(target));
            Assert.Equal(original, File.ReadAllBytes(target));
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void BatchedZipOutputIsOrderedAndCancellable()
    {
        string dir = TestData.TempDir();
        int old = EngineThreads.Count;
        try
        {
            var files = new List<string>();
            long total = 0;
            for (int i = 0; i < 48; i++)
            {
                string file = Path.Combine(dir, $"값-{i}.bin");
                int n = i switch
                {
                    20 => DeflateEncoder.Unit * 2, 21 => DeflateEncoder.Unit + 1,
                    22 => DeflateEncoder.Unit * 3 + 17, 23 => DeflateEncoder.Unit + 123,
                    _ => i * 991
                };
                File.WriteAllBytes(file, i % 2 == 0 ? TestData.Text(n) : TestData.Random(n));
                files.Add(file);
                total += n;
            }
            byte[]? reference = null;
            foreach (int threads in new[] { 1, 6 })
            {
                EngineThreads.Count = threads;
                string path = Path.Combine(dir, $"run{threads}.zip");
                int owner = Environment.CurrentManagedThreadId;
                long last = 0;
                var cb = new JobCallbacks
                {
                    Progress = (done, size, _) =>
                    {
                        Assert.Equal(owner, Environment.CurrentManagedThreadId);
                        Assert.Equal(total, size);
                        Assert.True(done >= last);
                        last = done;
                    }
                };
                var report = Compressor.Create(path, files, new CompressOptions(), cb);
                Assert.True(report.Ok, string.Join(" ", report.Errors));
                Assert.Equal(total, last);
                byte[] actual = File.ReadAllBytes(path);
                if (reference != null) Assert.True(actual.AsSpan().SequenceEqual(reference));
                reference = actual;
                using var zip = ZipFile.OpenRead(path);
                Assert.Equal(files.Select(Path.GetFileName), zip.Entries.Select(e => e.FullName));
                foreach (var (e, name) in zip.Entries.Zip(files))
                {
                    using var stream = e.Open();
                    using var result = new MemoryStream();
                    stream.CopyTo(result);
                    Assert.True(result.ToArray().AsSpan().SequenceEqual(File.ReadAllBytes(name)));
                }
            }
            string dest = Path.Combine(dir, "cancel.zip");
            bool cancel = false;
            var callbacks = new JobCallbacks
            {
                Progress = (done, _, _) => cancel |= done > 5000,
                IsCancelled = () => cancel
            };
            Assert.True(Compressor.Create(dest, files, new CompressOptions(), callbacks).Cancelled);
            Assert.False(File.Exists(dest));
        }
        finally
        {
            EngineThreads.Count = old;
            Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void DirectorySelectionOnlyMatchesWholeComponents()
    {
        var set = new ArchivePathSet(["a/b/c", "a/b", "a/b/d", "한글", "A/x", "한글"]);
        Assert.True(set.Contains("a/b", true));
        Assert.False(set.Contains("a/b", false));
        Assert.True(set.Contains("a/b/c", false));
        Assert.True(set.Contains("한글/자료", false));
        Assert.False(set.Contains("a/bc", true));
        Assert.False(set.Contains("a/x", true));
        Assert.False(set.Contains("a", true));
        Assert.False(new ArchivePathSet([]).Contains("a", true));
    }

    [Fact]
    public void FastPathStillNormalizesComponents()
    {
        foreach (var (input, expected) in new (string, string)[] {
            ("", ""), ("file", "file"), ("x/y.txt", "x/y.txt"), ("//x/././y/", "x/y"),
            ("x/..", "x/.."), ("x/../a", "x/../a"), ("x/.", "x"), ("./hidden", "hidden"),
            (".a/b", ".a/b"), (@"C:\x\y", "x/y"), ("한글".Normalize(System.Text.NormalizationForm.FormD), "한글")
        }) Assert.Equal(expected, ArchivePaths.Normalize(input));
    }

    [Fact]
    public void WindowsUtf8NamesUseWindowsHostForMacUnzip()
    {
        var dir = TestData.TempDir();
        try
        {
            string path = Path.Combine(dir, "windows.zip");
            const string name = "한글/日本語 😀.txt";
            var writer = new ZipWriter(path);
            writer.AddDirectory("한글", DateTime.Now);
            writer.AddStream(name, 1, DateTime.Now, () => new MemoryReadStream([42]), attributes: 0x21);
            writer.AddStream("plain.txt", 1, DateTime.Now, () => new MemoryReadStream([43]));
            writer.Finish();
            byte[] bytes = File.ReadAllBytes(path);
            int pos = (int)BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(bytes.Length - 6));
            foreach (int host in new[] { 10, 10, 0 })
            {
                Assert.Equal(0x02014B50u, BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(pos)));
                Assert.Equal((byte)host, bytes[pos + 5]);
                Assert.Equal(host == 10, (bytes[pos + 9] & 8) != 0);
                pos += 46 + BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(pos + 28))
                          + BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(pos + 30))
                          + BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(pos + 32));
            }
            using var a = Archive.Open(path);
            Assert.True(a.Entries[0].IsDirectory);
            Assert.Equal(name, a.Entries[1].Path);
            Assert.Equal(0x21u, a.Entries[1].WindowsAttributes);
            Assert.Null(a.Entries[1].PosixPermissions);
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void UnflaggedAppleZipName()
    {
        var dir = TestData.TempDir();
        try
        {
            var path = Path.Combine(dir, "unflagged.zip");
            const string name = "한글/Café 日本語 😀.txt";
            using (var z = ZipFile.Open(path, ZipArchiveMode.Create))
                z.CreateEntry(name.Normalize(System.Text.NormalizationForm.FormD));
            byte[] bytes = File.ReadAllBytes(path);
            int central = (int)BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(bytes.Length - 6));
            Assert.Equal(0x02014B50u, BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(central)));
            bytes[7] &= 0xF7;
            bytes[central + 9] &= 0xF7;
            File.WriteAllBytes(path, bytes);
            using var a = Archive.Open(path);
            Assert.Equal(name, Assert.Single(a.Entries).Path);
            a.SetCodePage(437);
            Assert.NotEqual(name, Assert.Single(a.Entries).Path);
            a.SetCodePage(0);
            Assert.Equal(name, Assert.Single(a.Entries).Path);
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void UnixExecutableAndCommentsSurviveZipEdits()
    {
        var dir = TestData.TempDir();
        try
        {
            var path = Path.Combine(dir, "macos.zip");
            var payload = TestData.Text(60000);
            using (var z = ZipFile.Open(path, ZipArchiveMode.Create))
            {
                z.Comment = "archive";
                var file = z.CreateEntry("launch.command");
                file.Comment = "script";
                file.ExternalAttributes = unchecked((int)0x81ED0000);
                using (var stream = file.Open()) stream.Write(payload);
                z.CreateEntry("remove");
            }
            byte[] data = File.ReadAllBytes(path);
            int central = (int)BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(data.Length - 6 - "archive".Length));
            data[central + 5] = 3; // macOS archive with Unix attributes
            File.WriteAllBytes(path, data);
            using (var a = Archive.Open(path)) Assert.True(ArchiveEditor.Modify(a, [], removing: ["remove"]).Ok);
            using var edited = Archive.Open(path);
            var e = Assert.Single(edited.Entries);
            Assert.Equal((ushort)0x1ED, e.PosixPermissions);
            Assert.Equal("script", e.Comment);
            Assert.Equal("archive", edited.Comment);
            using var z2 = ZipFile.OpenRead(path);
            using var result = new MemoryStream();
            Assert.Single(z2.Entries).Open().CopyTo(result);
            Assert.True(payload.AsSpan().SequenceEqual(result.ToArray()));
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void ZipReadsSmallIncompressibleSourceOnce()
    {
        var dir = TestData.TempDir();
        try
        {
            var path = Path.Combine(dir, "small.zip");
            var data = TestData.Random(192000);
            int opens = 0, progress = 0;
            var writer = new ZipWriter(path);
            writer.AddStream("a.bin", data.Length, DateTime.Now, () =>
            {
                opens++;
                return new MemoryReadStream(data);
            }, n => progress += n);
            writer.Finish();
            Assert.Equal(1, opens);
            Assert.Equal(data.Length, progress);
            using var zip = ZipFile.OpenRead(path);
            var item = Assert.Single(zip.Entries);
            Assert.Equal(item.Length, item.CompressedLength);
            using var result = new MemoryStream();
            item.Open().CopyTo(result);
            Assert.True(data.AsSpan().SequenceEqual(result.ToArray()));
        }
        finally { Directory.Delete(dir, true); }
    }

    static int PayloadStart(byte[] zip) => 30 + BinaryPrimitives.ReadUInt16LittleEndian(zip.AsSpan(26))
                                              + BinaryPrimitives.ReadUInt16LittleEndian(zip.AsSpan(28));

    [Fact]
    public void ZipReadAheadRespectsSkipsCrcTimeAndCancellation()
    {
        string dir = TestData.TempDir();
        int old = EngineThreads.Count;
        try
        {
            string path = Path.Combine(dir, "batch.zip");
            var stamp = new DateTime(2021, 3, 2, 1, 2, 4, DateTimeKind.Local);
            var writer = new ZipWriter(path);
            for (int i = 0; i < 20; i++)
            {
                var raw = TestData.Text(i == 5 ? 123 : (700000 + i));
                writer.AddStream($"m{i}.txt", raw.Length, stamp, () => new MemoryReadStream(raw));
            }
            writer.Finish();
            // Change only the second member's central CRC. Its read must reach EOF.
            var bytes = File.ReadAllBytes(path);
            int first = (int)BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(bytes.Length - 6));
            int second = first + 46 + BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(first + 28))
                                    + BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(first + 30))
                                    + BinaryPrimitives.ReadUInt16LittleEndian(bytes.AsSpan(first + 32));
            Assert.Equal(0x02014b50u, BinaryPrimitives.ReadUInt32LittleEndian(bytes.AsSpan(second)));
            bytes[second + 16] ^= 1;
            File.WriteAllBytes(path, bytes);
            using var archive = Archive.Open(path);
            EngineThreads.Count = 4;
            using (var ahead = ZipReadAhead.Create(archive.Reader, archive.Entries))
            {
                Assert.NotNull(ahead);
                using (var firstResult = ahead.Open(0)) Assert.NotNull(firstResult);
                Assert.Equal(ArchiveErrorCode.CrcMismatch, Assert.Throws<ArchiveException>(() => ahead.Open(1)).Code);
                using (var thirdResult = ahead.Open(2)) Assert.NotNull(thirdResult);
                Assert.Null(ahead.Open(5));
            }
            var check = Extractor.Test(archive, new JobCallbacks());
            Assert.StartsWith("m1.txt:", Assert.Single(check.Errors));
            Assert.Equal(19, check.ProcessedFiles);
            foreach (int threads in new[] { 1, 4 })
            {
                EngineThreads.Count = threads;
                string dest = Path.Combine(dir, $"out{threads}");
                Directory.CreateDirectory(dest);
                var preserved = Path.Combine(dest, "m1.txt");
                File.WriteAllText(preserved, "existing");
                int owner = Environment.CurrentManagedThreadId;
                var order = new List<string>();
                long last = 0;
                var cb = new JobCallbacks
                {
                    AskOverwrite = (entry, _) =>
                    {
                        Assert.Equal(owner, Environment.CurrentManagedThreadId);
                        Assert.Equal("m1.txt", entry.Path);
                        return OverwriteDecision.Skip;
                    },
                    Progress = (done, _, name) =>
                    {
                        Assert.Equal(owner, Environment.CurrentManagedThreadId);
                        Assert.True(last <= done);
                        if (name.Length > 0 && order.LastOrDefault() != name) order.Add(name);
                        last = done;
                    }
                };
                var report = Extractor.Extract(archive, new ExtractOptions(dest), cb);
                Assert.True(report.Ok, string.Join(" ", report.Errors));
                Assert.Equal(19, report.ProcessedFiles);
                Assert.Equal(archive.Entries.Select(e => e.Path), order);
                Assert.Equal("existing", File.ReadAllText(preserved));
                for (int i = 0; i < 20; i++)
                {
                    if (i == 1) continue;
                    var output = Path.Combine(dest, $"m{i}.txt");
                    Assert.True(TestData.Text(i == 5 ? 123 : 700000 + i).AsSpan().SequenceEqual(File.ReadAllBytes(output)));
                    Assert.Equal(stamp, File.GetLastWriteTime(output));
                }
            }
            string cancel = Path.Combine(dir, "cancel");
            bool stop = false;
            var hooks = new JobCallbacks { Progress = (n, _, _) => stop = n > 0, IsCancelled = () => stop };
            Assert.True(Extractor.Extract(archive, new ExtractOptions(cancel), hooks).Cancelled);
            Assert.Empty(Directory.EnumerateFiles(cancel));
            stop = false;
            var stopped = Extractor.Test(archive, hooks);
            Assert.True(stopped.Cancelled);
            Assert.Empty(stopped.Errors);
            Assert.Equal(0, stopped.ProcessedFiles);
            foreach (int threads in new[] { 1, 4 })
            {
                EngineThreads.Count = threads;
                var dest = Path.Combine(dir, $"replace{threads}");
                Directory.CreateDirectory(dest);
                string good = Path.Combine(dest, "m0.txt"), bad = Path.Combine(dest, "m1.txt");
                File.WriteAllText(good, "must survive");
                File.WriteAllText(bad, "must survive");
                var options = new ExtractOptions(dest)
                {
                    Overwrite = OverwritePolicy.Overwrite, Entries = archive.Entries.Take(2).ToArray()
                };
                stop = false;
                Assert.True(Extractor.Extract(archive, options, hooks).Cancelled);
                Assert.Equal("must survive", File.ReadAllText(good));
                var report = Extractor.Extract(archive, options, new JobCallbacks());
                Assert.Single(report.Errors);
                Assert.True(TestData.Text(700000).AsSpan().SequenceEqual(File.ReadAllBytes(good)));
                Assert.Equal("must survive", File.ReadAllText(bad));
                Assert.Equal(new[] { good, bad }, Directory.GetFiles(dest).Order());
            }
        }
        finally
        {
            EngineThreads.Count = old;
            Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void ZipReadAheadReusesBlocksAndPreservesVerificationProgress()
    {
        string dir = TestData.TempDir();
        int old = EngineThreads.Count;
        try
        {
            string path = Path.Combine(dir, "chunks.zip");
            var writer = new ZipWriter(path);
            const int block = 256 << 10;
            int[] sizes = [block - 1, block, block + 1, 3 * block, 2 * block + 19, 4096];
            for (int i = 0; i < sizes.Length; i++)
            {
                var raw = new byte[sizes[i]];
                raw.AsSpan().Fill((byte)(i + 1));
                writer.AddStream($"{i}.bin", raw.Length, DateTime.Now, () => new MemoryReadStream(raw));
            }
            writer.Finish();
            using var archive = Archive.Open(path);
            EngineThreads.Count = 2;
            using (var ahead = ZipReadAhead.Create(archive.Reader, archive.Entries))
            {
                Assert.NotNull(ahead);
                foreach (int i in new[] { 0, 1, 3, 4, 5 })
                {
                    using var result = ahead.Open(i);
                    Assert.NotNull(result);
                    var sink = new MemoryWriteStream();
                    int count = 0;
                    result.CopyTo(sink, n => count += n);
                    Assert.Equal(sizes[i], count);
                    Assert.Equal(sizes[i], sink.Count);
                    Assert.False(sink.Data.AsSpan().ContainsAnyExcept((byte)(i + 1)));
                    result.Dispose();
                    Assert.Throws<ObjectDisposedException>(() => result.CopyTo(sink, _ => { }));
                }
            }
            int owner = Environment.CurrentManagedThreadId;
            var chunks = new List<int>();
            long last = 0;
            var check = Extractor.Test(archive, new JobCallbacks
            {
                Progress = (done, total, _) =>
                {
                    Assert.Equal(owner, Environment.CurrentManagedThreadId);
                    Assert.Equal(sizes.Sum(), total);
                    chunks.Add((int)(done - last));
                    last = done;
                }
            });
            Assert.True(check.Ok, string.Join(" ", check.Errors));
            Assert.Equal(sizes.Length, check.ProcessedFiles);
            Assert.Equal(new[] { block - 1, block, block, 1, block, block, block, block, block, 19, 4096 }, chunks);
        }
        finally
        {
            EngineThreads.Count = old;
            Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void EditRetainsCheckedDeflateAndLeavesOriginalOnFailure()
    {
        var dir = TestData.TempDir();
        try
        {
            string path = Path.Combine(dir, "edit.zip");
            var raw = TestData.Text(750000);
            using (var zip = ZipFile.Open(path, ZipArchiveMode.Create))
            {
                using (var file = zip.CreateEntry("keep.txt", CompressionLevel.Fastest).Open()) file.Write(raw);
                zip.CreateEntry("drop/");
            }
            byte[] original = File.ReadAllBytes(path);
            int start = PayloadStart(original);
            int packed = (int)BinaryPrimitives.ReadUInt32LittleEndian(original.AsSpan(18));
            Assert.InRange(packed, 1, raw.Length - 1);
            var cb = new JobCallbacks { IsCancelled = () => true };
            using (var a = Archive.Open(path))
                Assert.True(ArchiveEditor.Modify(a, [], removing: ["drop"], callbacks: cb).Cancelled);
            Assert.True(original.AsSpan().SequenceEqual(File.ReadAllBytes(path)));
            using (var a = Archive.Open(path)) Assert.True(ArchiveEditor.Modify(a, [], removing: ["drop"]).Ok);
            byte[] edited = File.ReadAllBytes(path);
            Assert.True(original.AsSpan(start, packed).SequenceEqual(edited.AsSpan(PayloadStart(edited), packed)));
            using (var zip = ZipFile.OpenRead(path)) Assert.Equal("keep.txt", Assert.Single(zip.Entries).FullName);
            original[start] |= 6; // reserved block type
            File.WriteAllBytes(path, original);
            using (var a = Archive.Open(path)) Assert.False(ArchiveEditor.Modify(a, [], removing: ["drop"]).Ok);
            Assert.True(original.AsSpan().SequenceEqual(File.ReadAllBytes(path)));
            Assert.Single(Directory.EnumerateFiles(dir));
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void VolumePatchAndTruncateOnBothSidesOfFlush()
    {
        string dir = TestData.TempDir();
        try
        {
            string path = Path.Combine(dir, "volume");
            using var w = new VolumeWriter(path);
            w.Write(new byte[(1 << 20) + 33]);
            w.Patch(0, 1 << 20, [99, 88]);
            w.Truncate((1 << 20) + 2);
            w.Patch(0, 15, [31, 32]);
            w.Truncate(25);
            w.Write([1, 2]);
            w.Finish();
            var expected = new byte[27];
            (expected[15], expected[16], expected[25], expected[26]) = (31, 32, 1, 2);
            Assert.Equal(expected, File.ReadAllBytes(path));
            Assert.Equal(expected.Length, w.TotalWritten);
        }
        finally { Directory.Delete(dir, true); }
    }
}
