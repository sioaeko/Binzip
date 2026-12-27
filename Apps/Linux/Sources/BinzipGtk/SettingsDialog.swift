// SPDX-License-Identifier: MIT
// Binzip for Linux - settings: General (extract, overwrite, code page, appearance, language),
// Compression defaults and File manager menus. Changes are saved as they are made.

import BinzipEngine
import BinzipShared
import CGtk
import Foundation

enum SettingsDialog {
    private static var open: Widget?

    static func show(parent: Widget) {
        if let w = open { present(w); return }
        let notebook = gtk_notebook_new()!
        gtk_notebook_append_page(cast(notebook), page(general()), label(T("General")))
        gtk_notebook_append_page(cast(notebook), page(compression()), label(T("Compression")))
        gtk_notebook_append_page(cast(notebook), page(passwords()), label(T("Passwords")))
        gtk_notebook_append_page(cast(notebook), page(fileManager()), label(T("File manager")))
        var win: Widget?
        let content = box(true, spacing: 8, [notebook, buttonRow([button(T("Close")) { if let w = win { destroy(w) } }])])
        gtk_widget_set_size_request(content, 580, -1)
        win = makeWindow(parent: parent, title: T("Settings"), content: content, modal: false)
        open = win
        onSignal(raw(win!), "destroy") { open = nil }
        present(win!)
    }

    private static func page(_ child: Widget) -> Widget {
        margins(child, 16)
        return child
    }

    /// Applies `change` to the saved settings and writes them back.
    private static func save(_ change: (inout SharedSettings) -> Void) {
        var s = SharedSettings.load()
        change(&s)
        s.save()
    }

    private static func general() -> Widget {
        let s = SharedSettings.load()
        let content = box(true, spacing: 12)
        let folderMode = dropDown([T("Smart (new folder only when needed)"), T("Always create a folder named after the archive"),
                                   T("Extract directly into the destination")], selected: s.folderMode)
        onSelected(folderMode) { i in save { $0.folderMode = i } }
        append(content, formRow(T("Extract into"), folderMode))
        let overwrite = dropDown(overwriteChoices.map { T($0) }, selected: s.overwrite)
        onSelected(overwrite) { i in save { $0.overwrite = i } }
        append(content, formRow(T("When a file exists"), overwrite))
        let openAfter = checkButton(T("Show extracted files in the file manager"), active: s.openFolderAfterExtract)
        onToggled(openAfter) { on in save { $0.openFolderAfterExtract = on } }
        append(content, openAfter)
        let closeProgress = checkButton(T("Close the progress window when finished"), active: s.closeProgressWhenDone)
        onToggled(closeProgress) { on in save { $0.closeProgressWhenDone = on } }
        append(content, closeProgress)
        let skipSystem = checkButton(T("Ignore system files (.DS_Store, __MACOSX, Thumbs.db)"), active: s.skipSystemFiles)
        onToggled(skipSystem) { on in save { $0.skipSystemFiles = on } }
        append(content, skipSystem)
        let pages = CodePage.all
        let codePage = dropDown(pages.map { T($0.label) }, selected: pages.firstIndex { $0.id == s.codePage } ?? 0)
        onSelected(codePage) { i in save { $0.codePage = pages[i].id } }
        append(content, formRow(T("Default code page for old archives"), codePage))

        let appearance = label(T("Appearance"))
        gtk_widget_add_css_class(appearance, "heading")
        gtk_widget_set_margin_top(appearance, 8)
        append(content, appearance)
        let theme = dropDown([T("Use system setting"), T("Light"), T("Dark")], selected: s.theme)
        onSelected(theme) { i in
            save { $0.theme = i }
            App.applyTheme()
        }
        append(content, formRow(T("Theme"), theme))
        let languages = ["", "en", "ko"]
        let language = dropDown([T("Use system setting"), "English", "한국어"], selected: languages.firstIndex(of: s.language) ?? 0)
        let restart = dimLabel(T("Restart Binzip to apply the language."))
        gtk_widget_set_visible(restart, gFALSE)
        onSelected(language) { i in
            save { $0.language = languages[i] }
            gtk_widget_set_visible(restart, gTRUE)
        }
        append(content, formRow(T("Language"), language))
        append(content, restart)
        return content
    }

    private static func compression() -> Widget {
        let s = SharedSettings.load()
        let content = box(true, spacing: 12)
        let formats = OutputFormat.allCases
        let format = dropDown(formats.map(\.displayName), selected: formats.firstIndex(of: s.outputFormat) ?? 0)
        onSelected(format) { i in save { $0.defaultFormat = formats[i].rawValue } }
        append(content, formRow(T("Default format"), format))
        let level = gtk_spin_button_new_with_range(0, 9, 1)!
        gtk_spin_button_set_value(cast(level), Double(s.defaultLevel))
        onSignal(raw(level), "value-changed") { save { $0.defaultLevel = Int(gtk_spin_button_get_value(cast(level))) } }
        gtk_widget_set_hexpand(level, gFALSE)
        append(content, formRow(T("Compression level"), level))
        let methods = ["aes256", "aes128", "zipcrypto"]
        let enc = dropDown(["AES-256", "AES-128", T("ZipCrypto (compatible, weak)")], selected: methods.firstIndex(of: s.zipEncryption) ?? 0)
        onSelected(enc) { i in save { $0.zipEncryption = methods[i] } }
        append(content, formRow(T("ZIP encryption"), enc))
        return content
    }

    /// The password manager: saved passwords are tried before Binzip asks for one.
    private static func passwords() -> Widget {
        let s = SharedSettings.load()
        let content = box(true, spacing: 10)
        let enabled = checkButton(T("Try saved passwords automatically"), active: s.trySavedPasswords)
        onToggled(enabled) { on in save { $0.trySavedPasswords = on } }
        append(content, enabled)
        append(content, dimLabel(T("When an archive is encrypted, Binzip tries these passwords before asking. They are stored in your settings folder, readable only by you."), wrap: true))

        let entry = gtk_password_entry_new()!
        gtk_password_entry_set_show_peek_icon(cast(entry), gTRUE)
        gtk_widget_set_hexpand(entry, gTRUE)
        let list = box(true, spacing: 2)
        let show = checkButton(T("Show passwords"), active: false)
        let empty = dimLabel(T("No saved passwords."))
        var confirming = false
        let removeAll = gtk_button_new_with_label(T("Remove All"))!

        func refresh() {
            while let child = gtk_widget_get_first_child(list) { gtk_box_remove(cast(list), child) }
            let all = SavedPasswords.all
            for pw in all {
                let text = label(isChecked(show) ? pw : String(repeating: "•", count: min(12, max(6, pw.count))))
                gtk_widget_add_css_class(text, "monospace")
                gtk_label_set_ellipsize(cast(text), PANGO_ELLIPSIZE_END)
                gtk_widget_set_hexpand(text, gTRUE)
                let remove = gtk_button_new_from_icon_name("list-remove-symbolic")!
                gtk_widget_add_css_class(remove, "flat")
                gtk_widget_set_tooltip_text(remove, T("Remove"))
                onClicked(remove) { SavedPasswords.remove(pw); refresh() }
                append(list, box(false, spacing: 8, [text, remove]))
            }
            gtk_widget_set_visible(empty, all.isEmpty ? gTRUE : gFALSE)
            gtk_widget_set_sensitive(removeAll, all.isEmpty ? gFALSE : gTRUE)
        }
        func add() {
            let pw = entryText(entry)
            guard !pw.isEmpty else { return }
            SavedPasswords.add(pw)
            setEntryText(entry, "")
            refresh()
        }
        onSignal(raw(entry), "activate") { add() }
        let addButton = button(T("Add")) { add() }
        // A second click confirms.
        onClicked(removeAll) {
            if !confirming {
                confirming = true
                gtk_button_set_label(cast(removeAll), T("Click again to remove all"))
                return
            }
            confirming = false
            gtk_button_set_label(cast(removeAll), T("Remove All"))
            SavedPasswords.clear()
            refresh()
        }
        onToggled(show) { _ in refresh() }

        append(content, box(false, spacing: 8, [entry, addButton]))
        let scroll = scrolled(list)
        gtk_widget_set_size_request(scroll, -1, 160)
        gtk_scrolled_window_set_has_frame(cast(scroll), gTRUE)
        append(content, scroll)
        append(content, empty)
        let spacer = label("")
        gtk_widget_set_hexpand(spacer, gTRUE)
        append(content, box(false, spacing: 8, [show, spacer, removeAll]))
        refresh()
        return content
    }

    private static func fileManager() -> Widget {
        let content = box(true, spacing: 12)
        let header = label(T("Right-click menu"))
        gtk_widget_add_css_class(header, "heading")
        append(content, header)
        append(content, dimLabel(T("Adds \"Extract here\", \"Extract to…\", \"Compress to ZIP\", \"Compress to 7Z\" and \"New archive…\" to the right-click menu of GNOME Files (Scripts) and KDE Dolphin."), wrap: true))
        let status = dimLabel("")
        func refresh() { setLabel(status, FileManagerMenus.installed ? T("Installed.") : T("Not installed.")) }
        let install = button(T("Install")) {
            do { try FileManagerMenus.install() } catch { setLabel(status, "\(error)"); return }
            refresh()
        }
        gtk_widget_add_css_class(install, "suggested-action")
        let remove = button(T("Remove")) { FileManagerMenus.remove(); refresh() }
        append(content, box(false, spacing: 8, [install, remove, status]))
        refresh()

        let header2 = label(T("Default app"))
        gtk_widget_add_css_class(header2, "heading")
        gtk_widget_set_margin_top(header2, 8)
        append(content, header2)
        append(content, dimLabel(T("Binzip is listed under \"Open With\" for archive types. Choose it as the default application in your file manager's Properties dialog."), wrap: true))
        return content
    }
}

/// Right-click entries for GNOME Files (scripts) and KDE Dolphin (service menus) in the
/// user's own folders, pointing at this binzip-gtk.
enum FileManagerMenus {
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static var nautilus: URL { home.appendingPathComponent(".local/share/nautilus/scripts") }
    private static var dolphin: URL { home.appendingPathComponent(".local/share/kio/servicemenus") }
    private static var exe: String { executableURL.path }

    private static var scripts: [(String, String)] {
        [(T("Binzip - Extract Here"), "--extract-smart"), (T("Binzip - Extract to…"), "--extract-to"),
         (T("Binzip - Compress to ZIP"), "--compress-zip"), (T("Binzip - Compress to 7Z"), "--compress-7z"),
         (T("Binzip - New Archive…"), "--compress")]
    }

    static var installed: Bool { FileManager.default.fileExists(atPath: dolphin.appendingPathComponent("binzip-user.desktop").path) }

    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: nautilus, withIntermediateDirectories: true)
        try fm.createDirectory(at: dolphin, withIntermediateDirectories: true)
        for (name, verb) in scripts {
            let url = nautilus.appendingPathComponent(name)
            try "#!/bin/sh\nIFS=\"\n\"\nexec \"\(exe)\" \(verb) $NAUTILUS_SCRIPT_SELECTED_FILE_PATHS\n".write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let archives = "application/zip;application/x-7z-compressed;application/vnd.rar;application/x-rar;application/x-alz;application/x-egg;application/x-tar;application/x-compressed-tar;application/x-bzip-compressed-tar;application/x-xz-compressed-tar;application/gzip;application/x-bzip2;application/x-xz;"
        let menu = """
        [Desktop Entry]
        Type=Service
        MimeType=\(archives)
        Actions=extractSmart;extractTo;
        X-KDE-Submenu=Binzip

        [Desktop Action extractSmart]
        Name=\(T("Extract Here (Smart)"))
        Icon=io.github.binzip.Binzip
        Exec="\(exe)" --extract-smart %F

        [Desktop Action extractTo]
        Name=\(T("Extract to…"))
        Icon=io.github.binzip.Binzip
        Exec="\(exe)" --extract-to %F

        """
        let compress = """
        [Desktop Entry]
        Type=Service
        MimeType=all/all;
        Actions=compressZip;compress7z;compress;
        X-KDE-Submenu=Binzip

        [Desktop Action compressZip]
        Name=\(T("Compress to ZIP"))
        Icon=io.github.binzip.Binzip
        Exec="\(exe)" --compress-zip %F

        [Desktop Action compress7z]
        Name=\(T("Compress to 7Z"))
        Icon=io.github.binzip.Binzip
        Exec="\(exe)" --compress-7z %F

        [Desktop Action compress]
        Name=\(T("New Archive…"))
        Icon=io.github.binzip.Binzip
        Exec="\(exe)" --compress %F

        """
        try menu.write(to: dolphin.appendingPathComponent("binzip-user.desktop"), atomically: true, encoding: .utf8)
        try compress.write(to: dolphin.appendingPathComponent("binzip-user-compress.desktop"), atomically: true, encoding: .utf8)
        for file in ["binzip-user.desktop", "binzip-user-compress.desktop"] {
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dolphin.appendingPathComponent(file).path)
        }
    }

    static func remove() {
        let fm = FileManager.default
        for (name, _) in scripts { try? fm.removeItem(at: nautilus.appendingPathComponent(name)) }
        for file in ["binzip-user.desktop", "binzip-user-compress.desktop"] { try? fm.removeItem(at: dolphin.appendingPathComponent(file)) }
    }
}
