// SPDX-License-Identifier: MIT
// BinzipShared - settings stored as JSON in the user's config folder, and one-shot jobs
// (smart extract, compress to ZIP) used by shell integration on Linux and Windows.

import BinzipEngine
import Foundation

public struct SharedSettings: Codable {
    public var folderMode = 0            // 0 smart, 1 always new folder, 2 extract directly
    public var overwrite = 0             // OverwritePolicy raw value
    public var openFolderAfterExtract = true
    public var closeProgressWhenDone = true
    public var skipSystemFiles = true      // .DS_Store, __MACOSX, Thumbs.db... (SystemFiles)
    public var trySavedPasswords = true    // SavedPasswords before asking
    public var defaultFormat = "zip"
    public var defaultLevel = 6
    public var zipEncryption = "aes256"
    public var codePage = 0
    public var theme = 0                 // 0 system, 1 light, 2 dark
    public var language = ""             // "" system, "en", "ko"
    public var recent: [String] = []

    public init() {}

    /// Keys missing from an older settings file keep their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) .flatMap { $0 } ?? fallback }
        folderMode = v(.folderMode, folderMode)
        overwrite = v(.overwrite, overwrite)
        openFolderAfterExtract = v(.openFolderAfterExtract, openFolderAfterExtract)
        closeProgressWhenDone = v(.closeProgressWhenDone, closeProgressWhenDone)
        skipSystemFiles = v(.skipSystemFiles, skipSystemFiles)
        trySavedPasswords = v(.trySavedPasswords, trySavedPasswords)
        defaultFormat = v(.defaultFormat, defaultFormat)
        defaultLevel = v(.defaultLevel, defaultLevel)
        zipEncryption = v(.zipEncryption, zipEncryption)
        codePage = v(.codePage, codePage)
        theme = v(.theme, theme)
        language = v(.language, language)
        recent = v(.recent, recent)
    }

    public mutating func clearRecent() {
        recent = []
        save()
    }

    public static var fileURL: URL {
        #if os(Windows)
        let base = ProcessInfo.processInfo.environment["APPDATA"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("AppData/Roaming")
        #else
        let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        #endif
        return base.appendingPathComponent("Binzip/settings.json")
    }

    public static func load() -> SharedSettings {
        guard let d = try? Data(contentsOf: fileURL), let s = try? JSONDecoder().decode(SharedSettings.self, from: d) else {
            return SharedSettings()
        }
        return s
    }

    public func save() {
        try? FileManager.default.createDirectory(at: SharedSettings.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: SharedSettings.fileURL) }
    }

    public mutating func addRecent(_ url: URL) {
        recent.removeAll { $0 == url.path }
        recent.insert(url.path, at: 0)
        recent = Array(recent.prefix(10))
        save()
    }

    public var overwritePolicy: OverwritePolicy { OverwritePolicy(rawValue: overwrite) ?? .ask }

    public var outputFormat: OutputFormat { OutputFormat(rawValue: defaultFormat) ?? .zip }

    public var encryption: ZipWriteOptions.Encryption {
        zipEncryption == "zipcrypto" ? .zipCrypto : (zipEncryption == "aes128" ? .aes128 : .aes256)
    }
}

public enum ExtractMode {
    case here, smart, folder, to(URL)
}

public enum OneShot {
    /// Opens and extracts one archive (used by "Extract here" style shell commands).
    public static func extract(_ url: URL, mode: ExtractMode, settings: SharedSettings, callbacks: JobCallbacks) -> JobReport {
        do {
            let archive = try Archive.open(url, codePage: settings.codePage, savedPasswords: callbacks.savedPasswords,
                                           passwordProvider: callbacks.askPassword)
            let base = archive.url.deletingLastPathComponent()
            let dest: URL
            switch mode {
            case .here: dest = base
            case .smart: dest = PathSafety.smartDestination(archive: archive.url, entries: archive.entries, base: base)
            case .folder: dest = PathSafety.folderNamedAfter(archive: archive.url, base: base)
            case .to(let u): dest = u
            }
            var o = ExtractOptions(destination: dest)
            o.overwrite = settings.overwritePolicy
            o.skipSystemFiles = settings.skipSystemFiles
            return Extractor.extract(archive, options: o, callbacks: callbacks)
        } catch {
            var r = JobReport()
            r.errors.append("\(url.lastPathComponent): \(error)")
            return r
        }
    }

    /// Output name used by "Compress to ZIP": next to the first item, never overwriting.
    public static func defaultArchiveURL(for sources: [URL], format: OutputFormat) -> URL {
        let first = sources[0]
        let dir = first.deletingLastPathComponent()
        let base = sources.count == 1 ? first.deletingPathExtension().lastPathComponent : dir.lastPathComponent
        return PathSafety.uniqueURL(dir.appendingPathComponent(base + "." + format.fileExtension))
    }
}
