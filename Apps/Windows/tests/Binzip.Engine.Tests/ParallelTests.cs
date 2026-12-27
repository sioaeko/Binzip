using Xunit;

namespace Binzip.Engine.Tests;

/// <summary>EngineThreads.Count is process-wide, so tests that change it must not overlap.</summary>
[CollectionDefinition("EngineThreads", DisableParallelization = true)]
public class EngineThreadsCollection { }

[Collection("EngineThreads")]
public class ParallelTests
{
    static void WithThreads(int count, Action body)
    {
        int saved = EngineThreads.Count;
        EngineThreads.Count = count;
        try { body(); }
        finally { EngineThreads.Count = saved; }
    }

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(8)]
    public void ResultsArriveInSubmissionOrder(int threads) => WithThreads(threads, () =>
    {
        var got = new List<int>();
        int owner = Environment.CurrentManagedThreadId;
        using var pipeline = new OrderedPipeline<int>(v =>
        {
            Assert.Equal(owner, Environment.CurrentManagedThreadId);
            got.Add(v);
        });
        Assert.Equal(threads == 1, pipeline.IsInline);
        for (int i = 0; i < 200; i++)
        {
            int n = i;
            // Later jobs finish sooner, so order must come from the pipeline, not from timing.
            pipeline.Submit(() =>
            {
                Thread.SpinWait((200 - n) * 2000);
                return n;
            });
        }
        pipeline.Drain();
        Assert.Equal(Enumerable.Range(0, 200), got);
        Assert.Equal(0, pipeline.Pending);
    });

    [Fact]
    public void PendingResultsAreBounded() => WithThreads(8, () =>
    {
        int delivered = 0, submitted = 0, worst = 0;
        using var pipeline = new OrderedPipeline<int>(_ => delivered++, maxPending: 3);
        for (int i = 0; i < 100; i++)
        {
            pipeline.Submit(() => { Thread.SpinWait(20000); return 0; });
            submitted++;
            worst = Math.Max(worst, submitted - delivered);
        }
        pipeline.Drain();
        Assert.Equal(100, delivered);
        Assert.InRange(worst, 1, 3);
    });

    [Fact]
    public void JobErrorSurfacesInOrderOnTheOwner() => WithThreads(4, () =>
    {
        var got = new List<int>();
        using var pipeline = new OrderedPipeline<int>(got.Add);
        var error = Assert.Throws<ArchiveException>(() =>
        {
            for (int i = 0; i < 50; i++)
            {
                int n = i;
                pipeline.Submit(() => n == 20 ? throw new ArchiveException(ArchiveErrorCode.Corrupted, "job 20") : n);
            }
            pipeline.Drain();
        });
        Assert.Equal(ArchiveErrorCode.Corrupted, error.Code);
        Assert.Equal(Enumerable.Range(0, 20), got);
    });

    [Fact]
    public void DisposeWaitsForJobsInFlight() => WithThreads(4, () =>
    {
        int finished = 0;
        var pipeline = new OrderedPipeline<int>(_ => { });
        for (int i = 0; i < 6; i++)
            pipeline.Submit(() => { Thread.Sleep(30); Interlocked.Increment(ref finished); return 0; });
        pipeline.Dispose();
        Assert.Equal(6, Volatile.Read(ref finished));
    });

    [Fact]
    public void NestedPipelineRunsInline() => WithThreads(4, () =>
    {
        var inner = new List<bool>();
        using var outer = new OrderedPipeline<bool>(inner.Add);
        for (int i = 0; i < 8; i++)
        {
            outer.Submit(() =>
            {
                int thread = Environment.CurrentManagedThreadId;
                bool sameThread = true;
                using var nested = new OrderedPipeline<int>(_ => { });
                for (int k = 0; k < 4; k++)
                    nested.Submit(() => { sameThread &= Environment.CurrentManagedThreadId == thread; return k; });
                return nested.IsInline && sameThread;
            });
        }
        outer.Drain();
        Assert.Equal(8, inner.Count);
        Assert.All(inner, Assert.True);
    });

    [Fact]
    public void ContextPoolReusesAndCapsItsFreeList()
    {
        int made = 0;
        var pool = new ContextPool<object>(() => { made++; return new object(); }, capacity: 2);
        var a = pool.Rent();
        var b = pool.Rent();
        var c = pool.Rent();
        pool.Return(a);
        pool.Return(b);
        pool.Return(c); // over capacity: dropped
        Assert.Equal(3, made);
        Assert.Same(b, pool.Rent());
        Assert.Same(a, pool.Rent());
        Assert.NotSame(c, pool.Rent());
        Assert.Equal(4, made);
    }

    [Fact]
    public void Crc32CombineMatchesOnePass()
    {
        var data = TestData.Random(300_007);
        foreach (int split in new[] { 0, 1, 7, 8, 255, 65536, 150_000, 300_006, 300_007 })
        {
            uint a = Crc32.Checksum(data.AsSpan(0, split));
            uint b = Crc32.Checksum(data.AsSpan(split));
            Assert.Equal(Crc32.Checksum(data), Crc32.Combine(a, b, data.Length - split));
        }
        // Folding many units in order, as the parallel writers do.
        uint folded = 0;
        for (int offset = 0; offset < data.Length; offset += 4099)
        {
            int n = Math.Min(4099, data.Length - offset);
            folded = Crc32.Combine(folded, Crc32.Checksum(data.AsSpan(offset, n)), n);
        }
        Assert.Equal(Crc32.Checksum(data), folded);
    }
}
