// SPDX-License-Identifier: MIT
// Binzip for macOS - folder tree built from flat archive entries.

import BinzipEngine
import Foundation

final class TreeNode: Identifiable, Hashable {
    let id: String              // full path inside the archive ("" = root)
    let name: String
    let isDirectory: Bool
    var entry: ArchiveEntry?    // nil for implicit folders
    weak var parent: TreeNode?
    var children: [TreeNode] = []
    private var childIndex: [String: TreeNode] = [:]

    // aggregated values for folders
    var totalSize: Int64 = 0
    var totalPacked: Int64 = 0
    var fileCount = 0

    init(path: String, name: String, isDirectory: Bool) {
        id = path
        self.name = name
        self.isDirectory = isDirectory
    }

    static func == (a: TreeNode, b: TreeNode) -> Bool { a === b }
    func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }

    var size: Int64 { isDirectory ? totalSize : max(0, entry?.size ?? 0) }
    var packed: Int64 { isDirectory ? totalPacked : (entry?.compressedSize ?? -1) }
    var modified: Date? { entry?.modified }
    // The tree is immutable once published. Reusing this subset avoids a
    // full scan of every expanded folder on each SwiftUI update.
    private(set) var folders: [TreeNode]?

    var kind: String {
        if isDirectory { return L("Folder") }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? L("File") : ext.uppercased() + " " + L("File")
    }

    func child(named n: String) -> TreeNode? { childIndex[n] }

    private func add(_ node: TreeNode) {
        node.parent = self
        children.append(node)
        childIndex[node.name] = node
    }

    /// All entries at or below this node (used to extract or delete a folder).
    func allEntries() -> [ArchiveEntry] {
        var out: [ArchiveEntry] = []
        out.reserveCapacity(fileCount)
        var pending = [self]
        while let node = pending.popLast() {
            if let e = node.entry { out.append(e) }
            pending.append(contentsOf: node.children.reversed())
        }
        return out
    }

    func path(of components: [String]) -> TreeNode? {
        var n: TreeNode? = self
        for c in components { n = n?.child(named: c) }
        return n
    }

    static func build(from entries: [ArchiveEntry], rootName: String) -> TreeNode {
        let root = TreeNode(path: "", name: rootName, isDirectory: true)
        for e in entries where !e.path.isEmpty {
            let parts = e.path.split(separator: "/").map(String.init)
            var node = root
            for (i, part) in parts.enumerated() {
                let last = i == parts.count - 1
                if let existing = node.child(named: part) {
                    if last { existing.entry = e }
                    node = existing
                } else {
                    let path = last ? e.path : (node.id.isEmpty ? part : node.id + "/" + part)
                    let child = TreeNode(path: path, name: part, isDirectory: !last || e.isDirectory)
                    if last { child.entry = e }
                    node.add(child)
                    node = child
                }
            }
        }
        root.aggregate()
        root.sortRecursively()
        return root
    }

    @discardableResult
    private func aggregate() -> (Int64, Int64, Int) {
        guard isDirectory else { return (max(0, entry?.size ?? 0), entry?.compressedSize ?? -1, 1) }
        var s: Int64 = 0, p: Int64 = 0, n = 0
        for c in children {
            let r = c.aggregate()
            s += r.0; n += r.2
            // packed size of a folder is unknown if any file's packed size is unknown (solid archives)
            p = (p < 0 || (r.1 < 0 && !(c.isDirectory && c.children.isEmpty))) ? -1 : p + r.1
        }
        totalSize = s; totalPacked = p; fileCount = n
        return (s, p, n)
    }

    private func sortRecursively() {
        children.sort { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        let dirs = children.prefix { $0.isDirectory }
        if !dirs.isEmpty { folders = Array(dirs) }
        for c in dirs { c.sortRecursively() }
    }
}

func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }

func formatSize(_ bytes: Int64) -> String {
    guard bytes >= 0 else { return "" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
