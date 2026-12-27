// SPDX-License-Identifier: MIT
// BinzipEngine - legacy code page decoding (CP949, CP932, CP936, CP950, CP437, ...) and
// automatic detection for archive member names.

using System.Globalization;
using System.Text;

namespace Binzip.Engine;

public sealed record CodePage(int Id, string Label)
{
    public static readonly CodePage Auto = new(0, "Auto");
    public static readonly CodePage Utf8 = new(65001, "Unicode (UTF-8)");
    public static readonly IReadOnlyList<CodePage> All =
    [
        Auto, Utf8,
        new(949, "Korean (CP949)"),
        new(932, "Japanese (Shift-JIS)"),
        new(936, "Chinese Simplified (GBK)"),
        new(950, "Chinese Traditional (Big5)"),
        new(437, "DOS US (CP437)"),
        new(850, "DOS Western (CP850)"),
        new(866, "DOS Cyrillic (CP866)"),
        new(1250, "Central European (CP1250)"),
        new(1251, "Cyrillic (CP1251)"),
        new(1252, "Western (CP1252)"),
        new(1253, "Greek (CP1253)"),
        new(1254, "Turkish (CP1254)"),
        new(1255, "Hebrew (CP1255)"),
        new(1256, "Arabic (CP1256)"),
        new(874, "Thai (CP874)"),
    ];
}

public static class TextDecoding
{
    static TextDecoding()
    {
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
    }

    static readonly char[] Cp437High =
    [
        'Ç', 'ü', 'é', 'â', 'ä', 'à', 'å', 'ç', 'ê', 'ë', 'è', 'ï', 'î', 'ì', 'Ä', 'Å',
        'É', 'æ', 'Æ', 'ô', 'ö', 'ò', 'û', 'ù', 'ÿ', 'Ö', 'Ü', '¢', '£', '¥', '₧', 'ƒ',
        'á', 'í', 'ó', 'ú', 'ñ', 'Ñ', 'ª', 'º', '¿', '⌐', '¬', '½', '¼', '¡', '«', '»',
        '░', '▒', '▓', '│', '┤', '╡', '╢', '╖', '╕', '╣', '║', '╗', '╝', '╜', '╛', '┐',
        '└', '┴', '┬', '├', '─', '┼', '╞', '╟', '╚', '╔', '╩', '╦', '╠', '═', '╬', '╧',
        '╨', '╤', '╥', '╙', '╘', '╒', '╓', '╫', '╪', '┘', '┌', '█', '▄', '▌', '▐', '▀',
        'α', 'ß', 'Γ', 'π', 'Σ', 'σ', 'µ', 'τ', 'Φ', 'Θ', 'Ω', 'δ', '∞', 'φ', 'ε', '∩',
        '≡', '±', '≥', '≤', '⌠', '⌡', '÷', '≈', '°', '∙', '·', '√', 'ⁿ', '²', '■', ' ',
    ];

    static readonly UTF8Encoding StrictUtf8 = new(false, true);

    public static bool IsValidUtf8(ReadOnlySpan<byte> bytes)
    {
        try
        {
            StrictUtf8.GetCharCount(bytes);
            return true;
        }
        catch (DecoderFallbackException) { return false; }
    }

    public static bool IsAscii(ReadOnlySpan<byte> bytes)
    {
        foreach (var b in bytes) if (b >= 0x80) return false;
        return true;
    }

    /// <summary>Decodes bytes in the given Windows code page. Falls back to CP437 / lossy UTF-8.</summary>
    public static string Decode(ReadOnlySpan<byte> bytes, int codePage)
    {
        if (IsAscii(bytes)) return Encoding.ASCII.GetString(bytes);
        switch (codePage)
        {
            case 0:
            case 65001:
                if (IsValidUtf8(bytes)) return Encoding.UTF8.GetString(bytes);
                return Decode(bytes, 437);
            case 437:
                {
                    var chars = new char[bytes.Length];
                    for (int i = 0; i < bytes.Length; i++)
                        chars[i] = bytes[i] < 0x80 ? (char)bytes[i] : Cp437High[bytes[i] - 0x80];
                    return new string(chars);
                }
            default:
                return SystemDecode(bytes, codePage) ?? Decode(bytes, 437);
        }
    }

    /// <summary>Encodes a string in a code page (used for legacy ZipCrypto passwords). null if impossible.</summary>
    public static byte[]? Encode(string s, int codePage)
    {
        if (codePage is 0 or 65001) return Encoding.UTF8.GetBytes(s);
        try
        {
            var enc = Encoding.GetEncoding(codePage, EncoderFallback.ExceptionFallback, DecoderFallback.ExceptionFallback);
            return enc.GetBytes(s);
        }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or EncoderFallbackException)
        {
            return null;
        }
    }

    static string? SystemDecode(ReadOnlySpan<byte> bytes, int codePage)
    {
        try
        {
            var enc = Encoding.GetEncoding(codePage, EncoderFallback.ExceptionFallback, DecoderFallback.ExceptionFallback);
            return enc.GetString(bytes);
        }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or DecoderFallbackException)
        {
            return null;
        }
    }

    // MARK: detection

    struct DbcsScore
    {
        public bool Valid;
        public int Pairs;
        public int Strong;
    }

    static DbcsScore Score(List<byte[]> names, Func<byte, bool> lead, Func<byte, bool> trail,
                           Func<byte, byte, bool> strong, Func<byte, bool> single)
    {
        var s = new DbcsScore { Valid = true };
        foreach (var b in names)
        {
            int i = 0;
            while (i < b.Length)
            {
                byte c = b[i];
                if (c < 0x80 || single(c)) { i++; continue; }
                if (!lead(c) || i + 1 >= b.Length || !trail(b[i + 1])) { s.Valid = false; return s; }
                s.Pairs++;
                if (strong(c, b[i + 1])) s.Strong++;
                i += 2;
            }
        }
        return s;
    }

    /// <summary>Guesses the code page of raw names. Returns 0 when they are ASCII / valid UTF-8.</summary>
    public static int DetectCodePage(IEnumerable<byte[]> rawNames, string? preferredLanguage = null)
    {
        var suspicious = rawNames.Where(n => !IsAscii(n) && !IsValidUtf8(n)).ToList();
        if (suspicious.Count == 0) return 0;
        var kor = Score(suspicious, c => c >= 0x81 && c <= 0xFE,
                        t => (t >= 0x41 && t <= 0x5A) || (t >= 0x61 && t <= 0x7A) || (t >= 0x81 && t <= 0xFE),
                        (c, t) => c >= 0xB0 && c <= 0xC8 && t >= 0xA1 && t <= 0xFE, _ => false);
        var jpn = Score(suspicious, c => (c >= 0x81 && c <= 0x9F) || (c >= 0xE0 && c <= 0xFC),
                        t => (t >= 0x40 && t <= 0x7E) || (t >= 0x80 && t <= 0xFC),
                        (c, t) => (c == 0x82 && t >= 0x9F && t <= 0xF1) || (c == 0x83 && t >= 0x40 && t <= 0x96),
                        c => c >= 0xA1 && c <= 0xDF);
        var gbk = Score(suspicious, c => c >= 0x81 && c <= 0xFE, t => t >= 0x40 && t <= 0xFE && t != 0x7F,
                        (c, t) => c >= 0xB0 && c <= 0xF7 && t >= 0xA1, _ => false);
        var big5 = Score(suspicious, c => c >= 0x81 && c <= 0xFE,
                         t => (t >= 0x40 && t <= 0x7E) || (t >= 0xA1 && t <= 0xFE),
                         (c, _) => c >= 0xA4 && c <= 0xF9, _ => false);

        bool kanaStrong = jpn.Valid && jpn.Pairs > 0 && jpn.Strong * 2 >= jpn.Pairs;
        bool hangulStrong = kor.Valid && kor.Pairs > 0 && kor.Strong * 2 >= kor.Pairs;
        if (kanaStrong && !hangulStrong) return 932;

        var lang = preferredLanguage ?? CultureInfo.CurrentUICulture.Name;
        if (lang.Length == 0) lang = "ko";
        if (lang.StartsWith("ja") && jpn.Valid) return 932;
        if (lang.StartsWith("zh"))
        {
            if ((lang.Contains("Hant") || lang.Contains("TW") || lang.Contains("HK")) && big5.Valid) return 950;
            if (gbk.Valid) return 936;
        }
        if (lang.StartsWith("ko") && kor.Valid) return 949;
        if (hangulStrong) return 949;
        if (kanaStrong) return 932;
        if (kor.Valid && kor.Pairs > 0) return 949;
        if (gbk.Valid && gbk.Pairs > 0) return 936;
        if (big5.Valid && big5.Pairs > 0) return 950;
        if (jpn.Valid) return 932;
        return 437;
    }
}
