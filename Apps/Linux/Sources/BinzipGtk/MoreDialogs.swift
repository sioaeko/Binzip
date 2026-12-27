// SPDX-License-Identifier: MIT
// Binzip for Linux - extract options, archive info and about windows (the same contents as
// the macOS and Windows dialogs).

import BinzipEngine
import BinzipShared
import CGtk
import Foundation

enum ExtractDialog {
    struct Choice {
        var destination: URL
        var folderMode: Int
        var overwrite: OverwritePolicy
        var onlySelection: Bool
        var openAfter: Bool
    }

    static func show(parent: Widget, archive: Archive, selectionCount: Int, _ done: @escaping (Choice) -> Void) {
        let settings = SharedSettings.load()
        var destination = archive.url.deletingLastPathComponent()
        let content = box(true, spacing: 10)

        let destHeader = label(T("Destination"))
        gtk_widget_add_css_class(destHeader, "heading")
        append(content, destHeader)
        let destLabel = label(destination.path)
        gtk_label_set_ellipsize(cast(destLabel), PANGO_ELLIPSIZE_MIDDLE)
        gtk_widget_set_hexpand(destLabel, gTRUE)
        let folderIcon = gtk_image_new_from_icon_name("folder")!
        var win: Widget?
        let choose = button(T("Choose…")) {
            chooseFiles(parent: win, title: T("Choose a destination folder"), folders: true, multiple: false) { urls in
                if let u = urls.first { destination = u; setLabel(destLabel, u.path) }
            }
        }
        append(content, box(false, spacing: 8, [folderIcon, destLabel, choose]))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let shortcuts = box(false, spacing: 4)
        for (title, url) in [(T("Archive's folder"), archive.url.deletingLastPathComponent()),
                             (T("Desktop"), xdgFolder("XDG_DESKTOP_DIR", fallback: home.appendingPathComponent("Desktop"))),
                             (T("Downloads"), xdgFolder("XDG_DOWNLOAD_DIR", fallback: home.appendingPathComponent("Downloads")))] {
            let b = button(title) { destination = url; setLabel(destLabel, url.path) }
            gtk_widget_add_css_class(b, "flat")
            append(shortcuts, b)
        }
        append(content, shortcuts)

        let folderMode = dropDown([T("Smart (new folder only when needed)"), T("Always create a folder named after the archive"),
                                   T("Extract directly into the destination")], selected: settings.folderMode)
        append(content, formRow(T("Folder"), folderMode))

        let optionsHeader = label(T("Options"))
        gtk_widget_add_css_class(optionsHeader, "heading")
        gtk_widget_set_margin_top(optionsHeader, 6)
        append(content, optionsHeader)
        let overwrite = dropDown(overwriteChoices.map { T($0) }, selected: settings.overwrite)
        append(content, formRow(T("When a file exists"), overwrite))
        let onlySelection = checkButton(T("Only the %d selected item(s)", selectionCount), active: selectionCount > 0)
        if selectionCount > 0 { append(content, onlySelection) }
        let openAfter = checkButton(T("Show the files in the file manager when done"), active: settings.openFolderAfterExtract)
        append(content, openAfter)

        let ok = button(T("Extract")) {
            if let w = win { destroy(w) }
            done(Choice(destination: destination, folderMode: dropDownSelected(folderMode),
                        overwrite: OverwritePolicy(rawValue: dropDownSelected(overwrite)) ?? .ask,
                        onlySelection: selectionCount > 0 && isChecked(onlySelection), openAfter: isChecked(openAfter)))
        }
        gtk_widget_add_css_class(ok, "suggested-action")
        append(content, buttonRow([button(T("Cancel")) { if let w = win { destroy(w) } }, ok]))
        gtk_widget_set_size_request(content, 520, -1)
        win = makeWindow(parent: parent, title: T("Extract"), content: content)
        gtk_window_set_default_widget(cast(win!), ok)
        present(win!)
        gtk_widget_grab_focus(ok)
    }

    /// A user folder from ~/.config/user-dirs.dirs (localized names such as "바탕화면").
    private static func xdgFolder(_ key: String, fallback: URL) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let file = home.appendingPathComponent(".config/user-dirs.dirs")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return fallback }
        for line in text.split(separator: "\n") where line.hasPrefix(key + "=") {
            let value = line.dropFirst(key.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return URL(fileURLWithPath: value.replacingOccurrences(of: "$HOME", with: home.path))
        }
        return fallback
    }
}

let overwriteChoices = ["Ask", "Overwrite", "Skip", "Rename automatically", "Overwrite if newer"]

enum InfoDialog {
    static func show(parent: Widget, archive a: Archive, root: ArchiveNode) {
        let content = box(true, spacing: 14)
        let name = label(a.url.lastPathComponent)
        gtk_widget_add_css_class(name, "title-3")
        let path = dimLabel(a.url.deletingLastPathComponent().path)
        gtk_label_set_ellipsize(cast(path), PANGO_ELLIPSIZE_MIDDLE)
        let icon = gtk_image_new_from_icon_name("io.github.binzip.Binzip")!
        gtk_image_set_pixel_size(cast(icon), 48)
        append(content, box(false, spacing: 12, [icon, box(true, spacing: 2, [name, path])]))

        let ratio = root.totalSize > 0 ? String(format: "%.0f%%", Double(a.archiveFileSize) / Double(root.totalSize) * 100) : "-"
        let rows: [(String, String)] = [
            (T("Format"), a.formatName),
            (T("Files"), "\(root.fileCount)"),
            (T("Original size"), Format.size(root.totalSize)),
            (T("Archive size"), Format.size(a.archiveFileSize) + "  (" + ratio + ")"),
            (T("Solid"), a.isSolid ? T("Yes") : T("No")),
            (T("Encrypted"), a.isEncrypted ? T("Yes") : T("No")),
            (T("Volumes"), "\(a.volumes.count)"),
            (T("Name encoding"), a.codePage == 0 ? "Unicode" : "CP\(a.codePage)"),
        ]
        let g = grid(rowSpacing: 6, columnSpacing: 18)
        for (i, (k, v)) in rows.enumerated() {
            attach(g, dimLabel(k), column: 0, row: Int32(i))
            let value = label(v)
            gtk_label_set_selectable(cast(value), gTRUE)
            attach(g, value, column: 1, row: Int32(i))
        }
        append(content, g)
        if let c = a.comment, !c.isEmpty {
            let header = label(T("Comment"))
            gtk_widget_add_css_class(header, "heading")
            append(content, header)
            let view = gtk_text_view_new()!
            gtk_text_view_set_editable(cast(view), gFALSE)
            gtk_text_view_set_monospace(cast(view), gTRUE)
            gtk_text_view_set_wrap_mode(cast(view), GTK_WRAP_WORD_CHAR)
            gtk_text_buffer_set_text(gtk_text_view_get_buffer(cast(view)), c, -1)
            let scroll = scrolled(view)
            gtk_widget_set_size_request(scroll, -1, 110)
            append(content, scroll)
        }
        var win: Widget?
        let close = button(T("Close")) { if let w = win { destroy(w) } }
        append(content, buttonRow([close]))
        gtk_widget_set_size_request(content, 440, -1)
        win = makeWindow(parent: parent, title: T("Archive Info"), content: content)
        gtk_window_set_default_widget(cast(win!), close)
        present(win!)
        // Focus the button, not the first selectable value (which would show up selected).
        gtk_widget_grab_focus(close)
    }
}

func showAbout(parent: Widget) {
    let about = gtk_about_dialog_new()!
    gtk_about_dialog_set_program_name(cast(about), "Binzip")
    gtk_about_dialog_set_version(cast(about), BinzipVersion.string)
    gtk_about_dialog_set_logo_icon_name(cast(about), "io.github.binzip.Binzip")
    gtk_about_dialog_set_comments(cast(about), T("Archive manager for ZIP, 7Z, RAR, ALZ, EGG and TAR"))
    gtk_about_dialog_set_website(cast(about), "https://github.com/sioaeko/Binzip")
    gtk_about_dialog_set_license_type(cast(about), GTK_LICENSE_MIT_X11)
    gtk_about_dialog_set_copyright(cast(about), "© Binzip contributors")
    gtk_window_set_transient_for(cast(about), cast(parent))
    gtk_window_set_modal(cast(about), gTRUE)
    present(about)
}
