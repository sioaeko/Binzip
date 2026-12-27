// SPDX-License-Identifier: MIT
// BinzipShared - folder tree built from flat archive entries (used by the GTK and Win32 UIs).

import BinzipEngine
import Foundation

public final class ArchiveNode {
    public let path: String            // full path inside the archive ("" = root)
    public let name: String
    public let isDirectory: Bool
    public internal(set) var entry: ArchiveEntry?
    public internal(set) weak var parent: ArchiveNode?
    public internal(set) var children: [ArchiveNode] = []
    private var index: [String: ArchiveNode] = [:]
    public internal(set) var totalSize: Int64 = 0
    public internal(set) var totalPacked: Int64 = 0
    public internal(set) var fileCount = 0

    init(path: String, name: String, isDirectory: Bool) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
    }

    public var size: Int64 { isDirectory ? totalSize : max(0, entry?.size ?? 0) }
    public var packed: Int64 { isDirectory ? totalPacked : (entry?.compressedSize ?? -1) }
    public var modified: Date? { entry?.modified }
    public var folders: [ArchiveNode] { children.filter(\.isDirectory) }

    public func child(named n: String) -> ArchiveNode? { index[n] }

    public func node(at path: String) -> ArchiveNode? {
        var n: ArchiveNode? = self
        for c in path.split(separator: "/") { n = n?.child(named: String(c)) }
        return n
    }

    /// Entries at or below this node.
    public func allEntries() -> [ArchiveEntry] {
        var out: [ArchiveEntry] = []
        if let e = entry { out.append(e) }
        for c in children { out += c.allEntries() }
        return out
    }

    /// Files and folders anywhere below this node whose name contains `text` (case-insensitive).
    public func search(_ text: String) -> [ArchiveNode] {
        var out: [ArchiveNode] = []
        func walk(_ n: ArchiveNode) {
            for c in n.children {
                if c.name.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil { out.append(c) }
                if c.isDirectory { walk(c) }
            }
        }
        walk(self)
        return out
    }

    public var breadcrumb: [ArchiveNode] {
        var out: [ArchiveNode] = []
        var n: ArchiveNode? = self
        while let x = n { out.insert(x, at: 0); n = x.parent }
        return out
    }

    public var kind: String {
        if isDirectory { return Strings.t("Folder") }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? Strings.t("File") : ext.uppercased() + " " + Strings.t("File")
    }

    public static func build(_ entries: [ArchiveEntry], rootName: String) -> ArchiveNode {
        let root = ArchiveNode(path: "", name: rootName, isDirectory: true)
        for e in entries where !e.path.isEmpty {
            let parts = e.path.split(separator: "/").map(String.init)
            var node = root
            for (i, part) in parts.enumerated() {
                let last = i == parts.count - 1
                if let existing = node.child(named: part) {
                    if last { existing.entry = e }
                    node = existing
                } else {
                    let child = ArchiveNode(path: parts[0...i].joined(separator: "/"), name: part, isDirectory: !last || e.isDirectory)
                    if last { child.entry = e }
                    child.parent = node
                    node.children.append(child)
                    node.index[part] = child
                    node = child
                }
            }
        }
        root.aggregate()
        root.sort()
        return root
    }

    @discardableResult
    private func aggregate() -> (Int64, Int64, Int) {
        guard isDirectory else { return (max(0, entry?.size ?? 0), entry?.compressedSize ?? -1, 1) }
        var s: Int64 = 0, p: Int64 = 0, n = 0
        for c in children {
            let r = c.aggregate()
            s += r.0
            n += r.2
            p = (p < 0 || (r.1 < 0 && !(c.isDirectory && c.children.isEmpty))) ? -1 : p + r.1
        }
        totalSize = s; totalPacked = p; fileCount = n
        return (s, p, n)
    }

    private func sort() {
        children.sort { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        for c in children where c.isDirectory { c.sort() }
    }
}

public enum Format {
    public static func size(_ bytes: Int64) -> String {
        guard bytes >= 0 else { return "" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(bytes), i = 0
        while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
        return i == 0 ? "\(bytes) B" : String(format: v < 10 ? "%.2f" : "%.1f", v) + " " + units[i]
    }

    public static func date(_ d: Date?) -> String {
        guard let d else { return "" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }

    public static func duration(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}
