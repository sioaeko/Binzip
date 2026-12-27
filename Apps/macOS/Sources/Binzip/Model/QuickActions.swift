// SPDX-License-Identifier: MIT
// Binzip for macOS - one-shot operations used by Finder Services, the Dock and the start
// page: extract here / smart extract / extract to / compress to ZIP or 7Z. Each shows its own
// progress window.

import AppKit
import BinzipEngine
import SwiftUI

@MainActor
enum QuickActions {
    enum ExtractMode { case here, smart, folder, to(URL) }

    private static var windows: [NSWindow] = []

    static func extract(_ url: URL, mode: ExtractMode) {
        let job = JobController(kind: .extract, title: String(format: L("Extracting %@"), url.lastPathComponent))
        let window = show(job)
        let settings = AppSettings.shared
        let policy = settings.overwritePolicy
        let openAfter = settings.openFolderAfterExtract
        let cp = settings.defaultCodePage
        let skip = settings.skipSystemFiles
        job.onFinish = { r in
            if r.ok && settings.closeProgressWhenDone && r.warnings.isEmpty { close(window) }
            if r.ok && openAfter, let dest = r.outputURLs.first { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
        }
        job.start { cb in
            do {
                let a = try Archive.open(url, codePage: cp, savedPasswords: cb.savedPasswords, passwordProvider: cb.askPassword)
                let base = a.url.deletingLastPathComponent()
                let dest: URL
                switch mode {
                case .here: dest = base
                case .smart: dest = PathSafety.smartDestination(archive: a.url, entries: a.entries, base: base)
                case .folder: dest = PathSafety.folderNamedAfter(archive: a.url, base: base)
                case .to(let folder): dest = folder
                }
                var o = ExtractOptions(destination: dest)
                o.overwrite = policy
                o.skipSystemFiles = skip
                return Extractor.extract(a, options: o, callbacks: cb)
            } catch {
                var r = JobReport()
                r.errors.append("\(url.lastPathComponent): \(error)")
                return r
            }
        }
    }

    /// Asks for a destination folder, then extracts every archive into it.
    static func extractTo(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("Extract")
        panel.message = L("Choose a destination folder")
        panel.directoryURL = urls[0].deletingLastPathComponent()
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        urls.forEach { extract($0, mode: .to(folder)) }
    }

    static func compress(_ urls: [URL], format: OutputFormat = .zip) {
        guard let first = urls.first else { return }
        let dir = first.deletingLastPathComponent()
        let base = urls.count == 1 ? first.deletingPathExtension().lastPathComponent : dir.lastPathComponent
        var out = dir.appendingPathComponent(base + "." + format.fileExtension)
        out = PathSafety.uniqueURL(out)
        var o = CompressOptions()
        o.format = format
        o.level = AppSettings.shared.defaultLevel
        o.skipSystemFiles = AppSettings.shared.skipSystemFiles
        let job = JobController(kind: .compress, title: String(format: L("Compressing %@"), out.lastPathComponent))
        let window = show(job)
        job.onFinish = { r in
            if r.ok && AppSettings.shared.closeProgressWhenDone { close(window) }
            if r.ok { NSWorkspace.shared.activateFileViewerSelecting([out]) }
        }
        job.start { cb in Compressor.create(at: out, from: urls, options: o, callbacks: cb) }
    }

    private static func show(_ job: JobController) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 210),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = job.title
        window.isReleasedWhenClosed = false
        let view = ProgressPanel(job: job, onClose: { [weak window] in
            if !job.finished { job.cancel() }
            if let w = window { close(w) }
        })
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        windows.append(window)
        return window
    }

    private static func close(_ w: NSWindow) {
        w.orderOut(nil)
        windows.removeAll { $0 === w }
    }
}

/// Finder "Services" menu provider (declared under NSServices in Info.plist).
final class ServiceProvider: NSObject {
    private func urls(from pboard: NSPasteboard) -> [URL] {
        (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    @objc func extractHere(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let u = urls(from: pboard)
        Task { @MainActor in u.forEach { QuickActions.extract($0, mode: .smart) } }
    }

    @objc func extractToFolder(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let u = urls(from: pboard)
        Task { @MainActor in u.forEach { QuickActions.extract($0, mode: .folder) } }
    }

    @objc func extractTo(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let u = urls(from: pboard)
        Task { @MainActor in QuickActions.extractTo(u) }
    }

    @objc func compressToZip(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let u = urls(from: pboard)
        Task { @MainActor in QuickActions.compress(u) }
    }

    @objc func compressTo7z(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let u = urls(from: pboard)
        Task { @MainActor in QuickActions.compress(u, format: .sevenZip) }
    }
}
