using Binzip.Engine;
using Xunit;

namespace Binzip.Engine.Tests;

public sealed class RarStreamOptimizationTests
{
    const string Password = "test1234";

    [Theory]
    [InlineData("rar4_aes.rar")]
    [InlineData("rar5_aes.rar")]
    public void EncryptedCompressedEntriesCanBeReopenedAfterPartialReadAndWrongPassword(string fixture)
    {
        using var archive = Archive.Open(TestData.Fixture($"rar/{fixture}"));
        foreach (var entry in archive.Entries.Where(e => !e.IsDirectory).Reverse())
        {
            byte[] expected = TestData.FixtureBytes(entry.Path);
            Assert.Equal(expected[..17], archive.Reader.OpenEntry(entry, Password).ReadUpTo(17));
            Assert.Equal(ArchiveErrorCode.PasswordRequired,
                TestData.Code(() => archive.Reader.OpenEntry(entry, null).ReadAll()));
            Assert.Equal(ArchiveErrorCode.WrongPassword,
                TestData.Code(() => archive.Reader.OpenEntry(entry, "wrong").ReadAll()));

            // Reading through EOF also verifies the RAR5 keyed checksum. Reopening
            // must start CBC with the original IV, not reuse a partially read stream.
            Assert.Equal(expected, archive.Reader.OpenEntry(entry, Password).ReadAll());
            Assert.Equal(expected, archive.Reader.OpenEntry(entry, Password).ReadAll());
        }
    }

    [Theory]
    [InlineData("rar4_store.rar")]
    [InlineData("rar5_store.rar")]
    public void StoredEntriesCanBeReopenedAfterPartialRead(string fixture)
    {
        using var archive = Archive.Open(TestData.Fixture($"rar/{fixture}"));
        var entry = archive.Entries.Single(e => e.Path == "random.bin");
        byte[] expected = TestData.FixtureBytes("random.bin");
        Assert.Contains("Store", entry.Method);
        Assert.Equal(expected[..17], archive.Reader.OpenEntry(entry, null).ReadUpTo(17));
        Assert.Equal(expected, archive.Reader.OpenEntry(entry, null).ReadAll());
    }

    [Fact]
    public void EncryptedSolidVolumesDrainPartialMembersAndSupportReverseAccess()
    {
        using var archive = Archive.Open(TestData.Fixture("rar/rar4_aes_solid_split.part1.rar"));
        Assert.True(archive.IsSolid);
        Assert.Equal(2, archive.Volumes.Count);
        var files = archive.Entries.Where(e => !e.IsDirectory).ToArray();

        foreach (var entry in files)
        {
            byte[] expected = Expected(entry.Path);
            // Opening the next solid member must finish the previous partial member.
            Assert.Equal(expected.Take(17), archive.Reader.OpenEntry(entry, Password).ReadUpTo(17));
        }
        foreach (var entry in files.AsEnumerable().Reverse())
            Assert.Equal(Expected(entry.Path), archive.Reader.OpenEntry(entry, Password).ReadAll());
    }

    [Fact]
    public void EncryptedRar5VolumesRetainTargetChecksumKeyAcrossReopens()
    {
        using var archive = Archive.Open(TestData.Fixture("rar/rar5_aes_split.part1.rar"));
        Assert.Equal(2, archive.Volumes.Count);
        var entry = archive.Entries.Single(e => !e.IsDirectory);
        byte[] expected = TestData.FixtureBytes("text.txt");
        Assert.Equal(expected[..17], archive.Reader.OpenEntry(entry, Password).ReadUpTo(17));
        Assert.Equal(expected, archive.Reader.OpenEntry(entry, Password).ReadAll());
    }

    static byte[] Expected(string path) => path switch
    {
        "text.txt" => TestData.FixtureBytes("text.txt"),
        "tree/한글.txt" => TestData.FixtureBytes("korean.txt"),
        "tree/sub/small.txt" => TestData.FixtureBytes("text.txt")[..3000],
        "tree/sub/deeper/tail.bin" => TestData.FixtureBytes("random.bin")[..777],
        "tree/empty.txt" => [],
        _ => throw new InvalidOperationException($"Unexpected fixture entry: {path}"),
    };
}
