// SPDX-License-Identifier: MIT
// BinzipEngine - error type shared by every codec and format.

namespace Binzip.Engine;

public enum ArchiveErrorCode
{
    NotArchive,
    UnsupportedFormat,
    UnsupportedMethod,
    UnsupportedEncryption,
    Corrupted,
    Truncated,
    CrcMismatch,
    PasswordRequired,
    WrongPassword,
    Io,
    UnsafePath,
    Cancelled,
    InvalidArgument,
    MissingVolume,
}

public sealed class ArchiveException : Exception
{
    public ArchiveErrorCode Code { get; }
    public string Detail { get; }

    public ArchiveException(ArchiveErrorCode code, string detail = "") : base(Describe(code, detail))
    {
        Code = code;
        Detail = detail;
    }

    public static string BaseText(ArchiveErrorCode code) => code switch
    {
        ArchiveErrorCode.NotArchive => "Not an archive or unknown format",
        ArchiveErrorCode.UnsupportedFormat => "Unsupported archive format",
        ArchiveErrorCode.UnsupportedMethod => "Unsupported compression method",
        ArchiveErrorCode.UnsupportedEncryption => "Unsupported encryption method",
        ArchiveErrorCode.Corrupted => "The data is corrupted",
        ArchiveErrorCode.Truncated => "Unexpected end of data (archive is truncated)",
        ArchiveErrorCode.CrcMismatch => "CRC mismatch",
        ArchiveErrorCode.PasswordRequired => "A password is required",
        ArchiveErrorCode.WrongPassword => "Wrong password",
        ArchiveErrorCode.Io => "I/O error",
        ArchiveErrorCode.UnsafePath => "Unsafe path blocked",
        ArchiveErrorCode.Cancelled => "Cancelled",
        ArchiveErrorCode.InvalidArgument => "Invalid argument",
        ArchiveErrorCode.MissingVolume => "A volume of the split archive is missing",
        _ => code.ToString(),
    };

    static string Describe(ArchiveErrorCode code, string detail)
    {
        var b = BaseText(code);
        return detail.Length == 0 ? b : $"{b}: {detail}";
    }

    internal static ArchiveException Corrupt(string m) => new(ArchiveErrorCode.Corrupted, m);
    internal static ArchiveException Truncated(string m = "") => new(ArchiveErrorCode.Truncated, m);
}
