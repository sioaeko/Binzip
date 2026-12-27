// SPDX-License-Identifier: MIT
// Binzip for macOS - progress, new archive, extract, password, overwrite and info dialogs.

import AppKit
import BinzipEngine
import SwiftUI

// MARK: - Progress

struct ProgressPanel: View {
    @ObservedObject var job: JobController
    let onClose: () -> Void

    private func duration(_ t: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = t >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
        f.zeroFormattingBehavior = .pad
        return f.string(from: t) ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 30)).foregroundStyle(color).symbolRenderingMode(.hierarchical)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.finished ? finishedTitle : job.title).font(.headline).lineLimit(1)
                    Text(job.finished ? resultText : (job.currentItem.isEmpty ? L("Preparing…") : job.currentItem))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            ProgressView(value: job.finished && job.report?.ok == true ? 1 : job.fraction)
                .progressViewStyle(.linear)
                .tint(job.isPaused ? .orange : nil)
            HStack {
                Text("\(formatSize(job.done)) / \(formatSize(job.total))")
                Spacer()
                if !job.finished {
                    if job.speed > 0 { Text("\(formatSize(Int64(job.speed)))/s") }
                    if let r = job.remaining { Text(String(format: L("%@ left"), duration(r))) }
                } else {
                    Text(String(format: L("Elapsed %@"), duration(Date().timeIntervalSince(job.startDate))))
                }
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()

            if let report = job.report, !(report.errors.isEmpty && report.warnings.isEmpty) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array((report.errors + report.warnings).enumerated()), id: \.offset) { _, m in
                            Text(m).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 120)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.07)))
            }

            HStack {
                Spacer()
                if !job.finished {
                    Button(job.isPaused ? L("Resume") : L("Pause")) { job.togglePause() }
                    Button(L("Cancel"), role: .cancel) { onClose() }.keyboardShortcut(.cancelAction)
                } else {
                    Button(L("Close")) { onClose() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 440)
        .sheet(item: $job.passwordRequest) { req in
            PasswordSheet(itemName: req.itemName, wrongBefore: req.wrongBefore) { job.answerPassword($0, save: $1) }
        }
        .sheet(item: $job.overwriteRequest) { req in
            OverwriteSheet(entry: req.entry, existing: req.existing) { job.answerOverwrite($0) }
        }
    }

    private var icon: String {
        if job.finished { return job.report?.ok == true ? "checkmark.circle.fill" : (job.report?.cancelled == true ? "xmark.circle.fill" : "exclamationmark.triangle.fill") }
        switch job.kind {
        case .extract: return "arrow.up.bin.fill"
        case .compress: return "archivebox.fill"
        case .test: return "checkmark.shield.fill"
        case .modify: return "square.and.pencil"
        }
    }

    private var color: Color {
        if job.finished { return job.report?.ok == true ? .green : .orange }
        return .accentColor
    }

    private var finishedTitle: String {
        guard let r = job.report, r.ok else { return job.title }
        switch job.kind {
        case .extract: return L("Extraction complete")
        case .compress: return L("Compression complete")
        case .test: return L("Test complete")
        case .modify: return L("Archive updated")
        }
    }

    private var resultText: String {
        guard let r = job.report else { return "" }
        if r.cancelled { return L("Cancelled") }
        if !r.errors.isEmpty { return String(format: L("Finished with %d error(s)"), r.errors.count) }
        if job.kind == .test { return String(format: L("No errors found in %d file(s)"), r.processedFiles) }
        return L("Done")
    }
}

// MARK: - Password / overwrite

struct PasswordSheet: View {
    let itemName: String
    let wrongBefore: Bool
    /// The password (nil when cancelled) and whether to save it once it turns out to be right.
    let completion: (String?, Bool) -> Void
    @State private var password = ""
    @State private var show = false
    @State private var save = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.fill").font(.system(size: 32)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("This file is encrypted. Enter the password.")).font(.headline)
                    if !itemName.isEmpty { Text(itemName).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                    if wrongBefore { Text(L("The password is incorrect. Try again.")).foregroundStyle(.red).font(.callout) }
                }
            }
            Group {
                if show { TextField(L("Password"), text: $password) } else { SecureField(L("Password"), text: $password) }
            }
            .textFieldStyle(.roundedBorder)
            .onSubmit { if !password.isEmpty { completion(password, save) } }
            Toggle(L("Show password"), isOn: $show)
            Toggle(L("Save this password"), isOn: $save)
                .help(L("Saved passwords are tried automatically next time. Manage them in Settings."))
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { completion(nil, false) }.keyboardShortcut(.cancelAction)
                Button(L("OK")) { completion(password, save) }.keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

struct OverwriteSheet: View {
    let entry: ArchiveEntry
    let existing: URL
    let completion: (OverwriteDecision) -> Void
    @State private var applyAll = false

    private var existingInfo: String {
        let a = try? FileManager.default.attributesOfItem(atPath: existing.path)
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
        let date = (a?[.modificationDate] as? Date).map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? ""
        return "\(formatSize(size))  \(date)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(format: L("\"%@\" already exists."), existing.lastPathComponent)).font(.headline)
            Text(existing.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            GroupBox {
                Grid(alignment: .leading, verticalSpacing: 6) {
                    GridRow {
                        Text(L("Existing file:")).foregroundStyle(.secondary)
                        Text(existingInfo)
                    }
                    GridRow {
                        Text(L("File in archive:")).foregroundStyle(.secondary)
                        Text("\(formatSize(entry.size))  \(entry.modified.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? "")")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle(L("Do this for all remaining files"), isOn: $applyAll)
            HStack {
                Button(L("Cancel"), role: .cancel) { completion(.cancel) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L("Rename")) { completion(applyAll ? .renameAll : .rename) }
                Button(L("Skip")) { completion(applyAll ? .skipAll : .skip) }
                Button(L("Overwrite")) { completion(applyAll ? .overwriteAll : .overwrite) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

// MARK: - New archive

struct NewArchiveSheet: View {
    @EnvironmentObject var model: ArchiveViewModel
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    let sources: [URL]

    @State private var files: [URL] = []
    @State private var name = ""
    @State private var folder: URL = FileManager.default.homeDirectoryForCurrentUser
    @State private var format: OutputFormat = .zip
    @State private var level = 6.0
    @State private var password = ""
    @State private var confirm = ""
    @State private var showPassword = false
    @State private var encryption = "aes256"
    @State private var encryptNames = false
    @State private var solid = true
    @State private var split = 0
    @State private var customSplitMB = 100.0
    @State private var openAfter = true

    private let splitChoices: [(String, Int64)] = [
        (L("No split"), 0), ("10 MB", 10 << 20), ("100 MB", 100 << 20), ("700 MB (CD)", 700 << 20),
        ("4,000 MB (FAT32)", 4000 << 20), ("4.7 GB (DVD)", 4_700_000_000), (L("Custom…"), -1),
    ]

    private var outputURL: URL {
        let base = name.isEmpty ? "Archive" : name
        return folder.appendingPathComponent(base + "." + format.fileExtension)
    }

    private var splitBytes: Int64 {
        let v = splitChoices[split].1
        return v < 0 ? Int64(customSplitMB * 1_048_576) : v
    }

    private var problem: String? {
        if files.isEmpty { return L("Add files to compress.") }
        if format.holdsSingleFile && (files.count != 1 || (try? files[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) {
            return L(format == .xz ? "XZ holds a single file. Choose TXZ for folders or several files."
                     : format == .bz2 ? "BZ2 holds a single file. Choose TBZ for folders or several files."
                     : "GZ holds a single file. Choose TGZ for folders or several files.")
        }
        if !password.isEmpty && password != confirm { return L("The passwords do not match.") }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("New Archive")).font(.title2.weight(.semibold))
            Form {
                Section {
                    HStack {
                        TextField(L("Archive name"), text: $name)
                        Text("." + format.fileExtension).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(folder.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Change…")) {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true
                            p.canChooseFiles = false
                            p.canCreateDirectories = true
                            p.directoryURL = folder
                            if p.runModal() == .OK, let u = p.url { folder = u }
                        }
                    }
                    Picker(L("Format"), selection: $format) {
                        ForEach(OutputFormat.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    VStack(alignment: .leading) {
                        Slider(value: $level, in: 0...9, step: 1) { Text(L("Level")) }
                        HStack {
                            Text(L("Store")); Spacer(); Text(L("Fast")); Spacer(); Text(L("Normal")); Spacer(); Text(L("Best"))
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                    if format.supportsSplit {
                        Picker(L("Split"), selection: $split) {
                            ForEach(splitChoices.indices, id: \.self) { Text(splitChoices[$0].0).tag($0) }
                        }
                        if splitChoices[split].1 < 0 {
                            HStack {
                                TextField("MB", value: $customSplitMB, format: .number).frame(width: 90)
                                Text("MB")
                            }
                        }
                    }
                }
                if format.supportsPassword {
                    Section(L("Encryption")) {
                        Group {
                            if showPassword {
                                TextField(L("Password"), text: $password)
                            } else {
                                SecureField(L("Password"), text: $password)
                                SecureField(L("Confirm password"), text: $confirm)
                            }
                        }
                        Toggle(L("Show password"), isOn: $showPassword)
                            .onChange(of: showPassword) { on in if on { confirm = password } }
                        .onChange(of: password) { p in if showPassword { confirm = p } }
                        if format == .zip {
                            Picker(L("Method"), selection: $encryption) {
                                Text("AES-256").tag("aes256")
                                Text("AES-128").tag("aes128")
                                Text(L("ZipCrypto (compatible, weak)")).tag("zipcrypto")
                            }
                            .disabled(password.isEmpty)
                        } else {
                            Toggle(L("Encrypt file names"), isOn: $encryptNames)
                                .disabled(password.isEmpty)
                        }
                    }
                }
                Section {
                    if format == .sevenZip {
                        Toggle(L("Solid archive"), isOn: $solid)
                            .help(L("Compress all files as one stream for a better ratio"))
                    }
                    Toggle(L("Show the archive in Finder when done"), isOn: $openAfter)
                    DisclosureGroup(String(format: L("%d item(s) to compress"), files.count)) {
                        ForEach(files, id: \.self) { u in
                            HStack {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 16, height: 16)
                                Text(u.lastPathComponent)
                                Spacer()
                                Button { files.removeAll { $0 == u } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                            }
                        }
                        Button(L("Add Files…")) {
                            let p = NSOpenPanel()
                            p.allowsMultipleSelection = true
                            p.canChooseDirectories = true
                            if p.runModal() == .OK { files += p.urls.filter { !files.contains($0) } }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if let p = problem { Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout) }
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Compress")) { start() }.keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 520, height: 620)
        .onAppear {
            files = sources
            format = OutputFormat(rawValue: settings.defaultFormat) ?? .zip
            level = Double(settings.defaultLevel)
            encryption = settings.zipEncryption
            if let first = sources.first {
                folder = first.deletingLastPathComponent()
                name = sources.count == 1 ? first.deletingPathExtension().lastPathComponent : folder.lastPathComponent
            }
        }
    }

    private func start() {
        var o = CompressOptions()
        o.format = format
        o.level = Int(level)
        o.password = password.isEmpty ? nil : password
        o.encryption = encryption == "zipcrypto" ? .zipCrypto : (encryption == "aes128" ? .aes128 : .aes256)
        o.encryptHeaders = format == .sevenZip && encryptNames
        o.skipSystemFiles = settings.skipSystemFiles
        o.solid = format != .sevenZip || solid
        o.splitSize = format.supportsSplit ? splitBytes : 0
        settings.defaultFormat = format.rawValue
        settings.defaultLevel = Int(level)
        settings.zipEncryption = encryption
        var out = outputURL
        if FileManager.default.fileExists(atPath: out.path) {
            let a = NSAlert()
            a.messageText = String(format: L("\"%@\" already exists. Replace it?"), out.lastPathComponent)
            a.addButton(withTitle: L("Replace"))
            a.addButton(withTitle: L("Keep Both"))
            a.addButton(withTitle: L("Cancel"))
            switch a.runModal() {
            case .alertFirstButtonReturn: break
            case .alertSecondButtonReturn: out = PathSafety.uniqueURL(out)
            default: return
            }
        }
        let urls = files
        dismiss()
        DispatchQueue.main.async { model.compress(urls, to: out, options: o, openAfter: openAfter) }
    }
}

// MARK: - Extract options

struct ExtractSheet: View {
    @EnvironmentObject var model: ArchiveViewModel
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var destination = FileManager.default.homeDirectoryForCurrentUser
    @State private var folderMode: FolderMode = .smart
    @State private var overwrite: OverwritePolicy = .ask
    @State private var onlySelection = true
    @State private var openAfter = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Extract")).font(.title2.weight(.semibold))
            Form {
                Section(L("Destination")) {
                    HStack {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: destination.path)).resizable().frame(width: 18, height: 18)
                        Text(destination.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(L("Choose…")) {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true
                            p.canChooseFiles = false
                            p.canCreateDirectories = true
                            p.directoryURL = destination
                            if p.runModal() == .OK, let u = p.url { destination = u }
                        }
                    }
                    HStack {
                        Button(L("Archive's folder")) { if let a = model.archive { destination = a.url.deletingLastPathComponent() } }
                        Button(L("Desktop")) { destination = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0] }
                        Button(L("Downloads")) { destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0] }
                    }
                    .buttonStyle(.link)
                    Picker(L("Folder"), selection: $folderMode) {
                        ForEach(FolderMode.allCases) { Text($0.title).tag($0) }
                    }
                }
                Section(L("Options")) {
                    Picker(L("When a file exists"), selection: $overwrite) {
                        Text(L("Ask")).tag(OverwritePolicy.ask)
                        Text(L("Overwrite")).tag(OverwritePolicy.overwrite)
                        Text(L("Skip")).tag(OverwritePolicy.skip)
                        Text(L("Rename automatically")).tag(OverwritePolicy.rename)
                        Text(L("Overwrite if newer")).tag(OverwritePolicy.overwriteIfNewer)
                    }
                    if !model.selection.isEmpty {
                        Toggle(String(format: L("Only the %d selected item(s)"), model.selection.count), isOn: $onlySelection)
                    }
                    Toggle(L("Show the files in Finder when done"), isOn: $openAfter)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Extract")) {
                    settings.folderMode = folderMode
                    settings.overwritePolicyRaw = overwrite.rawValue
                    settings.openFolderAfterExtract = openAfter
                    let dest = destination, mode = folderMode, ow = overwrite, sel = onlySelection && !model.selection.isEmpty, open = openAfter
                    dismiss()
                    DispatchQueue.main.async {
                        model.performExtract(to: dest, smartFolder: mode == .smart, alwaysNewFolder: mode == .always,
                                             onlySelection: sel, overwrite: ow, openAfter: open)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 470)
        .onAppear {
            destination = model.archive?.url.deletingLastPathComponent() ?? destination
            folderMode = settings.folderMode
            overwrite = settings.overwritePolicy
            openAfter = settings.openFolderAfterExtract
        }
    }
}

// MARK: - Info

struct InfoSheet: View {
    @EnvironmentObject var model: ArchiveViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let a = model.archive, let root = model.root {
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: a.url.path)).resizable().frame(width: 48, height: 48)
                    VStack(alignment: .leading) {
                        Text(a.url.lastPathComponent).font(.headline)
                        Text(a.url.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    row(L("Format"), a.formatName)
                    row(L("Files"), "\(root.fileCount)")
                    row(L("Original size"), formatSize(root.totalSize))
                    row(L("Archive size"), formatSize(a.archiveFileSize))
                    row(L("Ratio"), root.totalSize > 0 ? String(format: "%.1f%%", Double(a.archiveFileSize) / Double(root.totalSize) * 100) : "-")
                    row(L("Solid"), a.isSolid ? L("Yes") : L("No"))
                    row(L("Encrypted"), a.isEncrypted ? L("Yes") : L("No"))
                    row(L("Volumes"), "\(a.volumes.count)")
                    row(L("Name encoding"), a.codePage == 0 ? "Unicode" : (CodePage.all.first { $0.id == a.codePage }?.label ?? "CP\(a.codePage)"))
                }
                if let c = a.comment, !c.isEmpty {
                    Text(L("Comment")).font(.headline)
                    ScrollView { Text(c).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(height: 90)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                }
            }
            HStack { Spacer(); Button(L("Close")) { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled)
        }
    }
}
