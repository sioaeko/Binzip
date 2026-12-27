// SPDX-License-Identifier: MIT
// Binzip.Engine - bounded block scheduling shared by the Deflate and LZMA2 writers.

namespace Binzip.Engine;

/// <summary>
/// Coalesce arbitrary input writes on fixed boundaries. A worker owns its input and returns
/// a byte-aligned fragment. Only the calling thread touches the output or its filters.
/// </summary>
internal sealed class BlockEncoder : IWriteStream, IDisposable
{
    internal readonly record struct Block(byte[] Data, int Count, byte[][] History, bool Last)
    {
        public int HistoryLength => History.Length == 0 ? 0 : History[0].Length * History.Length;
        public ReadOnlySpan<byte> Bytes => Data.AsSpan(0, Count);
    }

    readonly int _unit, _historySize;
    readonly Func<Block, byte[]> _encode;
    readonly IWriteStream _output;
    readonly OrderedPipeline<byte[]> _jobs;
    byte[] _input = [];
    byte[][] _history = [];
    int _used;
    bool _closed;

    public BlockEncoder(IWriteStream output, int unit, int historySize, int parallelism,
                        Func<Block, byte[]> encode)
    {
        _output = output;
        _unit = unit;
        _historySize = historySize;
        _encode = encode;
        _jobs = new OrderedPipeline<byte[]>(bytes => output.Write(bytes),
            Math.Min(EngineThreads.Count, parallelism));
    }

    internal bool IsClosed => _closed;

    public void Write(ReadOnlySpan<byte> data)
    {
        if (_closed) throw new InvalidOperationException("encoder already finished");
        while (!data.IsEmpty)
        {
            // Hold a full final unit until there is another byte. No empty sentinel block.
            if (_used == _unit) Submit(false);
            int n = Math.Min(data.Length, _unit - _used);
            if (_input.Length < _used + n)
            {
                // A stream of full I/O buffers nearly always fills the whole unit.
                int capacity = n >= 128 * 1024 ? _unit : Math.Min(_unit, Math.Max(_used + n, _input.Length * 2));
                var bytes = GC.AllocateUninitializedArray<byte>(capacity);
                _input.AsSpan(0, _used).CopyTo(bytes);
                _input = bytes;
            }
            data[..n].CopyTo(_input.AsSpan(_used));
            _used += n;
            data = data[n..];
        }
    }

    void Submit(bool last)
    {
        var block = new Block(_input, _used, _history, last);
        _input = [];
        _used = 0;
        _history = last ? [] : NextHistory(block);
        var encode = _encode;
        if (last && _jobs.Pending == 0) _output.Write(encode(block));
        else _jobs.Submit(() => encode(block));
    }

    // Retain whole preceding units by reference. Never copy a large LZMA dictionary
    // just to move the window forward. Short Deflate histories need only a tail.
    byte[][] NextHistory(Block block)
    {
        if (_historySize == 0) return [];
        if (_historySize < _unit) return [block.Bytes[^_historySize..].ToArray()];
        int keep = Math.Min(_historySize / _unit - 1, block.History.Length);
        var next = new byte[keep + 1][];
        Array.Copy(block.History, block.History.Length - keep, next, 0, keep);
        next[keep] = block.Data;
        return next;
    }

    public void Finish()
    {
        if (_closed) return;
        try
        {
            Submit(true);
            _jobs.Drain();
        }
        finally { Dispose(); }
    }

    public void Dispose()
    {
        _closed = true;
        _input = [];
        _history = [];
        _jobs.Dispose();
    }
}
