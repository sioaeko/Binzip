// SPDX-License-Identifier: MIT
// Binzip for macOS - window content: toolbar, start page or archive browser, status bar.

import AppKit
import BinzipEngine
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @EnvironmentObject var model: ArchiveViewModel
    @EnvironmentObject var settings: AppSettings
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            ToolbarView()
            Divider()
            ZStack {
                if model.archive != nil {
                    BrowserView()
                } else {
                    StartView()
                }
                if model.isLoading {
                    ProgressView(L("Opening…"))
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .background(Color.accentColor.opacity(0.06))
                        .padding(8)
                        .overlay(Text(model.archive == nil ? L("Drop to open or compress") : L("Drop to add to this archive"))
                            .font(.title3.weight(.semibold)))
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBar()
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(providers) { model.handleDrop($0) }
            return true
        }
        .sheet(item: $model.job) { job in
            ProgressPanel(job: job, onClose: {
                if !job.finished { job.cancel() } else { model.job = nil }
            })
            .frame(width: 480)
        }
        .sheet(isPresented: $model.showNewArchive) {
            NewArchiveSheet(sources: model.newArchiveSources)
        }
        .sheet(isPresented: $model.showExtractOptions) {
            ExtractSheet()
        }
        .sheet(isPresented: $model.showInfo) {
            InfoSheet()
        }
        .sheet(item: $model.openPasswordPrompt) { prompt in
            PasswordSheet(itemName: prompt.url.lastPathComponent, wrongBefore: prompt.wrongBefore) { pw, save in
                model.openPasswordPrompt = nil
                if let pw { model.open(prompt.url, password: pw, savePassword: save) }
            }
        }
        .alert(L("Binzip"), isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button(L("OK"), role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

func loadURLs(_ providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
    let group = DispatchGroup()
    var urls: [URL] = []
    let lock = NSLock()
    for p in providers {
        group.enter()
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            if let url {
                lock.lock(); urls.append(url); lock.unlock()
            }
            group.leave()
        }
    }
    group.notify(queue: .main) { completion(urls) }
}

// MARK: - Toolbar (large icons with labels)

struct ToolbarButton: View {
    let title: String
    let symbol: String
    var color: Color = .accentColor
    var enabled = true
    var showsMenuIndicator = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(enabled ? color : .secondary)
                    .frame(height: 28)
                HStack(spacing: 2) {
                    Text(title).font(.system(size: 11))
                    if showsMenuIndicator {
                        Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minWidth: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(ToolbarButtonStyle())
        .disabled(!enabled)
        .help(title)
    }
}

struct ToolbarButtonStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7)
                .fill(configuration.isPressed ? Color.primary.opacity(0.14) : (hover ? Color.primary.opacity(0.07) : .clear)))
            .onHover { hover = $0 }
    }
}

struct ToolbarView: View {
    @EnvironmentObject var model: ArchiveViewModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        let open = model.archive != nil
        let canModify = model.archive?.canModify ?? false
        HStack(spacing: 2) {
            ToolbarButton(title: L("Open"), symbol: "folder.fill", color: .orange) { model.chooseArchiveToOpen() }
            ToolbarButton(title: L("Extract"), symbol: "arrow.up.bin.fill", color: .green, showsMenuIndicator: open) {
                guard open else { model.chooseArchiveToExtract(); return }
                popUpMenu([
                    MenuChoice(L("Extract to…")) { model.extract(.ask) },
                    MenuChoice(L("Extract Here")) { model.extract(.here) },
                    MenuChoice(L("Extract to Folder (Smart)")) { model.extract(.smart) },
                ])
            }
            ToolbarButton(title: L("New"), symbol: "archivebox.fill", color: .blue) { model.chooseFilesToCompress() }
            Divider().frame(height: 36).padding(.horizontal, 4)
            ToolbarButton(title: L("Add"), symbol: "plus.square.fill.on.square.fill", color: .teal, enabled: canModify) { model.chooseFilesToAdd() }
            ToolbarButton(title: L("Delete"), symbol: "trash.fill", color: .red, enabled: canModify && !model.selection.isEmpty) { model.deleteSelection() }
            ToolbarButton(title: L("Test"), symbol: "checkmark.shield.fill", color: .purple, enabled: open) { model.test() }
            ToolbarButton(title: L("View"), symbol: "eye.fill", color: .indigo, enabled: open && !model.selection.isEmpty) { model.view() }
            Divider().frame(height: 36).padding(.horizontal, 4)
            ToolbarButton(title: L("Code Page"), symbol: "character.book.closed.fill", color: .brown, enabled: open,
                          showsMenuIndicator: open) {
                popUpMenu(CodePage.all.map { cp in
                    MenuChoice(L(cp.label), checked: model.archive?.codePage == cp.id) { model.changeCodePage(cp.id) }
                })
            }
            ToolbarButton(title: L("Info"), symbol: "info.circle.fill", color: .gray, enabled: open) { model.showInfo = true }
            Spacer()
            if open {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("Search"), text: $model.searchText).textFieldStyle(.plain).frame(width: 160)
                        .focused($searchFocused)
                    if !model.searchText.isEmpty {
                        Button { model.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
                .padding(.trailing, 10)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.bar)
        .onChange(of: model.focusSearch) { on in
            if on { searchFocused = true; model.focusSearch = false }
        }
    }
}

/// One entry of a native pop-up menu shown from a toolbar button.
struct MenuChoice {
    let title: String
    var checked = false
    let action: () -> Void
    init(_ title: String, checked: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.checked = checked
        self.action = action
    }
}

/// Shows a native menu under the mouse (used by toolbar buttons with a dropdown).
@MainActor
func popUpMenu(_ choices: [MenuChoice]) {
    let menu = NSMenu()
    for c in choices {
        let item = ActionItem(c.title, modifiers: [], c.action)
        item.state = c.checked ? .on : .off
        menu.addItem(item)
    }
    guard let event = NSApp.currentEvent, let view = event.window?.contentView else { return }
    NSMenu.popUpContextMenu(menu, with: event, for: view)
}

// MARK: - Start page

struct StartView: View {
    @EnvironmentObject var model: ArchiveViewModel
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            HStack(spacing: 22) {
                StartTile(title: L("Extract"), subtitle: L("Unpack ZIP, 7Z, ALZ, EGG, TAR…"), symbol: "arrow.up.bin.fill", color: .green) {
                    model.chooseArchiveToExtract()
                }
                StartTile(title: L("New Archive"), subtitle: L("Compress files and folders"), symbol: "archivebox.fill", color: .blue) {
                    model.chooseFilesToCompress()
                }
                StartTile(title: L("Open Archive"), subtitle: L("Browse an archive's contents"), symbol: "folder.fill", color: .orange) {
                    model.chooseArchiveToOpen()
                }
            }
            Text(L("Or drag files and archives into this window."))
                .foregroundStyle(.secondary)
            if !settings.recentURLs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L("Recent")).font(.headline)
                        Spacer()
                        Button(L("Clear")) { settings.clearRecent() }.buttonStyle(.borderless)
                    }
                    ForEach(settings.recentURLs.prefix(6), id: \.self) { url in
                        Button {
                            model.open(url)
                        } label: {
                            HStack {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                                Text(url.lastPathComponent)
                                Text(url.deletingLastPathComponent().path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 560, alignment: .leading)
            }
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

struct StartTile: View {
    let title: String
    let subtitle: String
    let symbol: String
    let color: Color
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                Image(systemName: symbol)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 54))
                    .foregroundStyle(color)
                Text(title).font(.title3.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(width: 180, height: 180)
            .background(RoundedRectangle(cornerRadius: 16).fill(hover ? color.opacity(0.12) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(hover ? color.opacity(0.5) : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

// MARK: - Status bar

struct StatusBar: View {
    @EnvironmentObject var model: ArchiveViewModel

    var body: some View {
        HStack(spacing: 10) {
            Text(model.statusText).lineLimit(1)
            Spacer()
            if let a = model.archive {
                if a.isEncrypted { Label(L("Encrypted"), systemImage: "lock.fill").foregroundStyle(.orange) }
                if a.isSolid { Text(L("Solid")).foregroundStyle(.secondary) }
                if a.volumes.count > 1 { Text(String(format: L("%d volumes"), a.volumes.count)).foregroundStyle(.secondary) }
                Text(a.formatName).padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }
}
