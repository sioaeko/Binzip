// SPDX-License-Identifier: MIT
// BinzipEngine - legacy code page decoding (CP949, CP932, CP936, CP950, CP437, ...) and
// automatic detection for archive member names.
//
// Conversion uses the operating system: CoreFoundation on Apple platforms, iconv on
// Linux and MultiByteToWideChar on Windows. CP437 is built in so ZIP fallback always works.

import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if os(Windows)
import WinSDK
#endif

public struct CodePage: Hashable, Sendable {
    public let id: Int
    public let label: String

    public static let auto = CodePage(id: 0, label: "Auto")
    public static let utf8 = CodePage(id: 65001, label: "Unicode (UTF-8)")
    public static let all: [CodePage] = [
        .auto, .utf8,
        CodePage(id: 949, label: "Korean (CP949)"),
        CodePage(id: 932, label: "Japanese (Shift-JIS)"),
        CodePage(id: 936, label: "Chinese Simplified (GBK)"),
        CodePage(id: 950, label: "Chinese Traditional (Big5)"),
        CodePage(id: 437, label: "DOS US (CP437)"),
        CodePage(id: 850, label: "DOS Western (CP850)"),
        CodePage(id: 866, label: "DOS Cyrillic (CP866)"),
        CodePage(id: 1250, label: "Central European (CP1250)"),
        CodePage(id: 1251, label: "Cyrillic (CP1251)"),
        CodePage(id: 1252, label: "Western (CP1252)"),
        CodePage(id: 1253, label: "Greek (CP1253)"),
        CodePage(id: 1254, label: "Turkish (CP1254)"),
        CodePage(id: 1255, label: "Hebrew (CP1255)"),
        CodePage(id: 1256, label: "Arabic (CP1256)"),
        CodePage(id: 874, label: "Thai (CP874)"),
    ]
}

public enum TextDecoding {
    private static let cp437High: [UInt16] = [
        0x00C7, 0x00FC, 0x00E9, 0x00E2, 0x00E4, 0x00E0, 0x00E5, 0x00E7, 0x00EA, 0x00EB, 0x00E8, 0x00EF, 0x00EE, 0x00EC, 0x00C4, 0x00C5,
        0x00C9, 0x00E6, 0x00C6, 0x00F4, 0x00F6, 0x00F2, 0x00FB, 0x00F9, 0x00FF, 0x00D6, 0x00DC, 0x00A2, 0x00A3, 0x00A5, 0x20A7, 0x0192,
        0x00E1, 0x00ED, 0x00F3, 0x00FA, 0x00F1, 0x00D1, 0x00AA, 0x00BA, 0x00BF, 0x2310, 0x00AC, 0x00BD, 0x00BC, 0x00A1, 0x00AB, 0x00BB,
        0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255D, 0x255C, 0x255B, 0x2510,
        0x2514, 0x2534, 0x252C, 0x251C, 0x2500, 0x253C, 0x255E, 0x255F, 0x255A, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256C, 0x2567,
        0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256B, 0x256A, 0x2518, 0x250C, 0x2588, 0x2584, 0x258C, 0x2590, 0x2580,
        0x03B1, 0x00DF, 0x0393, 0x03C0, 0x03A3, 0x03C3, 0x00B5, 0x03C4, 0x03A6, 0x0398, 0x03A9, 0x03B4, 0x221E, 0x03C6, 0x03B5, 0x2229,
        0x2261, 0x00B1, 0x2265, 0x2264, 0x2320, 0x2321, 0x00F7, 0x2248, 0x00B0, 0x2219, 0x00B7, 0x221A, 0x207F, 0x00B2, 0x25A0, 0x00A0,
    ]

    public static func isValidUTF8(_ bytes: [UInt8]) -> Bool {
        String(bytes: bytes, encoding: .utf8) != nil
    }

    public static func isASCII(_ bytes: [UInt8]) -> Bool { bytes.allSatisfy { $0 < 0x80 } }

    /// Decodes bytes in the given Windows code page. Falls back to CP437 / lossy UTF-8.
    public static func decode(_ bytes: [UInt8], codePage: Int) -> String {
        if isASCII(bytes) { return String(decoding: bytes, as: UTF8.self) }
        switch codePage {
        case 0, 65001:
            if let text = String(bytes: bytes, encoding: .utf8) { return text }
            return decode(bytes, codePage: 437)
        case 437:
            return String(String.UnicodeScalarView(bytes.map { b in
                b < 0x80 ? Unicode.Scalar(b) : Unicode.Scalar(cp437High[Int(b) - 0x80])!
            }))
        default:
            if let s = systemDecode(bytes, codePage: codePage) { return s }
            return decode(bytes, codePage: 437)
        }
    }

    /// Encodes a string in a code page (used for legacy ZipCrypto passwords). nil if impossible.
    public static func encode(_ string: String, codePage: Int) -> [UInt8]? {
        if codePage == 0 || codePage == 65001 { return Array(string.utf8) }
        #if canImport(CoreFoundation) && !os(Linux) && !os(Windows)
        let enc = CFStringConvertEncodingToNSStringEncoding(CFStringConvertWindowsCodepageToEncoding(UInt32(codePage)))
        if enc != UInt(kCFStringEncodingInvalidId), let d = string.data(using: String.Encoding(rawValue: enc)) {
            return [UInt8](d)
        }
        return nil
        #elseif os(Windows)
        let wide = Array(string.utf16)
        let n = WideCharToMultiByte(UINT(codePage), 0, wide, Int32(wide.count), nil, 0, nil, nil)
        if n <= 0 { return nil }
        var out = [CChar](repeating: 0, count: Int(n))
        WideCharToMultiByte(UINT(codePage), 0, wide, Int32(wide.count), &out, n, nil, nil)
        return out.map { UInt8(bitPattern: $0) }
        #else
        for name in iconvNames(codePage) {
            if let out = iconvConvert(Array(string.utf8), from: "UTF-8", to: name) { return out }
        }
        return nil
        #endif
    }

    private static func systemDecode(_ bytes: [UInt8], codePage: Int) -> String? {
        #if canImport(CoreFoundation) && !os(Linux) && !os(Windows)
        let cfEnc = CFStringConvertWindowsCodepageToEncoding(UInt32(codePage))
        if cfEnc == kCFStringEncodingInvalidId { return nil }
        let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
        return String(data: Data(bytes), encoding: enc)
        #elseif os(Windows)
        let input = bytes.map { CChar(bitPattern: $0) }
        let n = input.withUnsafeBufferPointer { p in
            MultiByteToWideChar(UINT(codePage), DWORD(MB_ERR_INVALID_CHARS), p.baseAddress, Int32(p.count), nil, 0)
        }
        if n <= 0 { return nil }
        var wide = [WCHAR](repeating: 0, count: Int(n))
        let written = input.withUnsafeBufferPointer { p in
            wide.withUnsafeMutableBufferPointer { w in
                MultiByteToWideChar(UINT(codePage), 0, p.baseAddress, Int32(p.count), w.baseAddress, n)
            }
        }
        if written <= 0 { return nil }
        return String(decoding: wide[0..<Int(written)], as: UTF16.self)
        #else
        for name in iconvNames(codePage) {
            if let out = iconvConvert(bytes, from: name, to: "UTF-8") { return String(decoding: out, as: UTF8.self) }
        }
        return nil
        #endif
    }

    #if !canImport(Darwin) && !os(Windows)
    /// Charset names differ between glibc and musl; try the common spellings.
    private static func iconvNames(_ cp: Int) -> [String] {
        switch cp {
        case 949: return ["CP949", "UHC", "EUC-KR"]
        case 932: return ["CP932", "SHIFT_JIS", "SJIS"]
        case 936: return ["CP936", "GBK", "GB18030"]
        case 950: return ["CP950", "BIG5"]
        default: return ["CP\(cp)", "WINDOWS-\(cp)", "IBM\(cp)"]
        }
    }

    private static func iconvConvert(_ input: [UInt8], from: String, to: String) -> [UInt8]? {
        let cd = iconv_open(to, from)
        if cd == iconv_t(bitPattern: -1) { return nil }
        defer { iconv_close(cd) }
        var inBytes = input.map { CChar(bitPattern: $0) }
        var out = [CChar](repeating: 0, count: input.count * 4 + 16)
        var inLeft = inBytes.count
        var outLeft = out.count
        let ok: Bool = inBytes.withUnsafeMutableBufferPointer { ip in
            out.withUnsafeMutableBufferPointer { op in
                var inPtr: UnsafeMutablePointer<CChar>? = ip.baseAddress
                var outPtr: UnsafeMutablePointer<CChar>? = op.baseAddress
                return iconv(cd, &inPtr, &inLeft, &outPtr, &outLeft) != -1
            }
        }
        if !ok { return nil }
        return out[0..<(out.count - outLeft)].map { UInt8(bitPattern: $0) }
    }
    #endif

    // MARK: detection

    private struct DBCSScore { var valid = true; var pairs = 0; var strong = 0 }

    private static func score(_ names: [[UInt8]], lead: (UInt8) -> Bool, trail: (UInt8) -> Bool,
                              strong: (UInt8, UInt8) -> Bool, single: (UInt8) -> Bool) -> DBCSScore {
        var s = DBCSScore()
        for b in names {
            var i = 0
            while i < b.count {
                let c = b[i]
                if c < 0x80 || single(c) { i += 1; continue }
                guard lead(c), i + 1 < b.count, trail(b[i + 1]) else { s.valid = false; return s }
                s.pairs += 1
                if strong(c, b[i + 1]) { s.strong += 1 }
                i += 2
            }
        }
        return s
    }

    /// Guesses the code page of raw names. Returns 0 when they are ASCII / valid UTF-8.
    public static func detectCodePage(_ rawNames: [[UInt8]], preferredLanguage: String? = nil) -> Int {
        let suspicious = rawNames.filter { !isASCII($0) && !isValidUTF8($0) }
        if suspicious.isEmpty { return 0 }
        let kor = score(suspicious, lead: { $0 >= 0x81 && $0 <= 0xFE },
                        trail: { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x81 && $0 <= 0xFE) },
                        strong: { $0 >= 0xB0 && $0 <= 0xC8 && $1 >= 0xA1 && $1 <= 0xFE }, single: { _ in false })
        let jpn = score(suspicious, lead: { ($0 >= 0x81 && $0 <= 0x9F) || ($0 >= 0xE0 && $0 <= 0xFC) },
                        trail: { ($0 >= 0x40 && $0 <= 0x7E) || ($0 >= 0x80 && $0 <= 0xFC) },
                        strong: { ($0 == 0x82 && $1 >= 0x9F && $1 <= 0xF1) || ($0 == 0x83 && $1 >= 0x40 && $1 <= 0x96) },
                        single: { $0 >= 0xA1 && $0 <= 0xDF })
        let gbk = score(suspicious, lead: { $0 >= 0x81 && $0 <= 0xFE }, trail: { $0 >= 0x40 && $0 <= 0xFE && $0 != 0x7F },
                        strong: { $0 >= 0xB0 && $0 <= 0xF7 && $1 >= 0xA1 }, single: { _ in false })
        let big5 = score(suspicious, lead: { $0 >= 0x81 && $0 <= 0xFE },
                         trail: { ($0 >= 0x40 && $0 <= 0x7E) || ($0 >= 0xA1 && $0 <= 0xFE) },
                         strong: { c, _ in c >= 0xA4 && c <= 0xF9 }, single: { _ in false })

        let kanaStrong = jpn.valid && jpn.pairs > 0 && jpn.strong * 2 >= jpn.pairs
        let hangulStrong = kor.valid && kor.pairs > 0 && kor.strong * 2 >= kor.pairs
        if kanaStrong && !hangulStrong { return 932 }

        let lang = preferredLanguage ?? Locale.preferredLanguages.first ?? "ko"
        if lang.hasPrefix("ja") && jpn.valid { return 932 }
        if lang.hasPrefix("zh") {
            if (lang.contains("Hant") || lang.contains("TW") || lang.contains("HK")) && big5.valid { return 950 }
            if gbk.valid { return 936 }
        }
        if lang.hasPrefix("ko") && kor.valid { return 949 }
        if hangulStrong { return 949 }
        if kanaStrong { return 932 }
        if kor.valid && kor.pairs > 0 { return 949 }
        if gbk.valid && gbk.pairs > 0 { return 936 }
        if big5.valid && big5.pairs > 0 { return 950 }
        if jpn.valid { return 932 }
        return 437
    }
}
