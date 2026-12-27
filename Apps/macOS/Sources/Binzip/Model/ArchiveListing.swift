// SPDX-License-Identifier: MIT
// Binzip for macOS - a window's current file list, shared across view updates.

import Foundation

final class ArchiveListing {
    struct Row: Identifiable {
        let node: TreeNode
        var id: String { node.id }
        let sortName: String
        var sortSize: Int64 { node.size }
        var sortPacked: Int64 { node.packed }
        var sortDate: Date { node.modified ?? .distantPast }
        var sortKind: String { node.kind }

        init(_ node: TreeNode) {
            self.node = node
            sortName = (node.isDirectory ? "0" : "1") + node.name.lowercased()
        }
    }

    private var cached: [Row]?
    private var positions: [String: Int] = [:]

    func invalidate() {
        cached = nil
        positions = [:]
    }

    // The owner invalidates on folder, query or sort changes. Selection and
    // progress updates can reuse both the sorted rows and the lookup index.
    func rows(in folder: TreeNode?, search: String, sortedBy order: [KeyPathComparator<Row>]) -> [Row] {
        guard let folder else { return [] }
        if let cached { return cached }
        var rows = [Row]()
        if search.isEmpty {
            rows = folder.children.map(Row.init)
        } else {
            var pending = [folder]
            while let parent = pending.popLast() {
                for child in parent.children where child.name.localizedCaseInsensitiveContains(search) {
                    rows.append(Row(child))
                }
                if let folders = parent.folders { pending.append(contentsOf: folders.reversed()) }
            }
        }
        sort(&rows, using: order)
        cached = rows
        return rows
    }

    private func sort(_ rows: inout [Row], using order: [KeyPathComparator<Row>]) {
        // Avoid key-path projection on every comparison for the standard
        // single-column numeric and date sorts. Honor custom and compound
        // comparators, including localized name comparisons, exactly as given.
        guard order.count == 1, let cmp = order.first else {
            rows.sort(using: order)
            return
        }
        let ascending = cmp.order == .forward
        if cmp == KeyPathComparator(\Row.sortSize, order: cmp.order) {
            rows.sort { ascending ? $0.sortSize < $1.sortSize : $0.sortSize > $1.sortSize }
        } else if cmp == KeyPathComparator(\Row.sortPacked, order: cmp.order) {
            rows.sort { ascending ? $0.sortPacked < $1.sortPacked : $0.sortPacked > $1.sortPacked }
        } else if cmp == KeyPathComparator(\Row.sortDate, order: cmp.order) {
            rows.sort { ascending ? $0.sortDate < $1.sortDate : $0.sortDate > $1.sortDate }
        } else {
            rows.sort(using: order)
        }
    }

    func nodes(with ids: Set<String>) -> [TreeNode] {
        guard !ids.isEmpty, let rows = cached else { return [] }
        if ids.count > rows.count / 8 {
            return rows.compactMap { ids.contains($0.id) ? $0.node : nil }
        }
        if positions.isEmpty {
            positions.reserveCapacity(rows.count)
            for (i, row) in rows.enumerated() { positions[row.id] = i }
        }
        // Preserve the visible order even when the selection is a sparse set.
        return ids.compactMap { positions[$0] }.sorted().map { rows[$0].node }
    }
}
