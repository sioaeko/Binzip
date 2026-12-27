// SPDX-License-Identifier: MIT
// Binzip for Linux - application entry point.
//
//   binzip-gtk [archive...]                 open archives in windows
//   binzip-gtk --extract-smart <archives>   new folder only when needed
//   binzip-gtk --extract-here <archives>    extract next to the archive
//   binzip-gtk --extract-folder <archives>  always into a folder named after the archive
//   binzip-gtk --extract-to <archives>      ask for the destination
//   binzip-gtk --compress-zip <files>       create name.zip next to the files
//   binzip-gtk --compress-7z <files>        create name.7z next to the files
//   binzip-gtk --compress <files>           show the new archive dialog

import BinzipEngine
import BinzipShared
import CGtk
import Foundation

enum App {
    static var verb: String?
    static var files: [URL] = []

    static func looksLikeArchive(_ url: URL) -> Bool {
        let n = url.lastPathComponent.lowercased()
        return SupportedFormats.readable.contains { n.hasSuffix("." + $0) }
            || n.range(of: #"\.(\d{3}|z\d\d|a\d\d)$"#, options: .regularExpression) != nil
    }

    static func quickExtract(_ url: URL, mode: ExtractMode, parent: Widget?) {
        let settings = SharedSettings.load()
        let p = ProgressWindow(parent: parent, title: T("Extracting %@", url.lastPathComponent))
        p.doneTitle = T("Extraction complete")
        p.onFinish = { r in
            if r.ok && settings.openFolderAfterExtract, let d = r.outputURLs.first { openWithDefaultApp(d) }
        }
        p.run { OneShot.extract(url, mode: mode, settings: settings, callbacks: $0) }
    }

    static func quickCompress(_ urls: [URL], format: OutputFormat) {
        let settings = SharedSettings.load()
        let out = OneShot.defaultArchiveURL(for: urls, format: format)
        var o = CompressOptions()
        o.format = format
        o.level = settings.defaultLevel
        o.skipSystemFiles = settings.skipSystemFiles
        let p = ProgressWindow(parent: nil, title: T("Compressing %@", out.lastPathComponent))
        p.doneTitle = T("Compression complete")
        p.run { Compressor.create(at: out, from: urls, options: o, callbacks: $0) }
    }

    /// Binzip's theme setting: follow the desktop, or force light or dark.
    static func applyTheme() {
        guard let gtk = gtk_settings_get_default() else { return }
        let theme = SharedSettings.load().theme
        if theme != 0 { setBoolProperty(raw(gtk), "gtk-application-prefer-dark-theme", theme == 2) }
        Icons.dark = theme == 2 || (theme == 0 && systemPrefersDark(gtk))
    }

    private static func systemPrefersDark(_ gtk: OpaquePointer) -> Bool {
        if boolProperty(raw(gtk), "gtk-application-prefer-dark-theme") { return true }
        let env = ProcessInfo.processInfo.environment["GTK_THEME"] ?? ""
        return env.lowercased().contains("dark")
    }

    static func activate(_ app: UnsafeMutablePointer<GtkApplication>) {
        applyTheme()
        gtk_window_set_default_icon_name("io.github.binzip.Binzip")
        switch verb {
        case "--extract-here": files.forEach { quickExtract($0, mode: .here, parent: nil) }
        case "--extract-smart": files.forEach { quickExtract($0, mode: .smart, parent: nil) }
        case "--extract-folder": files.forEach { quickExtract($0, mode: .folder, parent: nil) }
        case "--extract-to":
            let archives = files
            chooseFiles(parent: nil, title: T("Choose a destination folder"), folders: true, multiple: false) { urls in
                guard let dest = urls.first else { return }
                archives.forEach { quickExtract($0, mode: .to(dest), parent: nil) }
            }
        case "--compress-zip": quickCompress(files, format: .zip)
        case "--compress-7z": quickCompress(files, format: .sevenZip)
        case "--compress":
            let w = MainWindow(app: app)
            w.present()
            w.newArchive(files)
        default:
            if files.isEmpty {
                MainWindow(app: app).present()
            } else {
                for f in files {
                    let w = MainWindow(app: app)
                    w.present()
                    w.open(f)
                }
            }
        }
        // Progress windows are not application windows; keep the app alive while they run.
        if verb != nil { g_application_hold(cast(app)) ; scheduleRelease(app) }
    }

    /// Releases the hold once every progress window is gone.
    private static func scheduleRelease(_ app: UnsafeMutablePointer<GtkApplication>) {
        let cb: @convention(c) (gpointer?) -> gboolean = { data in
            let app: UnsafeMutablePointer<GApplication> = cast(data)
            if ProgressWindow.isIdle && MainWindow.all.isEmpty && FileChooserState.open == 0 {
                g_application_release(app)
                return gFALSE
            }
            return gTRUE
        }
        // Give a destination chooser (--extract-to) time to appear before the first check.
        g_timeout_add(1500, cb, raw(app))
    }

    /// True while a file chooser started without a window is open.
    static var chooserOpen: Bool { FileChooserState.open > 0 }
}

// Arguments: GTK only sees the program name; we handle files and verbs ourselves.
var args = Array(CommandLine.arguments.dropFirst())
if let first = args.first, first.hasPrefix("--") {
    App.verb = first
    args.removeFirst()
}
App.files = args.map { URL(fileURLWithPath: $0).standardizedFileURL }
let startupSettings = SharedSettings.load()
if !startupSettings.language.isEmpty && ProcessInfo.processInfo.environment["BINZIP_LANG"] == nil {
    Strings.language = startupSettings.language
}

let app = gtk_application_new("io.github.binzip.Binzip", GApplicationFlags(rawValue: 1 << 5) /* G_APPLICATION_NON_UNIQUE */)!
onSignal(raw(app), "activate") { App.activate(app) }
var argv0: [UnsafeMutablePointer<CChar>?] = [strdup(CommandLine.arguments[0]), nil]
let status = g_application_run(cast(app), 1, &argv0)
g_object_unref(raw(app))
exit(status)
