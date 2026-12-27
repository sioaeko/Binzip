// SPDX-License-Identifier: MIT
// Binzip for macOS - user preferences.

import AppKit
import BinzipEngine
import Foundation
import SwiftUI

enum FolderMode: Int, CaseIterable, Identifiable {
    case smart, always, never
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .smart: return L("Smart (new folder only when needed)")
        case .always: return L("Always create a folder named after the archive")
        case .never: return L("Extract directly into the destination")
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    @Published var defaultCodePage: Int { didSet { d.set(defaultCodePage, forKey: "codePage") } }
    @Published var folderMode: FolderMode { didSet { d.set(folderMode.rawValue, forKey: "folderMode") } }
    @Published var openFolderAfterExtract: Bool { didSet { d.set(openFolderAfterExtract, forKey: "openFolderAfterExtract") } }
    @Published var closeProgressWhenDone: Bool { didSet { d.set(closeProgressWhenDone, forKey: "closeProgress") } }
    @Published var overwritePolicyRaw: Int { didSet { d.set(overwritePolicyRaw, forKey: "overwrite") } }
    @Published var defaultFormat: String { didSet { d.set(defaultFormat, forKey: "format") } }
    @Published var defaultLevel: Int { didSet { d.set(defaultLevel, forKey: "level") } }
    @Published var zipEncryption: String { didSet { d.set(zipEncryption, forKey: "zipEncryption") } }
    @Published var recent: [String] { didSet { d.set(recent, forKey: "recent") } }
    /// Leave out .DS_Store, __MACOSX, Thumbs.db and similar files when compressing and extracting.
    @Published var skipSystemFiles: Bool { didSet { d.set(skipSystemFiles, forKey: "skipSystemFiles") } }
    /// Try the saved passwords (SavedPasswords) before asking for one.
    @Published var trySavedPasswords: Bool { didSet { d.set(trySavedPasswords, forKey: "trySavedPasswords") } }
    /// 0 follows the system, 1 light, 2 dark.
    @Published var appearance: Int { didSet { d.set(appearance, forKey: "appearance"); applyAppearance() } }
    /// "" follows the system, otherwise "en" or "ko" (takes effect at the next launch).
    @Published var language: String {
        didSet {
            d.set(language, forKey: "language")
            if language.isEmpty { d.removeObject(forKey: "AppleLanguages") } else { d.set([language], forKey: "AppleLanguages") }
        }
    }

    var overwritePolicy: OverwritePolicy { OverwritePolicy(rawValue: overwritePolicyRaw) ?? .ask }

    private init() {
        defaultCodePage = d.integer(forKey: "codePage")
        folderMode = FolderMode(rawValue: d.integer(forKey: "folderMode")) ?? .smart
        openFolderAfterExtract = d.object(forKey: "openFolderAfterExtract") as? Bool ?? true
        closeProgressWhenDone = d.object(forKey: "closeProgress") as? Bool ?? true
        overwritePolicyRaw = d.integer(forKey: "overwrite")
        defaultFormat = d.string(forKey: "format") ?? "zip"
        defaultLevel = d.object(forKey: "level") as? Int ?? 6
        zipEncryption = d.string(forKey: "zipEncryption") ?? "aes256"
        recent = d.stringArray(forKey: "recent") ?? []
        skipSystemFiles = d.object(forKey: "skipSystemFiles") as? Bool ?? true
        trySavedPasswords = d.object(forKey: "trySavedPasswords") as? Bool ?? true
        appearance = d.integer(forKey: "appearance")
        language = d.string(forKey: "language") ?? ""
    }

    func applyAppearance() {
        NSApp.appearance = appearance == 1 ? NSAppearance(named: .aqua) : appearance == 2 ? NSAppearance(named: .darkAqua) : nil
    }

    func clearRecent() { recent = [] }

    func addRecent(_ url: URL) {
        var r = recent.filter { $0 != url.path }
        r.insert(url.path, at: 0)
        recent = Array(r.prefix(10))
    }

    var recentURLs: [URL] {
        recent.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}
