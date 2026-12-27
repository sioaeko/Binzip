// SPDX-License-Identifier: MIT
// BinzipEngine - engine-wide parallelism: the thread budget, an ordered pipeline that runs
// independent units of work on all cores, and a pool of reusable scratch contexts.
//
// Codecs cut their input into fixed units, so what they write never depends on how many
// threads ran, only on the input and the options.

namespace Binzip.Engine;

/// <summary>How many threads the engine may use.</summary>
public static class EngineThreads
{
    static int _count = Initial();

    static int Initial()
    {
        var env = Environment.GetEnvironmentVariable("BINZIP_THREADS");
        if (int.TryParse(env, out int n) && n >= 1) return Math.Min(n, 64);
        return Math.Clamp(Environment.ProcessorCount, 1, 32);
    }

    /// <summary>
    /// Threads used by compressors and decompressors, at least 1 (1 keeps all work on the
    /// calling thread). Defaults to the number of logical cores, or BINZIP_THREADS when set.
    /// The bytes an encoder produces never depend on this value.
    /// </summary>
    public static int Count
    {
        get => Volatile.Read(ref _count);
        set => Volatile.Write(ref _count, Math.Clamp(value, 1, 64));
    }

    [ThreadStatic] static int t_jobDepth;

    /// <summary>True while the current thread is running a pipeline job.</summary>
    internal static bool InsideJob => t_jobDepth > 0;

    internal static T RunJob<T>(Func<T> job)
    {
        t_jobDepth++;
        try { return job(); }
        finally { t_jobDepth--; }
    }
}

/// <summary>
/// Runs jobs on the thread pool and hands their results to <c>consume</c> in submission
/// order, always on the thread that owns the pipeline. At most <c>maxPending</c> results
/// are outstanding, which bounds the memory held by units in flight.
/// </summary>
/// <remarks>
/// A job's exception is rethrown on the owner thread when its result is due. A pipeline
/// created inside another pipeline's job, or with a one-thread budget, runs every job
/// inline, so nested use can never wait on the pool.
/// </remarks>
internal sealed class OrderedPipeline<T> : IDisposable
{
    readonly Queue<Task<T>> _pending = new();
    readonly Action<T> _consume;
    readonly int _maxPending;

    public OrderedPipeline(Action<T> consume, int maxPending = 0)
    {
        _consume = consume;
        int threads = EngineThreads.Count;
        IsInline = threads <= 1 || EngineThreads.InsideJob;
        _maxPending = maxPending > 0 ? maxPending : threads * 2;
    }

    /// <summary>True when jobs run on the calling thread inside <c>Submit</c>.</summary>
    public bool IsInline { get; }

    /// <summary>Results not yet handed to the consumer.</summary>
    public int Pending => _pending.Count;

    /// <summary>
    /// Queues a job. Blocks while <c>maxPending</c> results are outstanding, and delivers
    /// every result that is already complete.
    /// </summary>
    public void Submit(Func<T> job)
    {
        if (IsInline)
        {
            _consume(job());
            return;
        }
        while (_pending.Count >= _maxPending) _consume(Take());
        Enqueue(job);
        TryDrain();
    }

    // Pull mode for independent ZIP reads. The owner limits both queued
    // bytes and job count, and observes each result only when it is needed.
    internal void Enqueue(Func<T> job)
    {
        if (IsInline || Pending >= _maxPending) throw new InvalidOperationException();
        _pending.Enqueue(Task.Run(() => EngineThreads.RunJob(job)));
    }

    /// <summary>Delivers the results that are ready, in order, without waiting.</summary>
    public void TryDrain()
    {
        while (_pending.Count > 0 && _pending.Peek().IsCompleted) _consume(Take());
    }

    /// <summary>Waits for and delivers everything submitted so far.</summary>
    public void Drain()
    {
        while (_pending.Count > 0) _consume(Take());
    }

    internal T Take() => _pending.Dequeue().GetAwaiter().GetResult();

    /// <summary>Waits for jobs still in flight; their results and errors are dropped.</summary>
    public void Dispose()
    {
        while (_pending.Count > 0)
        {
            try { _pending.Dequeue().GetAwaiter().GetResult(); }
            catch { /* the stream is being abandoned */ }
        }
    }
}

/// <summary>
/// Free list of scratch contexts (hash tables, symbol buffers ...) shared by all streams of
/// one codec, so thousands of short streams do not each allocate and clear their tables.
/// </summary>
internal sealed class ContextPool<T> where T : class
{
    readonly Stack<T> _free = new();
    readonly Func<T> _make;
    readonly int _capacity;

    public ContextPool(Func<T> make, int capacity = 0)
    {
        _make = make;
        _capacity = capacity > 0 ? capacity : 2 * Math.Clamp(Environment.ProcessorCount, 1, 32) + 2;
    }

    public T Rent()
    {
        lock (_free)
        {
            if (_free.Count > 0) return _free.Pop();
        }
        return _make();
    }

    public void Return(T context)
    {
        lock (_free)
        {
            if (_free.Count < _capacity)
            {
                _free.Push(context);
                return;
            }
        }
        (context as IDisposable)?.Dispose();
    }
}
