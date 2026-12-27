// SPDX-License-Identifier: MIT
// Binzip for Windows - display formatting for sizes, dates and durations.

using System.Globalization;

namespace Binzip.Core;

public static class Format
{
    static readonly string[] Units = ["B", "KB", "MB", "GB", "TB"];

    /// <summary>"1.23 MB" style sizes (1024 based, like Explorer).</summary>
    public static string Size(long bytes)
    {
        if (bytes < 0) return "";
        double v = bytes;
        int i = 0;
        while (v >= 1024 && i < Units.Length - 1) { v /= 1024; i++; }
        if (i == 0) return bytes.ToString("N0", CultureInfo.CurrentCulture) + " B";
        return v.ToString(v < 10 ? "0.00" : v < 100 ? "0.0" : "0", CultureInfo.CurrentCulture) + " " + Units[i];
    }

    public static string Date(DateTime? d) => d is DateTime v ? v.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) : "";

    public static string LongDate(DateTime? d) => d is DateTime v ? v.ToString("g", CultureInfo.CurrentCulture) : "";

    public static string Duration(TimeSpan t)
    {
        int s = (int)Math.Max(0, t.TotalSeconds);
        return s >= 3600 ? $"{s / 3600}:{s / 60 % 60:00}:{s % 60:00}" : $"{s / 60:00}:{s % 60:00}";
    }

    public static string Crc(uint? crc) => crc is uint c ? c.ToString("X8", CultureInfo.InvariantCulture) : "";
}
