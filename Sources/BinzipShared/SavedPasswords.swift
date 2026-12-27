// SPDX-License-Identifier: MIT
// BinzipShared - the password manager for the Linux app: passwords the user chose to keep,
// tried before Binzip asks for one. Stored next to settings.json in passwords.json, which only
// the user can read (mode 0600).

import Foundation

public enum SavedPasswords {
    private static let limit = 50

    public static var fileURL: URL { SharedSettings.fileURL.deletingLastPathComponent().appendingPathComponent("passwords.json") }

    /// Saved passwords, most recently used first.
    public static var all: [String] {
        guard let d = try? Data(contentsOf: fileURL), let list = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return list
    }

    /// What jobs try before asking: the saved passwords, unless the user turned that off.
    public static var forJobs: [String] { SharedSettings.load().trySavedPasswords ? all : [] }

    /// Keeps `password` (moved to the front if it was saved already).
    public static func add(_ password: String) {
        guard !password.isEmpty else { return }
        var list = all.filter { $0 != password }
        list.insert(password, at: 0)
        write(Array(list.prefix(limit)))
    }

    public static func remove(_ password: String) { write(all.filter { $0 != password }) }

    public static func clear() { write([]) }

    private static func write(_ list: [String]) {
        let fm = FileManager.default
        if list.isEmpty {
            try? fm.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Create it private before writing the contents.
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        if let h = try? FileHandle(forWritingTo: fileURL) {
            try? h.truncate(atOffset: 0)
            try? h.write(contentsOf: data)
            try? h.close()
        }
    }
}
