// SPDX-License-Identifier: MIT
// Binzip for Linux - new archive: name, folder, format, level, split volumes, password,
// encryption, solid and "show when done" (the same options as the macOS and Windows dialogs).

import BinzipEngine
import BinzipShared
import CGtk
import Foundation

enum NewArchiveDialog {
    static let splitChoices: [(String, Int64)] = [
        ("No split", 0), ("10 MB", 10 << 20), ("100 MB", 100 << 20), ("700 MB (CD)", 700 << 20),
        ("4,000 MB (FAT32)", 4000 << 20), ("4.7 GB (DVD)", 4_700_000_000), ("Custom…", -1),
    ]

    static func show(parent: Widget, sources: [URL], _ done: @escaping (URL, CompressOptions, Bool) -> Void) {
        let settings = SharedSettings.load()
        let content = box(true, spacing: 10)
        let first = sources[0]
        var folder = first.deletingLastPathComponent()

        // what is being compressed
        let names = sources.prefix(3).map(\.lastPathComponent).joined(separator: ", ") + (sources.count > 3 ? " …" : "")
        let what = box(true, spacing: 2, [label(T("%d item(s) to compress", sources.count)), dimLabel(names)])
        gtk_label_set_ellipsize(cast(gtk_widget_get_last_child(what)), PANGO_ELLIPSIZE_END)
        append(content, what)

        let nameEntry = gtk_entry_new()!
        setEntryText(nameEntry, sources.count == 1 ? first.deletingPathExtension().lastPathComponent : folder.lastPathComponent)
        let extLabel = dimLabel("")
        append(content, formRow(T("Archive name"), box(false, spacing: 6, [nameEntry, extLabel])))
        gtk_widget_set_hexpand(nameEntry, gTRUE)

        let folderLabel = label(folder.path)
        gtk_label_set_ellipsize(cast(folderLabel), PANGO_ELLIPSIZE_MIDDLE)
        gtk_widget_set_hexpand(folderLabel, gTRUE)
        var win: Widget?
        let change = button(T("Change…")) {
            chooseFiles(parent: win, title: T("Choose folder"), folders: true, multiple: false) { urls in
                if let u = urls.first { folder = u; setLabel(folderLabel, u.path) }
            }
        }
        append(content, formRow(T("Destination"), box(false, spacing: 6, [folderLabel, change])))

        let formats = OutputFormat.allCases
        let format = dropDown(formats.map(\.displayName), selected: formats.firstIndex(of: settings.outputFormat) ?? 0)
        append(content, formRow(T("Format"), format))

        let level = gtk_scale_new_with_range(GTK_ORIENTATION_HORIZONTAL, 0, 9, 1)!
        gtk_range_set_value(cast(level), Double(settings.defaultLevel))
        gtk_scale_set_digits(cast(level), 0)
        gtk_scale_set_draw_value(cast(level), gTRUE)
        gtk_scale_set_value_pos(cast(level), GTK_POS_RIGHT)
        for (v, t) in [(0.0, T("Store")), (3.0, T("Fast")), (6.0, T("Normal")), (9.0, T("Best"))] {
            gtk_scale_add_mark(cast(level), v, GTK_POS_BOTTOM, t)
        }
        append(content, formRow(T("Level"), level))

        let split = dropDown(splitChoices.map { T($0.0) }, selected: 0)
        let customSplit = gtk_spin_button_new_with_range(1, 1_000_000, 1)!
        gtk_spin_button_set_value(cast(customSplit), 100)
        let mb = dimLabel("MB")
        let splitRow = formRow(T("Split"), box(false, spacing: 6, [split, customSplit, mb]))
        gtk_widget_set_hexpand(split, gTRUE)
        append(content, splitRow)

        let pw = gtk_password_entry_new()!
        gtk_password_entry_set_show_peek_icon(cast(pw), gTRUE)
        let pw2 = gtk_password_entry_new()!
        gtk_password_entry_set_show_peek_icon(cast(pw2), gTRUE)
        let pwRow = formRow(T("Password"), pw)
        let pw2Row = formRow(T("Confirm password"), pw2)
        append(content, pwRow)
        append(content, pw2Row)
        let encs = ["AES-256", "AES-128", T("ZipCrypto (compatible, weak)")]
        let enc = dropDown(encs, selected: settings.zipEncryption == "aes128" ? 1 : settings.zipEncryption == "zipcrypto" ? 2 : 0)
        let encRow = formRow(T("Method"), enc)
        append(content, encRow)
        let encryptNames = checkButton(T("Encrypt file names"), active: false)
        append(content, encryptNames)
        let solid = checkButton(T("Solid archive"), active: true)
        gtk_widget_set_tooltip_text(solid, T("Compress all files as one stream for a better ratio"))
        append(content, solid)
        let openAfter = checkButton(T("Show the archive in the file manager when done"), active: false)
        append(content, openAfter)
        let error = label("")
        gtk_widget_add_css_class(error, "error")
        append(content, error)

        func update() {
            let fmt = formats[dropDownSelected(format)]
            setLabel(extLabel, "." + fmt.fileExtension)
            gtk_widget_set_visible(splitRow, fmt.supportsSplit ? gTRUE : gFALSE)
            let custom = splitChoices[dropDownSelected(split)].1 < 0
            gtk_widget_set_visible(customSplit, custom ? gTRUE : gFALSE)
            gtk_widget_set_visible(mb, custom ? gTRUE : gFALSE)
            gtk_widget_set_visible(pwRow, fmt.supportsPassword ? gTRUE : gFALSE)
            gtk_widget_set_visible(pw2Row, fmt.supportsPassword ? gTRUE : gFALSE)
            gtk_widget_set_visible(encRow, fmt == .zip ? gTRUE : gFALSE)
            gtk_widget_set_visible(encryptNames, fmt == .sevenZip ? gTRUE : gFALSE)
            gtk_widget_set_sensitive(encryptNames, entryText(pw).isEmpty ? gFALSE : gTRUE)
            gtk_widget_set_visible(solid, fmt == .sevenZip ? gTRUE : gFALSE)
        }
        onSelected(format) { _ in update() }
        onSelected(split) { _ in update() }
        onSignal(raw(pw), "changed") { update() }
        update()

        let ok = button(T("Compress")) {
            let fmt = formats[dropDownSelected(format)]
            let p1 = entryText(pw), p2 = entryText(pw2)
            if fmt.supportsPassword && p1 != p2 { setLabel(error, T("The passwords do not match.")); return }
            if fmt.holdsSingleFile && (sources.count != 1 || (try? sources[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) {
                let key = fmt == .xz ? "XZ holds a single file. Choose TXZ for folders or several files."
                    : fmt == .bz2 ? "BZ2 holds a single file. Choose TBZ for folders or several files."
                    : "GZ holds a single file. Choose TGZ for folders or several files."
                setLabel(error, T(key))
                return
            }
            var o = CompressOptions()
            o.format = fmt
            o.level = Int(gtk_range_get_value(cast(level)))
            o.password = p1.isEmpty || !fmt.supportsPassword ? nil : p1
            o.encryption = [ZipWriteOptions.Encryption.aes256, .aes128, .zipCrypto][dropDownSelected(enc)]
            o.encryptHeaders = fmt == .sevenZip && o.password != nil && isChecked(encryptNames)
            o.solid = fmt != .sevenZip || isChecked(solid)
            o.skipSystemFiles = settings.skipSystemFiles
            let chosen = splitChoices[dropDownSelected(split)].1
            o.splitSize = !fmt.supportsSplit ? 0 : chosen >= 0 ? chosen : Int64(gtk_spin_button_get_value(cast(customSplit)) * 1_048_576)
            var s = SharedSettings.load()
            s.defaultFormat = fmt.rawValue
            s.defaultLevel = o.level
            s.zipEncryption = ["aes256", "aes128", "zipcrypto"][dropDownSelected(enc)]
            s.save()
            let name = entryText(nameEntry).isEmpty ? "Archive" : entryText(nameEntry)
            let url = PathSafety.uniqueURL(folder.appendingPathComponent(name + "." + fmt.fileExtension))
            if let w = win { destroy(w) }
            done(url, o, isChecked(openAfter))
        }
        gtk_widget_add_css_class(ok, "suggested-action")
        append(content, buttonRow([button(T("Cancel")) { if let w = win { destroy(w) } }, ok]))
        gtk_widget_set_size_request(content, 560, -1)
        win = makeWindow(parent: parent, title: T("New Archive"), content: content)
        gtk_window_set_default_widget(cast(win!), ok)
        present(win!)
        gtk_widget_grab_focus(nameEntry)
    }
}
