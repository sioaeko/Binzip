// SPDX-License-Identifier: MIT
// Binzip for macOS - state of one window: the opened archive, navigation, selection and the
// operations triggered from the toolbar, menus and drag & drop.

import AppKit
import BinzipEngine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ArchiveViewModel: ObservableObject {
    @Published private(set) var archive: Archive?
    @Published private(set) var root: TreeNode?
    private let listing = ArchiveListing()
    private var openRequest = UUID()
    @Published var currentFolder: TreeNode? {
        didSet { if oldValue !== currentFolder { listing.invalidate() } }
    }
    @Published var selection = Set<TreeNode.ID>()
    @Published var searchText = "" {
        didSet { if oldValue != searchText { listing.invalidate() } }
    }
    @Published var sortOrder = [KeyPathComparator(\RowItem.sortName)] {
        didSet { if oldValue != sortOrder { listing.invalidate() } }
    }
    @Published var job: JobController?
    @Published var errorMessage: String?
    @Published var showNewArchive = false
    @Published var newArchiveSources: [URL] = []
    @Published var showExtractOptions = false
    @Published var showInfo = false
    @Published var openPasswordPrompt: OpenPasswordPrompt?
    @Published var isLoading = false
    /// Set by Edit › Find (⌘F); the toolbar moves the focus to its search field.
    @Published var focusSearch = false

    struct OpenPasswordPrompt: Identifiable {
        let id = UUID()
        let url: URL
        let wrongBefore: Bool
    }

    var title: String { archive?.url.lastPathComponent ?? "Binzip" }

    // MARK: opening

    func open(_ url: URL, codePage: Int? = nil, password: String? = nil, savePassword: Bool = false,
              restoring folder: String = "") {
        let request = UUID()
        openRequest = request
        isLoading = true
        let cp = codePage ?? AppSettings.shared.defaultCodePage
        let saved = SavedPasswords.forJobs
        Task.detached(priority: .userInitiated) {
            do {
                let a = try Archive.open(url, codePage: cp, password: password, savedPasswords: saved)
                if savePassword, let password, a.password == password { SavedPasswords.add(password) }
                let tree = TreeNode.build(from: a.entries, rootName: a.url.lastPathComponent)
                await MainActor.run {
                    guard self.openRequest == request else { return }
                    self.loaded(a, tree: tree, restoring: folder)
                }
            } catch let e as ArchiveError where e.code == .passwordRequired || e.code == .wrongPassword {
                await MainActor.run {
                    guard self.openRequest == request else { return }
                    self.isLoading = false
                    self.openPasswordPrompt = OpenPasswordPrompt(url: url, wrongBefore: password != nil)
                }
            } catch {
                await MainActor.run {
                    guard self.openRequest == request else { return }
                    self.isLoading = false
                    self.errorMessage = String(format: L("Cannot open %@:\n%@"), url.lastPathComponent, "\(error)")
                }
            }
        }
    }

    private func loaded(_ a: Archive, tree: TreeNode, restoring path: String) {
        archive = a
        root = tree
        let previous = tree.path(of: path.split(separator: "/").map(String.init))
        currentFolder = previous?.isDirectory == true ? previous : tree
        selection = []
        isLoading = false
        NSDocumentController.shared.noteNewRecentDocumentURL(a.url)
        AppSettings.shared.addRecent(a.url)
    }

    func reload() {
        guard let a = archive else { return }
        let path = currentFolder?.id ?? ""
        open(a.url, codePage: a.codePage, password: a.password, restoring: path)
    }

    func close() {
        openRequest = UUID()
        isLoading = false
        archive = nil
        root = nil
        currentFolder = nil
        selection = []
    }

    func changeCodePage(_ cp: Int) {
        guard let a = archive else { return }
        do {
            try a.setCodePage(cp)
            loaded(a, tree: TreeNode.build(from: a.entries, rootName: a.url.lastPathComponent),
                   restoring: currentFolder?.id ?? "")
        } catch {
            errorMessage = "\(error)"
        }
    }

    // MARK: listing

    typealias RowItem = ArchiveListing.Row

    var rows: [RowItem] {
        listing.rows(in: currentFolder, search: searchText, sortedBy: sortOrder)
    }

    var selectedNodes: [TreeNode] {
        guard !selection.isEmpty else { return [] }
        _ = rows // Build the visible index if selection changed during navigation.
        return listing.nodes(with: selection)
    }

    func enter(_ node: TreeNode) {
        if node.isDirectory {
            currentFolder = node
            selection = []
            searchText = ""
        } else {
            view(node)
        }
    }

    func goUp() {
        if let p = currentFolder?.parent {
            let from = currentFolder
            currentFolder = p
            selection = from.map { [$0.id] } ?? []
        }
    }

    var breadcrumb: [TreeNode] {
        var out: [TreeNode] = []
        var n = currentFolder
        while let x = n { out.insert(x, at: 0); n = x.parent }
        return out
    }

    var statusText: String {
        guard let a = archive, let root else { return L("Drop files here to open or compress them") }
        let sel = selectedNodes
        if !sel.isEmpty {
            let size = sel.reduce(Int64(0)) { $0 + $1.size }
            return String(format: L("%d selected, %@"), sel.count, formatSize(size))
        }
        let ratio = root.totalSize > 0 ? Double(a.archiveFileSize) / Double(root.totalSize) * 100 : 0
        return String(format: L("%d files, %@ (compressed %@, %.0f%%)"), root.fileCount, formatSize(root.totalSize),
                      formatSize(a.archiveFileSize), ratio)
    }

    // MARK: operations

    private func runJob(_ kind: JobController.Kind, title: String, work: @escaping (JobCallbacks) -> JobReport,
                        then: ((JobReport) -> Void)? = nil) {
        let j = JobController(kind: kind, title: title)
        j.onFinish = { [weak self] r in
            then?(r)
            // a test result is the point of the job, so it always stays visible
            if kind != .test && r.ok && AppSettings.shared.closeProgressWhenDone && r.warnings.isEmpty {
                self?.job = nil
            }
        }
        job = j
        j.start(work)
    }

    /// Entries for the current selection (folders expanded), or nil for everything.
    private func selectedEntries() -> [ArchiveEntry]? {
        let sel = selectedNodes
        if sel.isEmpty { return nil }
        return sel.flatMap { $0.allEntries() }
    }

    enum ExtractTarget { case ask, here, smart, folder(URL) }

    func extract(_ target: ExtractTarget, onlySelection: Bool = true) {
        guard let a = archive else { return }
        let base = a.url.deletingLastPathComponent()
        switch target {
        case .ask:
            showExtractOptions = true
            return
        case .here:
            performExtract(to: base, smartFolder: false, onlySelection: onlySelection)
        case .smart:
            performExtract(to: base, smartFolder: true, onlySelection: onlySelection)
        case .folder(let url):
            performExtract(to: url, smartFolder: false, onlySelection: onlySelection)
        }
    }

    func performExtract(to base: URL, smartFolder: Bool, alwaysNewFolder: Bool = false, onlySelection: Bool,
                        overwrite: OverwritePolicy? = nil, openAfter: Bool? = nil) {
        guard let a = archive else { return }
        let entries = onlySelection ? selectedEntries() : nil
        var dest = base
        if alwaysNewFolder {
            dest = PathSafety.folderNamedAfter(archive: a.url, base: base)
        } else if smartFolder {
            dest = PathSafety.smartDestination(archive: a.url, entries: entries ?? a.entries, base: base)
        }
        var opts = ExtractOptions(destination: dest)
        opts.entries = entries
        opts.overwrite = overwrite ?? AppSettings.shared.overwritePolicy
        opts.skipSystemFiles = AppSettings.shared.skipSystemFiles
        if let entries, let folder = currentFolder, !folder.id.isEmpty, entries.allSatisfy({ $0.path.hasPrefix(folder.id + "/") }) {
            opts.stripPrefix = folder.id
        }
        let open = openAfter ?? AppSettings.shared.openFolderAfterExtract
        runJob(.extract, title: String(format: L("Extracting %@"), a.url.lastPathComponent),
               work: { Extractor.extract(a, options: opts, callbacks: $0) },
               then: { r in
                   if r.ok && open { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
               })
    }

    func test() {
        guard let a = archive else { return }
        runJob(.test, title: String(format: L("Testing %@"), a.url.lastPathComponent),
               work: { Extractor.test(a, callbacks: $0) })
    }

    func addFiles(_ urls: [URL]) {
        guard let a = archive else { return }
        guard a.canModify else {
            errorMessage = String(format: L("%@ archives cannot be modified. Create a new archive instead."), a.formatName)
            return
        }
        let folder = currentFolder?.id ?? ""
        runJob(.modify, title: String(format: L("Adding to %@"), a.url.lastPathComponent),
               work: { [skip = AppSettings.shared.skipSystemFiles, level = AppSettings.shared.defaultLevel] cb in
                   var o = CompressOptions()
                   o.level = level
                   o.skipSystemFiles = skip
                   return ArchiveEditor.modify(a, adding: urls, intoFolder: folder, options: o, callbacks: cb)
               },
               then: { [weak self] r in if r.ok { self?.reload() } })
    }

    func chooseFilesToAdd() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = L("Add")
        if panel.runModal() == .OK { addFiles(panel.urls) }
    }

    func deleteSelection() {
        guard let a = archive else { return }
        let sel = selectedNodes
        guard !sel.isEmpty else { return }
        guard a.canModify else {
            errorMessage = String(format: L("%@ archives cannot be modified. Create a new archive instead."), a.formatName)
            return
        }
        let alert = NSAlert()
        alert.messageText = String(format: L("Delete %d item(s) from the archive?"), sel.count)
        alert.informativeText = L("This cannot be undone.")
        alert.addButton(withTitle: L("Delete"))
        alert.addButton(withTitle: L("Cancel"))
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let paths = sel.map(\.id)
        runJob(.modify, title: String(format: L("Deleting from %@"), a.url.lastPathComponent),
               work: { ArchiveEditor.modify(a, adding: [], removing: paths, callbacks: $0) },
               then: { [weak self] r in if r.ok { self?.reload() } })
    }

    /// Extracts to a temporary folder and opens with the default app.
    func view(_ node: TreeNode? = nil) {
        guard let a = archive else { return }
        let nodes = node.map { [$0] } ?? selectedNodes.filter { !$0.isDirectory }
        guard !nodes.isEmpty else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Binzip-\(UUID().uuidString.prefix(8))")
        var opts = ExtractOptions(destination: temp)
        opts.entries = nodes.compactMap(\.entry)
        opts.flatten = true
        opts.overwrite = .overwrite
        runJob(.extract, title: L("Opening"), work: { Extractor.extract(a, options: opts, callbacks: $0) }, then: { [weak self] r in
            guard r.ok else { return }
            self?.job = nil
            for n in nodes { NSWorkspace.shared.open(temp.appendingPathComponent(n.name)) }
        })
    }

    /// Extracts the selection to a temporary folder for dragging out (synchronous, small selections).
    func filesForDrag(_ nodes: [TreeNode]) -> [URL] {
        guard let a = archive else { return [] }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Binzip-drag-\(UUID().uuidString.prefix(8))")
        var opts = ExtractOptions(destination: temp)
        opts.entries = nodes.flatMap { $0.allEntries() }
        opts.overwrite = .overwrite
        if let folder = currentFolder, !folder.id.isEmpty { opts.stripPrefix = folder.id }
        var cb = JobCallbacks()
        let pw = a.password
        cb.askPassword = { _, attempt in attempt == 0 ? pw : nil }
        cb.savedPasswords = SavedPasswords.forJobs
        _ = Extractor.extract(a, options: opts, callbacks: cb)
        return nodes.map { temp.appendingPathComponent($0.name) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func compress(_ urls: [URL], to url: URL, options: CompressOptions, openAfter: Bool) {
        runJob(.compress, title: String(format: L("Compressing %@"), url.lastPathComponent),
               work: { Compressor.create(at: url, from: urls, options: options, callbacks: $0) },
               then: { r in
                   if r.ok && openAfter { NSWorkspace.shared.activateFileViewerSelecting(r.outputURLs.isEmpty ? [url] : r.outputURLs) }
               })
    }

    func startNewArchive(with urls: [URL] = []) {
        newArchiveSources = urls
        showNewArchive = true
    }

    func chooseArchiveToOpen() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let u = panel.url { open(u) }
    }

    func chooseArchiveToExtract() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.message = L("Choose archives to extract")
        guard panel.runModal() == .OK else { return }
        for u in panel.urls { QuickActions.extract(u, mode: .smart) }
    }

    func chooseFilesToCompress() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = L("Choose files and folders to compress")
        if panel.runModal() == .OK { startNewArchive(with: panel.urls) }
    }

    /// Files dropped on the window.
    func handleDrop(_ urls: [URL]) {
        if archive == nil {
            if urls.count == 1, ArchiveViewModel.looksLikeArchive(urls[0]) {
                open(urls[0])
            } else {
                startNewArchive(with: urls)
            }
        } else {
            addFiles(urls)
        }
    }

    static func looksLikeArchive(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        return SupportedFormats.readable.contains { n.hasSuffix("." + $0) } || n.range(of: #"\.(\d{3}|z\d\d|a\d\d)$"#, options: .regularExpression) != nil
    }
}
