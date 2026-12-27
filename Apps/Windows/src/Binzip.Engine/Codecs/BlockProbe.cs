// SPDX-License-Identifier: MIT
// Binzip.Engine - deterministic selection of incompressible regions.
using System.Buffers;
using System.Buffers.Binary;
using System.Runtime.CompilerServices;

namespace Binzip.Engine;

internal static class BlockProbe
{
    internal const int Region = 65536;
    const int Slots = 65536;

    // Bits represent 64 KiB spans in a unit of at most 4 MiB.
    public static ulong All(int length) => ulong.MaxValue >> (63 - (length - 1) / Region);

    public static bool PreferStored(ReadOnlySpan<byte> data, byte[][] history)
        => data.Length >= 32768 && StoredMask(data, history) == All(data.Length);

    // First rule out structured data. Sampling 16 short runs keeps the cost small.
    static bool LooksUniform(ReadOnlySpan<byte> region)
    {
        Span<int> frequencies = stackalloc int[256];
        Span<int> differences = stackalloc int[256];
        frequencies.Clear();
        differences.Clear();
        int stride = region.Length / 16;
        for (int i = 0; i < 16; i++)
        {
            var sample = region.Slice(i * stride, 256);
            int previous = sample[^1];
            foreach (byte b in sample)
            {
                frequencies[b]++;
                differences[(b - previous) & 255]++;
                previous = b;
            }
        }
        // A flat histogram alone can hide simple deltas or repeated byte pairs.
        int deviation = 0, correlation = 0;
        foreach (int f in frequencies) deviation += (f - 16) * (f - 16);
        foreach (int f in differences) correlation += (f - 16) * (f - 16);
        return deviation <= 6200 && correlation <= 6200;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static int Key(ulong word) => (int)(((uint)word * 0x9E3779B1u) >> 16);

    public static ulong StoredMask(ReadOnlySpan<byte> data, byte[][] history)
    {
        if (data.Length < 32768) return 0;
        ulong mask = 0;
        for (int start = 0; start < data.Length; start += Region)
        {
            int length = Math.Min(Region, data.Length - start);
            if (length >= 4096 && LooksUniform(data.Slice(start, length)))
                mask |= 1UL << (start / Region);
        }
        if (mask == 0) return 0;

        // Spread anchors across the entire history, even at level 9. Dense probes
        // at all alignments detect shifted duplicates with a nearly flat histogram.
        int historyBytes = history.Length > 0 ? history.Length * history[0].Length : 0;
        int step = 16;
        while ((long)step * Slots < historyBytes + data.Length) step *= 2;
        var tags = ArrayPool<ulong>.Shared.Rent(Slots);
        try
        {
            Array.Clear(tags, 0, Slots);
            foreach (var previous in history)
                for (int p = 0; p <= previous.Length - 8; p += step)
                {
                    ulong word = BinaryPrimitives.ReadUInt64LittleEndian(previous.AsSpan(p));
                    tags[Key(word)] = word;
                }
            for (int start = 0; start < data.Length; start += Region)
            {
                ulong bit = 1UL << (start / Region);
                int end = Math.Min(data.Length, start + Region);
                int hits = 0;
                for (int p = start; p <= end - 8; p += step)
                {
                    ulong word = BinaryPrimitives.ReadUInt64LittleEndian(data[p..]);
                    int key = Key(word);
                    if ((mask & bit) != 0)
                    {
                        if (tags[key] == word) hits++;
                        if ((p & 2047) == 0 && p + step + 7 <= end)
                        {
                            for (int k = 1; k < step; k++)
                            {
                                ulong v = BinaryPrimitives.ReadUInt64LittleEndian(data[(p + k)..]);
                                if (tags[Key(v)] == v) hits++;
                            }
                        }
                        if (hits >= 3) mask &= ~bit;
                    }
                    tags[key] = word;
                }
            }
            return mask;
        }
        finally { ArrayPool<ulong>.Shared.Return(tags, clearArray: true); }
    }
}
