using System.Reflection;
using Binzip.Engine;
using Xunit;

namespace Binzip.Engine.Tests;

public sealed class RarDecoderDisposalTests
{
    [Fact]
    public void FailedPpmdHeaderReleasesItsNativeArenaWhenDecoderIsDisposed()
    {
        using var unpacker = new Rar3Unpacker(1 << 16, 1);
        // New PPMd model, order 2, one MiB arena; the range-coder bytes
        // are missing. Initialization allocates the arena before detecting EOF.
        Assert.Equal(ArchiveErrorCode.Truncated, TestData.Code(() =>
            unpacker.StartFile(new MemoryReadStream([0xA1, 0]), 1, false)));
        var model = Assert.IsType<Ppmd7Model>(PpmModel.GetValue(unpacker));
        Assert.False(IsDisposed(model));

        unpacker.Dispose();
        unpacker.Dispose();

        Assert.True(IsDisposed(model));
        Assert.Null(PpmModel.GetValue(unpacker));
        Assert.Throws<ObjectDisposedException>(() => unpacker.Read(new byte[1]));
        Assert.Throws<ObjectDisposedException>(() => unpacker.StartFile(new MemoryReadStream([]), 0, false));
        Assert.Throws<ObjectDisposedException>(() => unpacker.FinishFile());
    }

    [Fact]
    public void DisposingDecoderWithoutPpmdResourcesIsIdempotent()
    {
        using var unpacker = new Rar5Unpacker(1 << 16, 0, 0);
        unpacker.Dispose();
        unpacker.Dispose();
        Assert.Throws<ObjectDisposedException>(() => unpacker.Read(new byte[1]));
    }

    static readonly FieldInfo PpmModel = typeof(Rar3Unpacker)
        .GetField("_ppmModel", BindingFlags.Instance | BindingFlags.NonPublic)!;

    internal static bool IsDisposed(Ppmd7Model model) =>
        (bool)typeof(Ppmd7Model).GetField("_disposed", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(model)!;
}
