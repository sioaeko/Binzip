// SPDX-License-Identifier: MIT
// Binzip for macOS - preferences window.

import AppKit
import BinzipEngine
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label(L("General"), systemImage: "gearshape") }
            CompressionSettings().tabItem { Label(L("Compression"), systemImage: "archivebox") }
            PasswordSettings().tabItem { Label(L("Passwords"), systemImage: "key") }
            IntegrationSettings().tabItem { Label(L("Finder"), systemImage: "macwindow.on.rectangle") }
        }
        .frame(width: 560, height: 460)
    }
}

struct GeneralSettings: View {
    @EnvironmentObject var settings: AppSettings
    @State private var startLanguage = AppSettings.shared.language

    var body: some View {
        Form {
            Picker(L("Extract into"), selection: $settings.folderMode) {
                ForEach(FolderMode.allCases) { Text($0.title).tag($0) }
            }
            Picker(L("When a file exists"), selection: $settings.overwritePolicyRaw) {
                Text(L("Ask")).tag(OverwritePolicy.ask.rawValue)
                Text(L("Overwrite")).tag(OverwritePolicy.overwrite.rawValue)
                Text(L("Skip")).tag(OverwritePolicy.skip.rawValue)
                Text(L("Rename automatically")).tag(OverwritePolicy.rename.rawValue)
                Text(L("Overwrite if newer")).tag(OverwritePolicy.overwriteIfNewer.rawValue)
            }
            Toggle(L("Show extracted files in Finder"), isOn: $settings.openFolderAfterExtract)
            Toggle(L("Close the progress window when finished"), isOn: $settings.closeProgressWhenDone)
            Toggle(L("Ignore system files (.DS_Store, __MACOSX, Thumbs.db)"), isOn: $settings.skipSystemFiles)
            Picker(L("Default code page for old archives"), selection: $settings.defaultCodePage) {
                ForEach(CodePage.all, id: \.id) { Text(L($0.label)).tag($0.id) }
            }
            Section(L("Appearance")) {
                Picker(L("Theme"), selection: $settings.appearance) {
                    Text(L("Use system setting")).tag(0)
                    Text(L("Light")).tag(1)
                    Text(L("Dark")).tag(2)
                }
                Picker(L("Language"), selection: $settings.language) {
                    Text(L("Use system setting")).tag("")
                    Text("English").tag("en")
                    Text("한국어").tag("ko")
                }
                if settings.language != startLanguage {
                    Text(L("Restart Binzip to apply the language.")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct CompressionSettings: View {
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        Form {
            Picker(L("Default format"), selection: $settings.defaultFormat) {
                ForEach(OutputFormat.allCases, id: \.self) { Text($0.displayName).tag($0.rawValue) }
            }
            Stepper(String(format: L("Default level: %d"), settings.defaultLevel), value: $settings.defaultLevel, in: 0...9)
            Picker(L("ZIP encryption"), selection: $settings.zipEncryption) {
                Text("AES-256").tag("aes256")
                Text("AES-128").tag("aes128")
                Text("ZipCrypto").tag("zipcrypto")
            }
        }
        .formStyle(.grouped)
    }
}

/// The password manager: saved passwords are tried before Binzip asks for one.
struct PasswordSettings: View {
    @EnvironmentObject var settings: AppSettings
    @State private var passwords: [String] = []
    @State private var newPassword = ""
    @State private var show = false
    @State private var confirmRemoveAll = false

    var body: some View {
        Form {
            Section {
                Toggle(L("Try saved passwords automatically"), isOn: $settings.trySavedPasswords)
                Text(L("When an archive is encrypted, Binzip tries these passwords before asking. They are kept in your login keychain."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    SecureField(L("New password"), text: $newPassword).onSubmit(add)
                    Button(L("Add"), action: add).disabled(newPassword.isEmpty)
                }
                if passwords.isEmpty {
                    Text(L("No saved passwords.")).foregroundStyle(.secondary)
                }
                ForEach(passwords, id: \.self) { pw in
                    HStack {
                        Text(show ? pw : String(repeating: "•", count: min(12, max(6, pw.count))))
                            .font(.system(.body, design: .monospaced)).lineLimit(1)
                        Spacer()
                        Button { SavedPasswords.remove(pw); reload() } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help(L("Remove"))
                    }
                }
                HStack {
                    Toggle(L("Show passwords"), isOn: $show)
                    Spacer()
                    Button(L("Remove All")) { confirmRemoveAll = true }.disabled(passwords.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .confirmationDialog(L("Remove every saved password?"), isPresented: $confirmRemoveAll) {
            Button(L("Remove All"), role: .destructive) { SavedPasswords.clear(); reload() }
        }
    }

    private func add() {
        guard !newPassword.isEmpty else { return }
        SavedPasswords.add(newPassword)
        newPassword = ""
        reload()
    }

    private func reload() { passwords = SavedPasswords.all }
}

struct IntegrationSettings: View {
    @State private var status = ""

    private let types: [String] = ["public.zip-archive", "org.7-zip.7-zip-archive", "public.tar-archive", "org.gnu.gnu-zip-archive",
                                   "public.bzip2-archive", "org.tukaani.xz-archive", "io.github.binzip.alz", "io.github.binzip.egg"]

    var body: some View {
        Form {
            Section(L("Default app")) {
                Text(L("Open ZIP, 7Z, ALZ, EGG, TAR and other archives with Binzip when you double-click them."))
                    .foregroundStyle(.secondary)
                Button(L("Make Binzip the default archive app")) { makeDefault() }
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            Section(L("Finder context menu")) {
                Text(L("Binzip adds \"Extract Here (Binzip)\", \"Extract to Folder (Binzip)\", \"Extract to… (Binzip)\", \"Compress to ZIP (Binzip)\" and \"Compress to 7Z (Binzip)\" to Finder's Quick Actions / Services menu. Enable them in System Settings › Keyboard › Keyboard Shortcuts › Services."))
                    .foregroundStyle(.secondary)
                Button(L("Open Keyboard Shortcuts Settings")) {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func makeDefault() {
        let app = Bundle.main.bundleURL
        var done = 0
        let group = DispatchGroup()
        for id in types {
            guard let t = UTType(id) else { continue }
            group.enter()
            NSWorkspace.shared.setDefaultApplication(at: app, toOpen: t) { error in
                if error == nil { done += 1 }
                group.leave()
            }
        }
        group.notify(queue: .main) { status = String(format: L("Binzip now opens %d archive types."), done) }
    }
}
