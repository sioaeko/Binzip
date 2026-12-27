// SPDX-License-Identifier: MIT
// Binzip for macOS - the password manager: passwords the user chose to keep, tried before
// Binzip asks for one. Kept as one item in the login keychain.

import Foundation
import Security

enum SavedPasswords {
    private static let service = "io.github.binzip.Binzip.passwords"
    private static let account = "saved"
    private static let limit = 50

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// Saved passwords, most recently used first.
    static var all: [String] {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return list
    }

    /// What jobs try before asking: the saved passwords, unless the user turned that off
    /// (read from the defaults directly so worker threads can use it).
    static var forJobs: [String] { (UserDefaults.standard.object(forKey: "trySavedPasswords") as? Bool ?? true) ? all : [] }

    /// Keeps `password` (moved to the front if it was saved already).
    static func add(_ password: String) {
        guard !password.isEmpty else { return }
        var list = all.filter { $0 != password }
        list.insert(password, at: 0)
        write(Array(list.prefix(limit)))
    }

    static func remove(_ password: String) { write(all.filter { $0 != password }) }

    static func clear() { write([]) }

    private static func write(_ list: [String]) {
        guard !list.isEmpty, let data = try? JSONEncoder().encode(list) else {
            SecItemDelete(query as CFDictionary)
            return
        }
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "Binzip saved passwords"
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}
