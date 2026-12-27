// SPDX-License-Identifier: MIT
// Binzip for macOS - archive browser: folder tree on the left, file list on the right.

import AppKit
import BinzipEngine
import SwiftUI
import UniformTypeIdentifiers

struct BrowserView: View {
    @EnvironmentObject var model: ArchiveViewModel

    var body: some View {
        HSplitView {
            FolderTreeView()
                .frame(minWidth: 170, idealWidth: 220, maxWidth: 360)
            VStack(spacing: 0) {
                PathBar()
                Divider()
                FileTable()
            }
            .frame(minWidth: 380)
        }
    }
}

struct FolderTreeView: View {
    @EnvironmentObject var model: ArchiveViewModel

    var body: some View {
        if let root = model.root {
            List(selection: Binding(get: { model.currentFolder?.id }, set: { id in
                guard let id else { return }
                let node = id.isEmpty ? root : root.path(of: id.split(separator: "/").map(String.init))
                if let node, node !== model.currentFolder {
                    model.currentFolder = node
                    model.selection = []
                }
            })) {
                FolderRow(node: root, isRoot: true)
            }
            .listStyle(.sidebar)
        }
    }
}

/// One folder in the sidebar; expands automatically when it contains the current folder.
struct FolderRow: View {
    @EnvironmentObject var model: ArchiveViewModel
    let node: TreeNode
    var isRoot = false
    @State private var expanded = false

    private var containsCurrent: Bool {
        guard let cur = model.currentFolder else { return false }
        return node.id.isEmpty || cur.id == node.id || cur.id.hasPrefix(node.id + "/")
    }

    var body: some View {
        if let folders = node.folders {
            DisclosureGroup(isExpanded: Binding(get: { expanded || isRoot && !manuallyCollapsed }, set: { v in
                expanded = v
                if isRoot { manuallyCollapsed = !v }
            })) {
                ForEach(folders) { FolderRow(node: $0) }
            } label: { label }
            .onAppear { if containsCurrent && !isRoot { expanded = true } }
            .onChange(of: model.currentFolder?.id) { _ in if containsCurrent { expanded = true } }
        } else {
            label
        }
    }

    @State private var manuallyCollapsed = false

    private var label: some View {
        Label {
            Text(node.name).lineLimit(1)
        } icon: {
            Image(nsImage: isRoot ? FileIcons.archive(for: model.archive?.url) : FileIcons.folder)
                .resizable().frame(width: 16, height: 16)
        }
        .tag(node.id)
    }
}

struct PathBar: View {
    @EnvironmentObject var model: ArchiveViewModel

    var body: some View {
        HStack(spacing: 4) {
            Button { model.goUp() } label: { Image(systemName: "arrow.up") }
                .buttonStyle(.borderless)
                .disabled(model.currentFolder?.parent == nil)
                .help(L("Up one level"))
                .keyboardShortcut(.upArrow, modifiers: .command)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(model.breadcrumb.enumerated()), id: \.offset) { i, node in
                        if i > 0 { Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.secondary) }
                        Button(node.name) {
                            model.currentFolder = node
                            model.selection = []
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(i == model.breadcrumb.count - 1 ? .primary : .secondary)
                    }
                }
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }
}

struct FileTable: View {
    @EnvironmentObject var model: ArchiveViewModel
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        Table(of: ArchiveViewModel.RowItem.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn(L("Name"), value: \.sortName) { row in
                HStack(spacing: 6) {
                    Image(nsImage: row.node.isDirectory ? FileIcons.folder : FileIcons.icon(forName: row.node.name))
                        .resizable().frame(width: 16, height: 16)
                    Text(model.searchText.isEmpty ? row.node.name : row.node.id).lineLimit(1)
                    if row.node.entry?.isEncrypted == true {
                        Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(.orange)
                    }
                }
            }
            .width(min: 180, ideal: 320)
            TableColumn(L("Size"), value: \.sortSize) { row in
                Text(formatSize(row.node.size)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 90)
            TableColumn(L("Packed"), value: \.sortPacked) { row in
                Text(row.node.packed >= 0 ? formatSize(row.node.packed) : "").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 90)
            TableColumn(L("Type"), value: \.sortKind) { row in
                Text(row.node.kind).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 70, ideal: 110)
            TableColumn(L("Modified"), value: \.sortDate) { row in
                Text(row.node.modified.map { Self.dateFormatter.string(from: $0) } ?? "").foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 140)
            TableColumn(L("Method")) { row in
                Text(row.node.entry?.method ?? "").foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 60, ideal: 110)
            TableColumn("CRC32") { row in
                Text(row.node.entry?.crc32.map { String(format: "%08X", $0) } ?? "").font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 80)
        } rows: {
            ForEach(model.rows) { row in
                TableRow(row)
                    .itemProvider { dragProvider(for: row) }
            }
        }
        .contextMenu(forSelectionType: TreeNode.ID.self) { ids in
            if !ids.isEmpty {
                Button(L("Open")) { model.view() }
                Divider()
                Button(L("Extract to…")) { model.extract(.ask) }
                Button(L("Extract Here")) { model.extract(.here) }
                Button(L("Extract to Folder (Smart)")) { model.extract(.smart) }
                Divider()
                Button(L("Delete")) { model.deleteSelection() }.disabled(!(model.archive?.canModify ?? false))
                Button(L("Copy Path")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.selectedNodes.map(\.id).joined(separator: "\n"), forType: .string)
                }
            } else {
                Button(L("Add Files…")) { model.chooseFilesToAdd() }.disabled(!(model.archive?.canModify ?? false))
                Button(L("Extract All…")) { model.extract(.ask, onlySelection: false) }
            }
        } primaryAction: { ids in
            if let id = ids.first, let node = model.rows.first(where: { $0.id == id })?.node { model.enter(node) }
        }
        .onDeleteCommand { model.deleteSelection() }
        .onExitCommand { model.selection = [] }
    }

    /// Dragging rows out extracts them to a temporary folder first.
    private func dragProvider(for row: ArchiveViewModel.RowItem) -> NSItemProvider? {
        let provider = NSItemProvider()
        provider.suggestedName = row.node.name
        provider.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .all) { completion in
            DispatchQueue.main.async {
                let urls = model.filesForDrag([row.node])
                completion(urls.first, false, urls.first == nil ? CocoaError(.fileNoSuchFile) : nil)
            }
            return nil
        }
        return provider
    }
}

enum FileIcons {
    private static var cache: [String: NSImage] = [:]
    static let folder: NSImage = NSWorkspace.shared.icon(for: .folder)

    static func icon(forName name: String) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        if let i = cache[ext] { return i }
        let type = UTType(filenameExtension: ext) ?? .data
        let i = NSWorkspace.shared.icon(for: type)
        cache[ext] = i
        return i
    }

    static func archive(for url: URL?) -> NSImage {
        guard let url else { return NSWorkspace.shared.icon(for: .zip) }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
