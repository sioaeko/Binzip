// SPDX-License-Identifier: MIT
// Binzip for Linux - main window: Bandizip-style toolbar, start page, folder tree, file list.
// Same layout and commands as the macOS and Windows apps.

import BinzipEngine
import BinzipShared
import CGtk
import Foundation

final class MainWindow {
    static var all: [MainWindow] = []

    let window: Widget
    private let app: UnsafeMutablePointer<GtkApplication>
    private let stack: Widget
    private let folderStore: UnsafeMutablePointer<GtkTreeStore>
    private let folderView: Widget
    private let listStore: UnsafeMutablePointer<GtkListStore>
    private let listView: Widget
    private let pathLabel: Widget
    private let upButton: Widget
    private let statusLabel: Widget
    private let badgeLabel: Widget
    private let searchEntry: Widget
    private let recentBox: Widget
    private var modifyButtons: [Widget] = []
    private var archiveButtons: [Widget] = []
    private var extractAnchor: Widget?
    private var codePageAnchor: Widget?
    private var menuAnchor: Widget?

    private(set) var archive: Archive?
    private var root: ArchiveNode?
    private var current: ArchiveNode?
    private var rows: [ArchiveNode] = []
    private var sortKey = 0
    private var sortAscending = true
    private var searchText = ""
    private var settings = SharedSettings.load()
    private var updatingTree = false

    init(app: UnsafeMutablePointer<GtkApplication>) {
        self.app = app
        window = gtk_application_window_new(app)!
        gtk_window_set_title(cast(window), "Binzip")
        gtk_window_set_icon_name(cast(window), "io.github.binzip.Binzip")
        gtk_window_set_default_size(cast(window), 1000, 640)

        // list (name, size, packed, type, modified, method, crc, icon)
        var listTypes: [GType] = [GType](repeating: gTypeString, count: 8)
        listStore = gtk_list_store_newv(8, &listTypes)!
        listView = gtk_tree_view_new_with_model(cast(listStore))!
        var folderTypes: [GType] = [gTypeString, gTypeString, gTypeString] // name, path, icon
        folderStore = gtk_tree_store_newv(3, &folderTypes)!
        folderView = gtk_tree_view_new_with_model(cast(folderStore))!
        pathLabel = label("")
        gtk_label_set_ellipsize(cast(pathLabel), PANGO_ELLIPSIZE_START)
        upButton = gtk_button_new_from_icon_name("go-up-symbolic")!
        statusLabel = label("")
        badgeLabel = label("", xalign: 1)
        searchEntry = gtk_search_entry_new()!
        recentBox = box(true, spacing: 2)
        stack = gtk_stack_new()!

        buildUI()
        MainWindow.all.append(self)
        onSignal(raw(window), "destroy") { [unowned self] in MainWindow.all.removeAll { $0 === self } }
    }

    // MARK: layout

    private func buildUI() {
        // Provide client-side window controls on compositors such as Hyprland.
        let headerBar = gtk_header_bar_new()!
        gtk_header_bar_set_show_title_buttons(cast(headerBar), gTRUE)
        gtk_window_set_titlebar(cast(window), headerBar)

        let toolbar = box(false, spacing: 2)
        margins(toolbar, 6)
        let extractButton = toolButton(T("Extract"), icon: "extract", fallback: "folder-download-symbolic", dropdown: true) { [unowned self] in extractMenu() }
        let codePageButton = toolButton(T("Code Page"), icon: "code-page", fallback: "preferences-desktop-locale-symbolic", dropdown: true) { [unowned self] in codePageMenu() }
        let add = toolButton(T("Add"), icon: "add", fallback: "list-add-symbolic") { [unowned self] in chooseFilesToAdd() }
        let del = toolButton(T("Delete"), icon: "delete", fallback: "user-trash-symbolic") { [unowned self] in deleteSelection() }
        let test = toolButton(T("Test"), icon: "test", fallback: "object-select-symbolic") { [unowned self] in runTest() }
        let view = toolButton(T("View"), icon: "view", fallback: "view-reveal-symbolic") { [unowned self] in viewSelection() }
        let info = toolButton(T("Info"), icon: "info", fallback: "dialog-information-symbolic") { [unowned self] in showInfo() }
        extractAnchor = extractButton
        codePageAnchor = codePageButton
        modifyButtons = [add, del]
        archiveButtons = [test, view, info, codePageButton]
        for w in [toolButton(T("Open"), icon: "open", fallback: "folder-open-symbolic") { [unowned self] in chooseArchive() },
                  extractButton,
                  toolButton(T("New"), icon: "new-archive", fallback: "package-x-generic-symbolic") { [unowned self] in chooseFilesToCompress() },
                  gtk_separator_new(GTK_ORIENTATION_VERTICAL)!, add, del, test, view,
                  gtk_separator_new(GTK_ORIENTATION_VERTICAL)!, codePageButton, info] {
            append(toolbar, w)
        }
        let spacer = label("")
        gtk_widget_set_hexpand(spacer, gTRUE)
        append(toolbar, spacer)
        gtk_search_entry_set_placeholder_text(cast(searchEntry), T("Search"))
        gtk_widget_set_valign(searchEntry, GTK_ALIGN_CENTER)
        gtk_widget_set_size_request(searchEntry, 200, -1)
        onSignal(raw(searchEntry), "search-changed") { [unowned self] in
            searchText = entryText(searchEntry).trimmingCharacters(in: .whitespaces)
            fillList()
        }
        append(toolbar, searchEntry)
        let menu = gtk_button_new_from_icon_name("open-menu-symbolic")!
        gtk_widget_add_css_class(menu, "flat")
        gtk_widget_set_valign(menu, GTK_ALIGN_CENTER)
        gtk_widget_set_tooltip_text(menu, T("More"))
        onClicked(menu) { [unowned self] in mainMenu() }
        menuAnchor = menu
        append(toolbar, menu)

        // start page: three tiles, a hint and the recent archives
        let start = box(true, spacing: 18)
        gtk_widget_set_valign(start, GTK_ALIGN_CENTER)
        gtk_widget_set_halign(start, GTK_ALIGN_CENTER)
        let tiles = box(false, spacing: 18)
        for (title, sub, icon, fallback, action) in [
            (T("Extract"), T("Unpack ZIP, 7Z, ALZ, EGG, TAR…"), "extract", "folder-download-symbolic", { [unowned self] in chooseArchiveToExtract() }),
            (T("New Archive"), T("Compress files and folders"), "new-archive", "package-x-generic-symbolic", { [unowned self] in chooseFilesToCompress() }),
            (T("Open Archive"), T("Browse an archive's contents"), "open", "folder-open-symbolic", { [unowned self] in chooseArchive() }),
        ] as [(String, String, String, String, () -> Void)] {
            let b = gtk_button_new()!
            let t = label(title, xalign: 0.5)
            gtk_widget_add_css_class(t, "title-3")
            let s = label(keepWordsTogether(sub), xalign: 0.5)
            gtk_label_set_wrap(cast(s), gTRUE)
            gtk_label_set_justify(cast(s), GTK_JUSTIFY_CENTER)
            gtk_label_set_max_width_chars(cast(s), 18)
            gtk_widget_add_css_class(s, "dim-label")
            let inner = box(true, spacing: 8, [Icons.image(icon, size: 56, fallback: fallback), t, s])
            margins(inner, 18)
            gtk_button_set_child(cast(b), inner)
            gtk_widget_set_size_request(b, 196, 196)
            onClicked(b, action)
            append(tiles, b)
        }
        append(start, tiles)
        let hint = label(T("Or drag files and archives into this window."), xalign: 0.5)
        gtk_widget_add_css_class(hint, "dim-label")
        append(start, hint)
        gtk_widget_set_margin_top(recentBox, 6)
        append(start, recentBox)

        // browser
        gtk_tree_view_set_headers_visible(cast(folderView), gFALSE)
        addColumn(folderView, title: T("Folder"), textColumn: 0, iconColumn: 2, expand: true)
        onSignal(raw(gtk_tree_view_get_selection(cast(folderView))), "changed") { [unowned self] in folderSelected() }

        let headers = [T("Name"), T("Size"), T("Packed"), T("Type"), T("Modified"), T("Method"), "CRC32"]
        for (i, h) in headers.enumerated() {
            addColumn(listView, title: h, textColumn: Int32(i), iconColumn: i == 0 ? 7 : nil, expand: i == 0,
                      alignRight: i == 1 || i == 2) { [unowned self] in sortBy(i) }
        }
        gtk_tree_view_set_search_column(cast(listView), 0)
        gtk_tree_selection_set_mode(gtk_tree_view_get_selection(cast(listView)), GTK_SELECTION_MULTIPLE)
        onRowActivated(listView) { [unowned self] row in activate(row) }
        onSignal(raw(gtk_tree_view_get_selection(cast(listView))), "changed") { [unowned self] in updateStatus() }
        onRightClick(listView) { [unowned self] x, y in contextMenu(x, y) }
        onDragFiles(listView) { [unowned self] in filesForDrag() }
        addShortcut(listView, "Delete", global: false) { [unowned self] in deleteSelection() }
        addShortcut(listView, "BackSpace", global: false) { [unowned self] in goUp() }

        gtk_widget_add_css_class(upButton, "flat")
        gtk_widget_set_tooltip_text(upButton, T("Up one level"))
        onClicked(upButton) { [unowned self] in goUp() }
        let pathBar = box(false, spacing: 6, [upButton, pathLabel])
        margins(pathBar, 4)
        let right = box(true, spacing: 0, [pathBar, scrolled(listView)])
        let paned = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL)!
        gtk_paned_set_start_child(cast(paned), scrolled(folderView))
        gtk_paned_set_end_child(cast(paned), right)
        gtk_paned_set_position(cast(paned), 240)

        gtk_stack_add_named(cast(stack), start, "start")
        gtk_stack_add_named(cast(stack), paned, "browser")
        gtk_widget_set_vexpand(stack, gTRUE)

        gtk_widget_set_hexpand(statusLabel, gTRUE)
        gtk_label_set_ellipsize(cast(statusLabel), PANGO_ELLIPSIZE_END)
        let statusBar = box(false, spacing: 12, [statusLabel, badgeLabel])
        margins(statusBar, 4)
        gtk_widget_set_margin_start(statusBar, 10)
        gtk_widget_set_margin_end(statusBar, 10)
        gtk_widget_add_css_class(statusBar, "dim-label")
        let main = box(true, spacing: 0, [toolbar, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, stack,
                                           gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, statusBar])
        gtk_window_set_child(cast(window), main)
        onFileDrop(main) { [unowned self] urls in handleDrop(urls) }
        addShortcuts()
        refreshButtons()
        refreshRecent()
        updateStatus()
    }

    private func addShortcuts() {
        let shortcuts: [(String, () -> Void)] = [
            ("<Control>o", { [unowned self] in chooseArchive() }),
            ("<Control>n", { [unowned self] in chooseFilesToCompress() }),
            ("<Control><Shift>n", { [unowned self] in newWindow() }),
            ("<Control>e", { [unowned self] in if archive != nil { extractTo() } else { chooseArchiveToExtract() } }),
            ("<Control><Shift>e", { [unowned self] in extract(.smart) }),
            ("<Control>t", { [unowned self] in runTest() }),
            ("<Control>i", { [unowned self] in showInfo() }),
            ("<Control>w", { [unowned self] in if archive != nil { closeArchive() } else { destroy(window) } }),
            ("<Control>f", { [unowned self] in if archive != nil { gtk_widget_grab_focus(searchEntry) } }),
            ("<Control>comma", { [unowned self] in SettingsDialog.show(parent: window) }),
            ("F5", { [unowned self] in reload() }),
            ("<Alt>Up", { [unowned self] in goUp() }),
        ]
        for (trigger, action) in shortcuts { addShortcut(window, trigger, action) }
    }

    func present() { gtk_window_present(cast(window)) }

    private func refreshButtons() {
        let open = archive != nil
        for b in archiveButtons { gtk_widget_set_sensitive(b, open ? gTRUE : gFALSE) }
        for b in modifyButtons { gtk_widget_set_sensitive(b, archive?.canModify == true ? gTRUE : gFALSE) }
        gtk_widget_set_visible(searchEntry, open ? gTRUE : gFALSE)
        gtk_stack_set_visible_child_name(cast(stack), open ? "browser" : "start")
    }

    /// The start page's list of recently opened archives (those that still exist).
    func refreshRecent() {
        settings = SharedSettings.load()
        while let child = gtk_widget_get_first_child(recentBox) { gtk_box_remove(cast(recentBox), child) }
        let recent = settings.recent.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }.prefix(6)
        gtk_widget_set_visible(recentBox, recent.isEmpty ? gFALSE : gTRUE)
        guard !recent.isEmpty else { return }
        let title = label(T("Recent"))
        gtk_widget_add_css_class(title, "heading")
        gtk_widget_set_hexpand(title, gTRUE)
        let clear = gtk_button_new_with_label(T("Clear"))!
        gtk_widget_add_css_class(clear, "flat")
        onClicked(clear) {
            var s = SharedSettings.load()
            s.clearRecent()
            MainWindow.all.forEach { $0.refreshRecent() }
        }
        append(recentBox, box(false, spacing: 6, [title, clear]))
        for url in recent {
            let b = gtk_button_new()!
            gtk_widget_add_css_class(b, "flat")
            let name = label(url.lastPathComponent)
            let folder = dimLabel(url.deletingLastPathComponent().path)
            gtk_label_set_ellipsize(cast(folder), PANGO_ELLIPSIZE_MIDDLE)
            gtk_widget_set_hexpand(folder, gTRUE)
            let icon = gtk_image_new_from_icon_name("package-x-generic")!
            gtk_button_set_child(cast(b), box(false, spacing: 8, [icon, name, folder]))
            gtk_widget_set_size_request(b, 600, -1)
            onClicked(b) { [unowned self] in open(url) }
            append(recentBox, b)
        }
    }

    // MARK: opening

    func open(_ url: URL, codePage: Int? = nil, password: String? = nil, savePassword: Bool = false) {
        let cp = codePage ?? settings.codePage
        setLabel(statusLabel, T("Opening…"))
        let parent = window
        let saved = SavedPasswords.forJobs
        Thread.detachNewThread { [weak self] in
            do {
                let a = try Archive.open(url, codePage: cp, password: password, savedPasswords: saved)
                if savePassword, let password, a.password == password { SavedPasswords.add(password) }
                onMain { self?.loaded(a) }
            } catch let e as ArchiveError where e.code == .passwordRequired || e.code == .wrongPassword {
                onMain {
                    askPassword(parent: parent, item: url.lastPathComponent, wrongBefore: password != nil) { pw, save in
                        if let pw { self?.open(url, codePage: cp, password: pw, savePassword: save) } else { self?.updateStatus() }
                    }
                }
            } catch {
                onMain {
                    self?.updateStatus()
                    showMessage(parent: parent, title: T("Error"), text: T("Cannot open %@:\n%@", url.lastPathComponent, "\(error)"))
                }
            }
        }
    }

    private func loaded(_ a: Archive) {
        archive = a
        root = ArchiveNode.build(a.entries, rootName: a.url.lastPathComponent)
        current = root
        settings = SharedSettings.load()
        settings.addRecent(a.url)
        MainWindow.all.forEach { $0.refreshRecent() }
        gtk_window_set_title(cast(window), a.url.lastPathComponent + " - Binzip")
        fillFolders()
        fillList()
        refreshButtons()
    }

    private func reload() {
        guard let a = archive else { return }
        let path = current?.path ?? ""
        do {
            let fresh = try Archive.open(a.url, codePage: a.codePage, password: a.password)
            loaded(fresh)
            if let n = root?.node(at: path) { current = n; fillList() }
        } catch {
            showMessage(parent: window, title: T("Error"), text: "\(error)")
        }
    }

    private func closeArchive() {
        archive = nil
        root = nil
        current = nil
        rows = []
        setEntryText(searchEntry, "")
        searchText = ""
        gtk_list_store_clear(listStore)
        gtk_tree_store_clear(folderStore)
        gtk_window_set_title(cast(window), "Binzip")
        refreshButtons()
        refreshRecent()
        updateStatus()
    }

    private func newWindow() {
        let w = MainWindow(app: app)
        w.present()
    }

    // MARK: tree & list

    private func fillFolders() {
        updatingTree = true
        gtk_tree_store_clear(folderStore)
        guard let root else { updatingTree = false; return }
        func add(_ node: ArchiveNode, parent: UnsafeMutablePointer<GtkTreeIter>?) {
            var iter = GtkTreeIter()
            gtk_tree_store_append(folderStore, &iter, parent)
            setValue(folderStore, &iter, 0, node.name)
            setValue(folderStore, &iter, 1, node.path)
            setValue(folderStore, &iter, 2, node.parent == nil ? "package-x-generic" : "folder")
            for f in node.folders { add(f, parent: &iter) }
        }
        add(root, parent: nil)
        if let first = gtk_tree_path_new_first() {
            gtk_tree_view_expand_row(cast(folderView), first, gFALSE)
            gtk_tree_path_free(first)
        }
        updatingTree = false
    }

    private func folderSelected() {
        guard !updatingTree else { return }
        var model: OpaquePointer?
        var iter = GtkTreeIter()
        guard gtk_tree_selection_get_selected(gtk_tree_view_get_selection(cast(folderView)), &model, &iter) != 0 else { return }
        let path = stringValue(model, &iter, 1)
        if let n = root?.node(at: path), n !== current {
            current = n
            if !searchText.isEmpty { setEntryText(searchEntry, ""); searchText = "" }
            fillList()
        }
    }

    private func sortBy(_ key: Int) {
        if sortKey == key { sortAscending.toggle() } else { sortKey = key; sortAscending = true }
        fillList()
    }

    private func fillList() {
        gtk_list_store_clear(listStore)
        guard let folder = current, let root else { return }
        let searching = !searchText.isEmpty
        let items = searching ? root.search(searchText) : folder.children
        rows = items.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let r: Bool
            switch sortKey {
            case 1: r = a.size < b.size
            case 2: r = a.packed < b.packed
            case 3: r = a.kind < b.kind
            case 4: r = (a.modified ?? .distantPast) < (b.modified ?? .distantPast)
            default: r = (searching ? a.path : a.name).localizedStandardCompare(searching ? b.path : b.name) == .orderedAscending
            }
            return sortAscending ? r : !r
        }
        for n in rows {
            var iter = GtkTreeIter()
            gtk_list_store_append(listStore, &iter)
            setValue(listStore, &iter, 0, (searching ? n.path : n.name) + (n.entry?.isEncrypted == true ? " 🔒" : ""))
            setValue(listStore, &iter, 1, n.isDirectory && n.entry == nil && n.totalSize == 0 ? "" : Format.size(n.size))
            setValue(listStore, &iter, 2, n.packed >= 0 ? Format.size(n.packed) : "")
            setValue(listStore, &iter, 3, n.kind)
            setValue(listStore, &iter, 4, Format.date(n.modified))
            setValue(listStore, &iter, 5, n.isDirectory ? "" : n.entry?.method ?? "")
            setValue(listStore, &iter, 6, n.isDirectory ? "" : n.entry?.crc32.map { String(format: "%08X", $0) } ?? "")
            setValue(listStore, &iter, 7, n.isDirectory ? "folder" : "text-x-generic")
        }
        setLabel(pathLabel, searching ? T("Search results for \"%@\"", searchText) : folder.breadcrumb.map(\.name).joined(separator: " › "))
        gtk_widget_set_sensitive(upButton, !searching && folder.parent != nil ? gTRUE : gFALSE)
        updateStatus()
    }

    private var selectedNodes: [ArchiveNode] { selectedRows(listView).compactMap { $0 < rows.count ? rows[$0] : nil } }

    private func updateStatus() {
        guard let a = archive, let root else {
            setLabel(statusLabel, T("Drop files here to open or compress them"))
            setLabel(badgeLabel, "")
            return
        }
        var badges: [String] = []
        if a.isEncrypted { badges.append("🔒 " + T("Encrypted")) }
        if a.isSolid { badges.append(T("Solid")) }
        if a.volumes.count > 1 { badges.append(T("%d volumes", a.volumes.count)) }
        badges.append(a.formatName)
        setLabel(badgeLabel, badges.joined(separator: "   "))
        let sel = selectedNodes
        if !sel.isEmpty {
            setLabel(statusLabel, T("%d selected, %@", sel.count, Format.size(sel.reduce(0) { $0 + $1.size })))
            return
        }
        let ratio = root.totalSize > 0 ? Double(a.archiveFileSize) / Double(root.totalSize) * 100 : 0
        setLabel(statusLabel, T("%d files, %@ (compressed %@, %.0f%%)", root.fileCount, Format.size(root.totalSize),
                                Format.size(a.archiveFileSize), String(format: "%.0f", ratio)))
    }

    private func activate(_ row: Int) {
        guard row < rows.count else { return }
        let n = rows[row]
        if n.isDirectory {
            current = n
            if !searchText.isEmpty { setEntryText(searchEntry, ""); searchText = "" }
            fillList()
        } else {
            view([n])
        }
    }

    private func goUp() {
        guard searchText.isEmpty else { return }
        if let p = current?.parent { current = p; fillList() }
    }

    // MARK: menus

    private func mainMenu() {
        guard let anchor = menuAnchor else { return }
        showMenu(on: anchor, [
            MenuItem(T("New Window")) { [unowned self] in newWindow() },
            MenuItem(T("Open Archive…")) { [unowned self] in chooseArchive() },
            MenuItem(T("New Archive…")) { [unowned self] in chooseFilesToCompress() },
            MenuItem(T("Close Archive"), enabled: archive != nil) { [unowned self] in closeArchive() },
            .separator,
            MenuItem(T("Settings…")) { [unowned self] in SettingsDialog.show(parent: window) },
            MenuItem(T("About Binzip")) { [unowned self] in showAbout(parent: window) },
        ])
    }

    private func extractMenu() {
        guard archive != nil else { chooseArchiveToExtract(); return }
        showMenu(on: extractAnchor ?? window, [
            MenuItem(T("Extract to…")) { [unowned self] in extractTo() },
            MenuItem(T("Extract Here")) { [unowned self] in extract(.here) },
            MenuItem(T("Extract to Folder (Smart)")) { [unowned self] in extract(.smart) },
        ])
    }

    private func codePageMenu() {
        guard let a = archive else { return }
        showMenu(on: codePageAnchor ?? window, CodePage.all.map { cp in
            MenuItem((a.codePage == cp.id ? "✓  " : "     ") + T(cp.label)) { [unowned self] in
                do { try a.setCodePage(cp.id); loaded(a) } catch { showMessage(parent: window, title: T("Error"), text: "\(error)") }
            }
        })
    }

    /// Right click in the file list: select the row under the pointer, then show its commands.
    private func contextMenu(_ x: Double, _ y: Double) {
        guard let a = archive else { return }
        var bx: gint = 0, by: gint = 0
        gtk_tree_view_convert_widget_to_bin_window_coords(cast(listView), gint(x), gint(y), &bx, &by)
        var path: OpaquePointer?
        let sel = gtk_tree_view_get_selection(cast(listView))
        if gtk_tree_view_get_path_at_pos(cast(listView), bx, by, &path, nil, nil, nil) != 0, let path {
            if gtk_tree_selection_path_is_selected(sel, path) == 0 {
                gtk_tree_selection_unselect_all(sel)
                gtk_tree_selection_select_path(sel, path)
            }
            gtk_tree_path_free(path)
        } else {
            gtk_tree_selection_unselect_all(sel)
        }
        let canModify = a.canModify
        let items: [MenuItem] = selectedNodes.isEmpty ? [
            MenuItem(T("Add Files…"), enabled: canModify) { [unowned self] in chooseFilesToAdd() },
            MenuItem(T("Extract All…")) { [unowned self] in extractTo() },
        ] : [
            MenuItem(T("Open")) { [unowned self] in viewSelection() },
            .separator,
            MenuItem(T("Extract to…")) { [unowned self] in extractTo() },
            MenuItem(T("Extract Here")) { [unowned self] in extract(.here) },
            MenuItem(T("Extract to Folder (Smart)")) { [unowned self] in extract(.smart) },
            .separator,
            MenuItem(T("Delete"), enabled: canModify) { [unowned self] in deleteSelection() },
            MenuItem(T("Copy Path")) { [unowned self] in
                let text = selectedNodes.map(\.path).joined(separator: "\n")
                gdk_clipboard_set_text(gtk_widget_get_clipboard(listView), text)
            },
        ]
        showMenu(on: listView, at: (x, y), items)
    }

    // MARK: actions

    private func selectedEntriesOrAll() -> [ArchiveEntry]? {
        let sel = selectedNodes
        return sel.isEmpty ? nil : sel.flatMap { $0.allEntries() }
    }

    private enum Target { case here, smart }

    private func extract(_ target: Target) {
        guard let a = archive else { return }
        let base = a.url.deletingLastPathComponent()
        runExtract(to: base, folderMode: target == .smart ? 0 : 2, overwrite: settings.overwritePolicy,
                   onlySelection: !selectedNodes.isEmpty, openAfter: settings.openFolderAfterExtract)
    }

    private func extractTo() {
        guard let a = archive else { return }
        ExtractDialog.show(parent: window, archive: a, selectionCount: selectedNodes.count) { [weak self] choice in
            self?.runExtract(to: choice.destination, folderMode: choice.folderMode, overwrite: choice.overwrite,
                             onlySelection: choice.onlySelection, openAfter: choice.openAfter)
        }
    }

    /// folderMode: 0 smart, 1 always a folder named after the archive, 2 directly into `base`.
    private func runExtract(to base: URL, folderMode: Int, overwrite: OverwritePolicy, onlySelection: Bool, openAfter: Bool) {
        guard let a = archive else { return }
        let entries = onlySelection ? selectedEntriesOrAll() : nil
        let dest: URL
        switch folderMode {
        case 0: dest = PathSafety.smartDestination(archive: a.url, entries: entries ?? a.entries, base: base)
        case 1: dest = PathSafety.folderNamedAfter(archive: a.url, base: base)
        default: dest = base
        }
        var o = ExtractOptions(destination: dest)
        o.entries = entries
        o.overwrite = overwrite
        o.skipSystemFiles = settings.skipSystemFiles
        if entries != nil, searchText.isEmpty, let folder = current, !folder.path.isEmpty { o.stripPrefix = folder.path }
        let p = ProgressWindow(parent: window, title: T("Extracting %@", a.url.lastPathComponent))
        p.doneTitle = T("Extraction complete")
        p.onFinish = { r in if r.ok && openAfter { openWithDefaultApp(dest) } }
        p.run { Extractor.extract(a, options: o, callbacks: $0) }
    }

    private func runTest() {
        guard let a = archive else { return }
        let p = ProgressWindow(parent: window, title: T("Testing %@", a.url.lastPathComponent))
        p.closeWhenDone = false
        p.doneTitle = T("Test complete")
        p.doneDetail = { r in T("No errors found in %d file(s)", r.processedFiles) }
        p.run { Extractor.test(a, callbacks: $0) }
    }

    /// Extracts `nodes` into a new temporary folder; returns the extracted top-level items.
    private func extractToTemp(_ nodes: [ArchiveNode]) -> [URL] {
        guard let a = archive, !nodes.isEmpty else { return [] }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("binzip-\(UUID().uuidString.prefix(8))")
        var out: [URL] = []
        for n in nodes {
            var o = ExtractOptions(destination: temp)
            o.entries = n.allEntries()
            o.overwrite = .overwrite
            if let parent = n.parent, !parent.path.isEmpty { o.stripPrefix = parent.path }
            var cb = JobCallbacks()
            cb.savedPasswords = SavedPasswords.forJobs
            if Extractor.extract(a, options: o, callbacks: cb).ok { out.append(temp.appendingPathComponent(n.name)) }
        }
        return out
    }

    private func filesForDrag() -> [URL] { extractToTemp(selectedNodes) }

    private func view(_ nodes: [ArchiveNode]? = nil) {
        guard let a = archive else { return }
        let files = (nodes ?? selectedNodes).filter { !$0.isDirectory }
        guard !files.isEmpty else { return }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("binzip-\(UUID().uuidString.prefix(8))")
        var o = ExtractOptions(destination: temp)
        o.entries = files.compactMap(\.entry)
        o.flatten = true
        o.overwrite = .overwrite
        let p = ProgressWindow(parent: window, title: T("Opening"))
        p.onFinish = { r in if r.ok { files.forEach { openWithDefaultApp(temp.appendingPathComponent($0.name)) } } }
        p.run { Extractor.extract(a, options: o, callbacks: $0) }
    }

    private func viewSelection() { view() }

    private func chooseFilesToAdd() {
        chooseFiles(parent: window, title: T("Add Files…"), folders: false, multiple: true) { [weak self] urls in
            if !urls.isEmpty { self?.add(urls) }
        }
    }

    private func add(_ urls: [URL]) {
        guard let a = archive, a.canModify else { return }
        let folder = searchText.isEmpty ? current?.path ?? "" : ""
        let p = ProgressWindow(parent: window, title: T("Adding to %@", a.url.lastPathComponent))
        p.onFinish = { [weak self] r in if r.ok { self?.reload() } }
        var o = CompressOptions()
        o.level = settings.defaultLevel
        o.skipSystemFiles = settings.skipSystemFiles
        p.run { ArchiveEditor.modify(a, adding: urls, intoFolder: folder, options: o, callbacks: $0) }
    }

    private func deleteSelection() {
        guard let a = archive, a.canModify else { return }
        let sel = selectedNodes
        guard !sel.isEmpty else { return }
        confirm(parent: window, title: T("Delete"), text: T("Delete %d item(s) from the archive?", sel.count) + "\n" + T("This cannot be undone."),
                ok: T("Delete")) { [weak self] ok in
            guard ok, let self else { return }
            let p = ProgressWindow(parent: window, title: T("Deleting from %@", a.url.lastPathComponent))
            p.onFinish = { [weak self] r in if r.ok { self?.reload() } }
            let paths = sel.map(\.path)
            p.run { ArchiveEditor.modify(a, adding: [], removing: paths, callbacks: $0) }
        }
    }

    private func showInfo() {
        guard let a = archive, let root else { return }
        InfoDialog.show(parent: window, archive: a, root: root)
    }

    func chooseArchive() {
        chooseFiles(parent: window, title: T("Open Archive…"), folders: false, multiple: true) { [weak self] urls in
            guard let self else { return }
            for (i, u) in urls.enumerated() {
                if i == 0 && archive == nil { open(u) } else { let w = MainWindow(app: app); w.present(); w.open(u) }
            }
        }
    }

    private func chooseArchiveToExtract() {
        chooseFiles(parent: window, title: T("Choose archives to extract"), folders: false, multiple: true) { [weak self] urls in
            guard let self else { return }
            for u in urls { App.quickExtract(u, mode: .smart, parent: window) }
        }
    }

    func chooseFilesToCompress() {
        chooseFiles(parent: window, title: T("Choose files and folders to compress"), folders: false, multiple: true) { [weak self] urls in
            if !urls.isEmpty { self?.newArchive(urls) }
        }
    }

    func newArchive(_ sources: [URL]) {
        NewArchiveDialog.show(parent: window, sources: sources) { [weak self] url, options, openAfter in
            guard let self else { return }
            let p = ProgressWindow(parent: window, title: T("Compressing %@", url.lastPathComponent))
            p.doneTitle = T("Compression complete")
            p.onFinish = { r in if r.ok && openAfter { openWithDefaultApp(url.deletingLastPathComponent()) } }
            p.run { Compressor.create(at: url, from: sources, options: options, callbacks: $0) }
        }
    }

    private func handleDrop(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let a = archive {
            if a.canModify { add(urls) } else { newArchive(urls) }
        } else if urls.count == 1, App.looksLikeArchive(urls[0]) {
            open(urls[0])
        } else {
            newArchive(urls)
        }
    }
}
