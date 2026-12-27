// SPDX-License-Identifier: MIT
// Binzip for macOS - application entry point, menus and window management.

import AppKit
import BinzipEngine
import Combine
import SwiftUI

@main
enum BinzipMain {
    static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

/// NSMenuItem that runs a closure.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = .command, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        keyEquivalentModifierMask = modifiers
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { handler() }
}

@MainActor
enum MainMenu {
    private static var settingsWindow: NSWindow?

    static func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 360), styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
            w.title = L("Settings")
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView().environmentObject(AppSettings.shared))
            w.center()
            settingsWindow = w
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func build() -> NSMenu {
        let wm = WindowManager.shared
        let main = NSMenu()

        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            item.submenu = m
            main.addItem(item)
            return item
        }

        let services = NSMenuItem(title: L("Services"), action: nil, keyEquivalent: "")
        services.submenu = NSMenu()
        NSApp.servicesMenu = services.submenu
        _ = submenu("Binzip", [
            ActionItem(L("About Binzip")) { NSApp.orderFrontStandardAboutPanel(nil) },
            .separator(),
            ActionItem(L("Settings…"), key: ",") { showSettings() },
            .separator(),
            services,
            .separator(),
            NSMenuItem(title: L("Hide Binzip"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            NSMenuItem(title: L("Quit Binzip"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
        ])
        _ = submenu(L("File"), [
            ActionItem(L("New Archive…"), key: "n") { wm.activeOrNew().chooseFilesToCompress() },
            ActionItem(L("New Window"), key: "n", modifiers: [.command, .shift]) { wm.newWindow() },
            ActionItem(L("Open Archive…"), key: "o") { wm.openPanel() },
            .separator(),
            ActionItem(L("Close Archive"), key: "w", modifiers: [.command, .option]) { wm.active?.close() },
            NSMenuItem(title: L("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"),
        ])
        _ = submenu(L("Edit"), [
            NSMenuItem(title: L("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: L("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: L("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: L("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
            .separator(),
            ActionItem(L("Find"), key: "f") { wm.active?.focusSearch = true },
        ])
        _ = submenu(L("Archive"), [
            ActionItem(L("Extract…"), key: "e") { wm.active?.extract(.ask) },
            ActionItem(L("Extract Here")) { wm.active?.extract(.here) },
            ActionItem(L("Extract to Folder (Smart)"), key: "e", modifiers: [.command, .shift]) { wm.active?.extract(.smart) },
            .separator(),
            ActionItem(L("Add Files…"), key: "a", modifiers: [.command, .option]) { wm.active?.chooseFilesToAdd() },
            ActionItem(L("Delete"), key: "\u{8}") { wm.active?.deleteSelection() },
            ActionItem(L("Test Archive"), key: "t") { wm.active?.test() },
            ActionItem(L("Open File"), key: "\u{F701}") { wm.active?.view() },
            .separator(),
            ActionItem(L("Archive Info"), key: "i") { wm.active?.showInfo = true },
        ])
        let window = submenu(L("Window"), [
            NSMenuItem(title: L("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"),
            NSMenuItem(title: L("Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""),
        ])
        NSApp.windowsMenu = window.submenu
        _ = submenu(L("Help"), [
            ActionItem(L("Binzip on GitHub")) { NSWorkspace.shared.open(URL(string: "https://github.com/sioaeko/Binzip")!) },
        ])
        return main
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var openedAtLaunch = false
    private let services = ServiceProvider()

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = services
        MainActor.assumeIsolated {
            NSApp.mainMenu = MainMenu.build()
            AppSettings.shared.applyAppearance()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSUpdateDynamicServices()
        // Command line verbs (used by scripts / Automator): Binzip --extract-here a.zip
        let args = CommandLine.arguments.dropFirst()
        if let verb = args.first, verb.hasPrefix("--") {
            let urls = args.dropFirst().map { URL(fileURLWithPath: $0) }
            MainActor.assumeIsolated {
                switch verb {
                case "--extract-here": urls.forEach { QuickActions.extract($0, mode: .here) }
                case "--extract-smart": urls.forEach { QuickActions.extract($0, mode: .smart) }
                case "--extract-folder": urls.forEach { QuickActions.extract($0, mode: .folder) }
                case "--extract-to": QuickActions.extractTo(urls)
                case "--compress-zip": QuickActions.compress(urls)
                case "--compress-7z": QuickActions.compress(urls, format: .sevenZip)
                default: break
                }
            }
            openedAtLaunch = true
        }
        DispatchQueue.main.async {
            if !self.openedAtLaunch && WindowManager.shared.windows.isEmpty {
                WindowManager.shared.newWindow()
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        openedAtLaunch = true
        MainActor.assumeIsolated {
            for u in urls { WindowManager.shared.open(u) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { _ = MainActor.assumeIsolated { WindowManager.shared.newWindow() } }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        m.addItem(withTitle: L("New Window"), action: #selector(newWindowFromDock), keyEquivalent: "")
        return m
    }

    @objc private func newWindowFromDock() {
        _ = MainActor.assumeIsolated { WindowManager.shared.newWindow() }
    }
}

@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    static let shared = WindowManager()
    private(set) var windows: [(NSWindow, ArchiveViewModel)] = []

    var active: ArchiveViewModel? {
        if let key = NSApp.keyWindow, let m = windows.first(where: { $0.0 === key })?.1 { return m }
        return windows.last?.1
    }

    func activeOrNew() -> ArchiveViewModel {
        if let a = active { return a }
        return newWindow()
    }

    @discardableResult
    func newWindow() -> ArchiveViewModel {
        let model = ArchiveViewModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Binzip"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 420)
        window.contentView = NSHostingView(rootView: MainView().environmentObject(model).environmentObject(AppSettings.shared))
        window.delegate = self
        window.setFrameAutosaveName("BinzipMainWindow")
        if windows.isEmpty { window.center() } else if let last = windows.last?.0 {
            window.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 28, y: last.frame.maxY - 28))
        }
        window.tabbingMode = .preferred
        window.makeKeyAndOrderFront(nil)
        windows.append((window, model))
        observeTitle(window, model)
        return model
    }

    private var titleObservers: [ObjectIdentifier: AnyCancellable] = [:]

    private func observeTitle(_ window: NSWindow, _ model: ArchiveViewModel) {
        titleObservers[ObjectIdentifier(window)] = model.$archive
            .receive(on: DispatchQueue.main)
            .sink { [weak window] archive in
                window?.title = archive?.url.lastPathComponent ?? "Binzip"
                window?.representedURL = archive?.url
            }
    }

    func open(_ url: URL) {
        if let empty = windows.first(where: { $0.1.archive == nil && !$0.1.isLoading })?.1 {
            empty.open(url)
            windows.first { $0.1 === empty }?.0.makeKeyAndOrderFront(nil)
        } else {
            newWindow().open(url)
        }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { panel.urls.forEach(open) }
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        windows.removeAll { $0.0 === w }
        titleObservers[ObjectIdentifier(w)] = nil
    }
}
