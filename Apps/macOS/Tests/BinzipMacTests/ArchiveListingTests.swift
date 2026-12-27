// SPDX-License-Identifier: MIT
import XCTest
import BinzipEngine
@testable import BinzipDesktop

final class ArchiveListingTests: XCTestCase {
    func testSortOrderMatchesFoundationIncludingTiesAndCompoundSorts() {
        typealias Row = ArchiveListing.Row
        let items: [ArchiveEntry] = (0..<90).map { n in
            var e = ArchiveEntry(index: n, path: "File-\(n)", isDirectory: false,
                                 size: Int64(n % 7), compressedSize: Int64(n % 3))
            if n % 2 == 0 { e.modified = Date(timeIntervalSince1970: TimeInterval(n % 11)) }
            return e
        }
        let folder = TreeNode.build(from: items, rootName: "root")
        let listing = ArchiveListing()
        let unsorted = folder.children.map(Row.init)
        for direction in [SortOrder.forward, .reverse] {
            let orders: [[KeyPathComparator<Row>]] = [
                [.init(\Row.sortName, order: direction)], [.init(\Row.sortSize, order: direction)],
                [.init(\Row.sortPacked, order: direction)], [.init(\Row.sortDate, order: direction)],
                [.init(\Row.sortPacked, order: direction), .init(\Row.sortSize, order: .reverse)],
            ]
            for order in orders {
                listing.invalidate()
                let rows = listing.rows(in: folder, search: "", sortedBy: order)
                XCTAssertEqual(rows.map(\.id), unsorted.sorted(using: order).map(\.id))
                XCTAssertEqual(listing.nodes(with: [rows[3].id, rows[1].id]).map(\.id), [rows[1].id, rows[3].id])
            }
        }
    }

    @MainActor
    func testViewModelRefreshesRowsAfterNavigationSearchAndSort() throws {
        let entries = (0..<1000).map { i in
            ArchiveEntry(index: i, path: "folder/data-\(i)", isDirectory: false,
                         size: Int64(i), compressedSize: 1)
        }
        let root = TreeNode.build(from: entries, rootName: "archive")
        let folder = try XCTUnwrap(root.child(named: "folder"))
        let model = ArchiveViewModel()
        model.currentFolder = root
        XCTAssertEqual(model.rows.map(\.id), ["folder"])
        model.enter(folder)
        model.selection = ["folder/data-999", "folder/data-99"]
        model.sortOrder = [KeyPathComparator(\ArchiveListing.Row.sortSize, order: .forward)]
        XCTAssertEqual(model.selectedNodes.map(\.size), [99, 999])
        model.sortOrder = [KeyPathComparator(\ArchiveListing.Row.sortSize, order: .reverse)]
        XCTAssertEqual(model.selectedNodes.map(\.size), [999, 99])
        model.searchText = "data-999"
        XCTAssertEqual(model.selectedNodes.map(\.size), [999])
        model.searchText = ""
        XCTAssertEqual(model.rows.count, 1000)
        model.goUp()
        XCTAssertEqual(model.selectedNodes.map(\.id), ["folder"])
        model.close()
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertTrue(model.selectedNodes.isEmpty)
    }

    func testListingSelectionAndInvalidation() throws {
        let entries = (0..<256).map { i in
            ArchiveEntry(index: i, path: "folder/file-\(i)", isDirectory: false,
                         size: Int64(i), compressedSize: 1)
        } + [ArchiveEntry(index: 256, path: "문서/한글.txt", isDirectory: false, size: 300, compressedSize: 2)]
        let root = TreeNode.build(from: entries, rootName: "archive")
        let listing = ArchiveListing()
        let order = [KeyPathComparator(\ArchiveListing.Row.sortSize, order: .reverse)]
        XCTAssertEqual(root.folders?.count, 2)
        XCTAssertEqual(root.allEntries().count, entries.count)
        let folder = try XCTUnwrap(root.child(named: "folder"))
        let rows = listing.rows(in: folder, search: "", sortedBy: order)
        XCTAssertEqual(rows.count, 256)
        XCTAssertEqual(rows.first?.id, "folder/file-255")
        XCTAssertTrue(listing.nodes(with: []).isEmpty)
        let ids: Set<String> = ["folder/file-7", "folder/file-15", "other"]
        XCTAssertEqual(listing.nodes(with: ids).map(\.id), ["folder/file-15", "folder/file-7"])
        XCTAssertEqual(listing.nodes(with: Set(rows.map(\.id))).map(\.id), rows.map(\.id))
        listing.invalidate()
        XCTAssertTrue(listing.nodes(with: ids).isEmpty)
        let search = listing.rows(in: root, search: "한글", sortedBy: order)
        XCTAssertEqual(search.map(\.id), ["문서/한글.txt"])
        XCTAssertTrue(listing.nodes(with: ids).isEmpty)
        XCTAssertEqual(listing.nodes(with: ["문서/한글.txt"]).first?.entry?.size, 300)
    }
}
