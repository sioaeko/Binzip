// SPDX-License-Identifier: MIT
// BinzipEngine - format independent archive model.

import Foundation
#if os(Windows)
import WinSDK
#endif

public struct ArchiveEntry: Hashable, Sendable {
    public var index: Int
    public var path: String              // '/' separated, no leading or trailing '/'
    public var rawName: [UInt8]?         // undecoded name bytes, when the format stores legacy encodings
    public var isDirectory: Bool
    public var isSymlink: Bool = false
    public var linkTarget: String?
    public var size: Int64                // uncompressed size (-1 = unknown)
    public var compressedSize: Int64      // -1 = unknown
    public var modified: Date?
    public var crc32: UInt32?
    public var isEncrypted: Bool = false
    public var method: String = ""
    public var posixPermissions: UInt16?
    public var comment: String?

    public init(index: Int, path: String, isDirectory: Bool, size: Int64, compressedSize: Int64) {
        self.index = index
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.compressedSize = compressedSize
    }

    public var name: String {
        if let i = path.lastIndex(of: "/") { return String(path[path.index(after: i)...]) }
        return path
    }
}

/// Supplies passwords on demand. `attempt` starts at 0; return nil to give up.
public typealias PasswordProvider = (_ entry: ArchiveEntry?, _ attempt: Int) -> String?

/// A container format that can list entries and stream their content.
public protocol ArchiveFormatReader: AnyObject {
    var formatName: String { get }
    var entries: [ArchiveEntry] { get }
    var isSolid: Bool { get }
    var isEncrypted: Bool { get }
    var comment: String? { get }
    /// Code page used for legacy names (0 = names are Unicode).
    var codePage: Int { get }

    /// Returns a stream producing the entry's decoded content. Content is verified
    /// (CRC / MAC) when the stream reaches its end. Throws `.passwordRequired` or
    /// `.wrongPassword` when `password` is nil or wrong.
    func openEntry(_ entry: ArchiveEntry, password: String?) throws -> ReadStream

    /// Re-decodes legacy names with another code page (0 = automatic).
    func setCodePage(_ codePage: Int) throws
}

public extension ArchiveFormatReader {
    var isSolid: Bool { false }
    var comment: String? { nil }
    var codePage: Int { 0 }
    func setCodePage(_ codePage: Int) throws {}
    var isEncrypted: Bool { entries.contains { $0.isEncrypted } }
}

/// Normalises an archive member name: '/' separators, no drive, no leading '/', no "." parts.
/// ".." parts are preserved so the extractor can reject them.
public func normalizeArchivePath(_ raw: String) -> String {
    // Most entries have already-normalised ASCII names. Avoid Foundation's
    // string rewriting, component array and Unicode composition in that case.
    var component = 0, singleDot = false, simple = true
    for byte in raw.utf8 {
        if byte >= 128 || byte == 92 || byte == 58 { simple = false; break }
        if byte == 47 {
            if component == 0 || singleDot { simple = false; break }
            component = 0
        } else {
            singleDot = component == 0 && byte == 46
            component += 1
        }
    }
    if simple && component > 0 && !singleDot { return raw }
    var s = raw.replacingOccurrences(of: "\\", with: "/")
    if s.count >= 2, let first = s.first, first.isLetter, s[s.index(after: s.startIndex)] == ":" {
        s.removeFirst(2)
    }
    let parts = s.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
    return parts.joined(separator: "/").precomposedStringWithCanonicalMapping
}

/// Index normalised selections once. Lookup visits each component at most
/// once, independent of the number of selected directories.
struct ArchivePathSet {
    // Flat storage keeps destruction iterative even for deeply nested names.
    private struct Node {
        var children: [Substring: Int] = [:]
        var selected = false
    }
    private var nodes = [Node()]
    var isEmpty: Bool { nodes[0].children.isEmpty }

    init(_ paths: some Sequence<String>) {
        for path in paths {
            var node = 0
            for part in path.split(separator: "/", omittingEmptySubsequences: false) {
                if let child = nodes[node].children[part] {
                    node = child
                    if nodes[node].selected { break }
                } else {
                    let child = nodes.count
                    nodes.append(Node())
                    nodes[node].children[part] = child
                    node = child
                }
            }
            nodes[node].selected = true
            nodes[node].children.removeAll()
        }
    }

    func contains(_ path: String, includeExact: Bool) -> Bool {
        var node = 0
        var rest = path[...]
        while !nodes[node].children.isEmpty {
            let end = rest.firstIndex(of: "/") ?? rest.endIndex
            if end == rest.endIndex && !includeExact { return false }
            guard let child = nodes[node].children[rest[..<end]] else { return false }
            if nodes[child].selected { return true }
            if end == rest.endIndex { return false }
            node = child
            rest = rest[rest.index(after: end)...]
        }
        return false
    }
}

// MARK: - DOS date/time

#if os(Windows)
// Foundation on Windows can report GMT even when the machine uses local time.
// DOS stamps are wall-clock values. Convert for the date of the entry so that
// historical daylight-saving rules also apply.
package enum WindowsArchiveTime {
    static func date(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Date? {
        var local = SYSTEMTIME()
        local.wYear = WORD(year)
        local.wMonth = WORD(month)
        local.wDay = WORD(day)
        local.wHour = WORD(hour)
        local.wMinute = WORD(minute)
        local.wSecond = WORD(second)
        var utc = SYSTEMTIME()
        var file = FILETIME()
        guard TzSpecificLocalTimeToSystemTimeEx(nil, &local, &utc),
              SystemTimeToFileTime(&utc, &file) else { return nil }
        return DOSDateTime.fromFileTime(UInt64(file.dwLowDateTime) | (UInt64(file.dwHighDateTime) << 32))
    }

    static func local(_ date: Date) -> SYSTEMTIME? {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, seconds >= -11_644_473_600, seconds < 253_402_300_800 else { return nil }
        let value = DOSDateTime.toFileTime(date)
        var file = FILETIME(dwLowDateTime: DWORD(truncatingIfNeeded: value), dwHighDateTime: DWORD(value >> 32))
        var utc = SYSTEMTIME()
        var local = SYSTEMTIME()
        guard FileTimeToSystemTime(&file, &utc), SystemTimeToTzSpecificLocalTimeEx(nil, &utc, &local) else { return nil }
        return local
    }

    package static func listing(_ date: Date) -> String? {
        guard let t = local(date) else { return nil }
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d", Int(t.wYear), Int(t.wMonth), Int(t.wDay),
                      Int(t.wHour), Int(t.wMinute), Int(t.wSecond))
    }
}
#endif

enum DOSDateTime {
    static func date(time: UInt16, date: UInt16) -> Date? {
        let day = Int(date & 0x1F)
        let month = Int((date >> 5) & 0x0F)
        let year = Int((date >> 9) & 0x7F) + 1980
        let second = Int(time & 0x1F) * 2
        let minute = Int((time >> 5) & 0x3F)
        let hour = Int((time >> 11) & 0x1F)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        #if os(Windows)
        return WindowsArchiveTime.date(year: year, month: month, day: day, hour: hour, minute: minute, second: min(second, 59))
        #else
        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day
        comps.hour = hour; comps.minute = minute; comps.second = min(second, 59)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        return cal.date(from: comps)
        #endif
    }

    static func encode(_ d: Date) -> (time: UInt16, date: UInt16) {
        #if os(Windows)
        if let t = WindowsArchiveTime.local(d) {
            let year = max(1980, min(2107, Int(t.wYear)))
            let date = UInt16(year - 1980) << 9 | t.wMonth << 5 | t.wDay
            let time = t.wHour << 11 | t.wMinute << 5 | t.wSecond / 2
            return (time, date)
        }
        #endif
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        let year = max(1980, min(2107, c.year ?? 1980))
        let date = UInt16((year - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
        let hour = (c.hour ?? 0) << 11
        let minute = (c.minute ?? 0) << 5
        let second = (c.second ?? 0) / 2
        let time = UInt16(hour | minute | second)
        return (time, date)
    }

    /// Windows FILETIME (100ns since 1601) -> Date
    static func fromFileTime(_ ft: UInt64) -> Date? {
        if ft == 0 { return nil }
        let seconds = Double(ft) / 10_000_000.0 - 11_644_473_600.0
        return Date(timeIntervalSince1970: seconds)
    }

    static func toFileTime(_ d: Date) -> UInt64 {
        UInt64(max(0, (d.timeIntervalSince1970 + 11_644_473_600.0) * 10_000_000.0))
    }
}
