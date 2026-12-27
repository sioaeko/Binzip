// SPDX-License-Identifier: MIT
// BinzipEngine - creating and modifying archives.

import Foundation
#if os(Windows)
import WinSDK
#endif

public enum OutputFormat: String, CaseIterable, Sendable {
    case zip
    case sevenZip = "7z"
    case tar, tgz, tbz, txz, gz, bz2, xz

    public var fileExtension: String {
        switch self {
        case .zip: return "zip"
        case .sevenZip: return "7z"
        case .tar: return "tar"
        case .tgz: return "tar.gz"
        case .tbz: return "tar.bz2"
        case .txz: return "tar.xz"
        case .gz: return "gz"
        case .bz2: return "bz2"
        case .xz: return "xz"
        }
    }

    public var displayName: String {
        switch self {
        case .zip: return "ZIP"
        case .sevenZip: return "7Z"
        case .tar: return "TAR"
        case .tgz: return "TGZ (tar.gz)"
        case .tbz: return "TBZ (tar.bz2)"
        case .txz: return "TXZ (tar.xz)"
        case .gz: return "GZ"
        case .bz2: return "BZ2"
        case .xz: return "XZ"
        }
    }

    public var supportsPassword: Bool { self == .zip || self == .sevenZip }
    public var supportsSplit: Bool { !holdsSingleFile }
    public var holdsSingleFile: Bool { self == .gz || self == .bz2 || self == .xz }

    public static func forURL(_ url: URL) -> OutputFormat? {
        let n = url.lastPathComponent.lowercased()
        if n.hasSuffix(".tar.gz") || n.hasSuffix(".tgz") { return .tgz }
        if n.hasSuffix(".tar.xz") || n.hasSuffix(".txz") { return .txz }
        if n.hasSuffix(".tar.bz2") || n.hasSuffix(".tbz") || n.hasSuffix(".tbz2") { return .tbz }
        if n.hasSuffix(".tar") { return .tar }
        if n.hasSuffix(".gz") { return .gz }
        if n.hasSuffix(".xz") { return .xz }
        if n.hasSuffix(".bz2") { return .bz2 }
        if n.hasSuffix(".7z") { return .sevenZip }
        if n.hasSuffix(".zip") || n.hasSuffix(".jar") || n.hasSuffix(".epub") { return .zip }
        return nil
    }

    /// Parses a format name as typed by users ("7z", "tar.xz", "txz" ...).
    public init?(name: String) {
        let n = name.lowercased()
        switch n {
        case "tar.gz": self = .tgz
        case "tar.xz": self = .txz
        case "tar.bz2", "tbz2": self = .tbz
        case "sevenzip": self = .sevenZip
        default: self.init(rawValue: n)
        }
    }
}

public struct CompressOptions {
    public var format: OutputFormat = .zip
    public var level = 6
    public var password: String?
    public var encryption: ZipWriteOptions.Encryption = .aes256
    public var splitSize: Int64 = 0
    public var comment: String?
    public var followSymlinks = false
    /// 7z: one compressed stream for all files (better ratio) instead of one per file.
    public var solid = true
    /// 7z: also encrypt the file list when a password is set.
    public var encryptHeaders = false
    /// Leave out .DS_Store, Thumbs.db, "._" files and other system metadata (see SystemFiles).
    public var skipSystemFiles = false
    public init() {}
}

/// A file or folder on disk and its path inside the archive.
public struct SourceItem: Sendable {
    public var url: URL
    public var archivePath: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var size: Int64
    public var modified: Date
    public var permissions: UInt16
}

public enum Compressor {
    /// Expands files and folders (folder names are kept: /a/b -> "b/..."). Archive paths are
    /// Unicode NFC, so names from macOS (which stores Hangul decomposed) read correctly elsewhere.
    /// `skipSystemFiles` leaves out system metadata found inside folders; items the user chose
    /// themselves are always kept.
    public static func expand(_ urls: [URL], into base: String = "", followSymlinks: Bool = false,
                              excluding: Set<String> = [], skipSystemFiles: Bool = false) -> [SourceItem] {
        let fm = FileManager.default
        var out: [SourceItem] = []
        func item(_ url: URL, _ path: String) -> SourceItem? {
            guard let a = try? fm.attributesOfItem(atPath: url.path) else { return nil }
            let type = a[.type] as? FileAttributeType
            let isLink = type == .typeSymbolicLink
            var isDir = type == .typeDirectory
            if isLink && followSymlinks {
                var d: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &d) { isDir = d.boolValue }
            }
            return SourceItem(url: url, archivePath: path.precomposedStringWithCanonicalMapping, isDirectory: isDir,
                              isSymlink: isLink && !followSymlinks,
                              size: (a[.size] as? NSNumber)?.int64Value ?? 0,
                              modified: a[.modificationDate] as? Date ?? Date(),
                              permissions: (a[.posixPermissions] as? NSNumber)?.uint16Value ?? (isDir ? 0o755 : 0o644))
        }
        for root in urls {
            let rootPath = base.isEmpty ? root.lastPathComponent : base + "/" + root.lastPathComponent
            guard let r = item(root, rootPath), !excluding.contains(root.standardizedFileURL.path) else { continue }
            out.append(r)
            guard r.isDirectory && !r.isSymlink else { continue }
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                         options: followSymlinks ? [] : []) else { continue }
            let rootComponents = root.standardizedFileURL.pathComponents.count
            // On Windows, swift-corelibs-foundation keeps hiding the contents of every later
            // folder once skipDescendants() has been called, so there the folders to leave
            // out are remembered and matched by path instead.
            var leftOut: [[String]] = []
            func leaveOut(_ components: [String]) {
                #if os(Windows)
                leftOut.append(components)
                #else
                en.skipDescendants()
                #endif
            }
            for case let u as URL in en {
                let std = u.standardizedFileURL
                if excluding.contains(std.path) { continue }
                let components = std.pathComponents
                if !leftOut.isEmpty && leftOut.contains(where: { components.count > $0.count && components.starts(with: $0) }) {
                    continue
                }
                if skipSystemFiles && SystemFiles.isSystemName(u.lastPathComponent) {
                    leaveOut(components)
                    continue
                }
                let rel = components.dropFirst(rootComponents).joined(separator: "/")
                if let it = item(u, rootPath + "/" + rel) {
                    out.append(it)
                    if it.isSymlink && it.isDirectory { leaveOut(components) }
                }
            }
        }
        return out
    }

    /// Creates a new archive at `url` from files on disk.
    public static func create(at url: URL, from sources: [URL], options: CompressOptions, callbacks: JobCallbacks) -> JobReport {
        var report = JobReport()
        let excluded: Set<String> = [url.standardizedFileURL.path]
        let items = expand(sources, followSymlinks: options.followSymlinks, excluding: excluded, skipSystemFiles: options.skipSystemFiles)
        if items.isEmpty {
            report.errors.append("Nothing to compress")
            return report
        }
        do {
            report.outputURLs = try write(items: items, existing: nil, to: url, options: options, callbacks: callbacks, report: &report)
        } catch is CancelledError {
            report.cancelled = true
        } catch {
            report.errors.append("\(error)")
        }
        return report
    }

    /// Writes `items` (and entries kept from `existing`) into a new archive.
    static func write(items: [SourceItem], existing: (Archive, [ArchiveEntry])?, to url: URL, options: CompressOptions,
                      callbacks: JobCallbacks, report: inout JobReport) throws -> [URL] {
        let total = items.reduce(Int64(0)) { $0 + ($1.isDirectory ? 0 : $1.size) }
            + (existing?.1.reduce(Int64(0)) { $0 + max(0, $1.size) } ?? 0)
        var done: Int64 = 0
        let progress: (String) -> (Int) throws -> Void = { name in
            { n in
                done += Int64(n)
                callbacks.progress(done, total, name)
                if callbacks.isCancelled() { throw CancelledError() }
                callbacks.waitIfPaused()
            }
        }

        switch options.format {
        case .zip:
            var zo = ZipWriteOptions()
            zo.level = options.level
            zo.password = options.password
            zo.encryption = options.encryption
            zo.splitSize = options.splitSize
            zo.comment = options.comment
            let w = try ZipWriter(url: url, options: zo)
            do {
                if let (archive, kept) = existing {
                    w.preservedComment = (archive.reader as? ZipReader)?.rawComment
                    for e in kept {
                        if callbacks.isCancelled() { throw CancelledError() }
                        try w.addExisting(e, from: archive, progress: progress(e.path))
                    }
                }
                try w.addSources(items, callbacks: callbacks, progress: progress)
                try w.finish()
            } catch {
                w.abort()
                throw error
            }
            return w.volumeURLs

        case .sevenZip:
            var so = SevenZipWriteOptions()
            so.level = options.level
            so.password = options.password
            so.solid = options.solid
            so.encryptHeaders = options.encryptHeaders
            so.splitSize = options.splitSize
            so.expectedSize = total
            let w = try SevenZipWriter(url: url, options: so)
            do {
                if let (archive, kept) = existing {
                    for e in kept {
                        if e.isDirectory {
                            try w.addDirectory(path: e.path, modified: e.modified ?? Date(), permissions: e.posixPermissions ?? 0o755)
                        } else if e.isSymlink {
                            let t = try String(decoding: archive.reader.openEntry(e, password: archive.password).readAll(limit: 4096), as: UTF8.self)
                            try w.addSymlink(path: e.path, target: e.linkTarget ?? t, modified: e.modified ?? Date())
                        } else {
                            try w.addStream(path: e.path, size: e.size, modified: e.modified ?? Date(), permissions: e.posixPermissions ?? 0o644,
                                            open: { try archive.reader.openEntry(e, password: archive.password) }, progress: progress(e.path))
                        }
                    }
                }
                for it in items {
                    if callbacks.isCancelled() { throw CancelledError() }
                    if it.isDirectory {
                        try w.addDirectory(path: it.archivePath, modified: it.modified, permissions: it.permissions)
                    } else if it.isSymlink {
                        let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: it.url.path)) ?? ""
                        try w.addSymlink(path: it.archivePath, target: target, modified: it.modified)
                    } else {
                        callbacks.progress(done, total, it.archivePath)
                        do {
                            try w.addFile(at: it.url, path: it.archivePath, progress: progress(it.archivePath))
                        } catch let e as ArchiveError where e.code == .io {
                            report.errors.append("\(it.url.path): \(e)")
                            callbacks.message("\(it.url.path): \(e)", true)
                        }
                    }
                }
                return try w.finish()
            } catch {
                w.abort()
                throw error
            }

        case .tar, .tgz, .tbz, .txz:
            let out = try VolumeWriter(url: url, splitSize: options.splitSize, naming: .numbered)
            do {
                var finishCompression: (() throws -> Void)?
                let sink: WriteStream
                switch options.format {
                case .tgz:
                    let gz = try GzipWriteStream(out, level: max(1, options.level))
                    finishCompression = gz.finish
                    sink = gz
                case .tbz:
                    let bz = try BZip2WriteStream(out, level: max(1, options.level))
                    finishCompression = bz.finish
                    sink = bz
                case .txz:
                    var lo = LZMAEncoderOptions(level: options.level)
                    lo.fit(inputSize: total + Int64(items.count + (existing?.1.count ?? 0)) * 1536 + 10240)
                    let xz = try XZWriteStream(out, options: lo)
                    finishCompression = xz.finish
                    sink = xz
                default:
                    sink = out
                }
                let tw = TarWriter(output: sink)
                if let (archive, kept) = existing {
                    for e in kept {
                        let content = (e.isDirectory || e.isSymlink) ? nil : try archive.reader.openEntry(e, password: archive.password)
                        try tw.add(path: e.path, size: max(0, e.size), mode: e.posixPermissions ?? (e.isDirectory ? 0o755 : 0o644),
                                   mtime: e.modified ?? Date(), isDirectory: e.isDirectory,
                                   symlinkTarget: e.isSymlink ? e.linkTarget : nil, content: content, progress: progress(e.path))
                    }
                }
                for it in items {
                    if callbacks.isCancelled() { throw CancelledError() }
                    let link = it.isSymlink ? (try? FileManager.default.destinationOfSymbolicLink(atPath: it.url.path)) : nil
                    let content: ReadStream? = (it.isDirectory || it.isSymlink) ? nil : try FileSource(url: it.url).stream(from: 0)
                    callbacks.progress(done, total, it.archivePath)
                    try tw.add(path: it.archivePath, size: it.size, mode: it.permissions, mtime: it.modified,
                               isDirectory: it.isDirectory, symlinkTarget: link, content: content, progress: progress(it.archivePath))
                }
                try tw.finish()
                try finishCompression?()
                return try out.finish()
            } catch {
                out.abort()
                throw error
            }

        case .gz, .bz2, .xz:
            let files = items.filter { !$0.isDirectory }
            guard files.count == 1, items.count == 1 else {
                let tarName = options.format == .gz ? "TGZ" : options.format == .bz2 ? "TBZ" : "TXZ"
                throw ArchiveError(.invalidArgument, "\(options.format.displayName) can hold only one file. Use \(tarName) for folders or several files.")
            }
            let it = files[0]
            let out = try VolumeWriter(url: url)
            do {
                if options.format == .bz2 {
                    let bz = try BZip2WriteStream(out, level: max(1, options.level))
                    try FileSource(url: it.url).stream(from: 0).copy(to: bz, progress: progress(it.archivePath))
                    try bz.finish()
                } else if options.format == .gz {
                    let gz = try GzipWriteStream(out, level: max(1, options.level), name: it.url.lastPathComponent, modified: it.modified)
                    try FileSource(url: it.url).stream(from: 0).copy(to: gz, progress: progress(it.archivePath))
                    try gz.finish()
                } else {
                    var lo = LZMAEncoderOptions(level: options.level)
                    lo.fit(inputSize: it.size)
                    let xz = try XZWriteStream(out, options: lo)
                    try FileSource(url: it.url).stream(from: 0).copy(to: xz, progress: progress(it.archivePath))
                    try xz.finish()
                }
                return try out.finish()
            } catch {
                out.abort()
                throw error
            }
        }
    }
}

public enum ArchiveEditor {
    /// Adds files (under `folder` inside the archive) and removes paths, by rewriting the archive.
    public static func modify(_ archive: Archive, adding sources: [URL], intoFolder folder: String = "", removing: [String] = [],
                              options: CompressOptions = CompressOptions(), callbacks: JobCallbacks) -> JobReport {
        var report = JobReport()
        guard archive.canModify else {
            report.errors.append("\(archive.formatName) archives cannot be modified")
            return report
        }
        var opts = options
        switch archive.formatName {
        case "ZIP": opts.format = .zip
        case "TAR": opts.format = .tar
        default: opts.format = .tgz
        }
        if opts.password == nil, opts.format == .zip { opts.password = archive.password }
        opts.splitSize = 0

        let items = Compressor.expand(sources, into: normalizeArchivePath(folder), followSymlinks: options.followSymlinks,
                                      excluding: [archive.url.standardizedFileURL.path], skipSystemFiles: options.skipSystemFiles)
        let replaced = Set(items.map { normalizeArchivePath($0.archivePath) })
        let removed = ArchivePathSet(removing.lazy.map(normalizeArchivePath))
        let kept = archive.entries.filter { e in
            !replaced.contains(e.path) && !removed.contains(e.path, includeExact: true)
        }

        // Encrypted entries must be readable before we start rewriting.
        if let encrypted = kept.first(where: \.isEncrypted), archive.password == nil {
            var attempt = 0
            var saved = callbacks.savedPasswords.makeIterator()
            func nextPassword() -> String? {
                if let s = saved.next() { return s }
                defer { attempt += 1 }
                return callbacks.askPassword(encrypted, attempt)
            }
            while let pw = nextPassword() {
                if (try? archive.reader.openEntry(encrypted, password: pw).readUpTo(1)) != nil {
                    archive.password = pw
                    if opts.password == nil { opts.password = pw }
                    break
                }
            }
            if archive.password == nil {
                report.cancelled = true
                return report
            }
        }

        let temp = archive.url.deletingLastPathComponent()
            .appendingPathComponent(".\(archive.url.lastPathComponent).binzip-\(UUID().uuidString.prefix(8))")
        do {
            _ = try Compressor.write(items: items, existing: (archive, kept), to: temp, options: opts, callbacks: callbacks, report: &report)
            guard report.ok else {
                try? FileManager.default.removeItem(at: temp)
                return report
            }
            if callbacks.isCancelled() { throw CancelledError() }
            #if os(Windows)
            // Foundation's replaceItemAt is unimplemented on Windows.
            let from = Array(temp.path.utf16) + [0]
            let to = Array(archive.url.path.utf16) + [0]
            let replaced = from.withUnsafeBufferPointer { source in
                to.withUnsafeBufferPointer { destination in
                    ReplaceFileW(destination.baseAddress, source.baseAddress, nil, 0, nil, nil)
                }
            }
            if !replaced { throw ArchiveError(.io, "cannot replace archive (Windows error \(GetLastError()))") }
            #else
            // Keep the archive's permissions (a private 0600 archive stays private).
            if let mode = (try? FileManager.default.attributesOfItem(atPath: archive.url.path))?[.posixPermissions] {
                try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temp.path)
            }
            #if canImport(Darwin)
            _ = try FileManager.default.replaceItemAt(archive.url, withItemAt: temp)
            #else
            // swift-corelibs-foundation's replaceItemAt can fail with "file doesn't exist" on
            // Linux; rename(2) replaces the archive atomically within the same folder.
            if rename(temp.path, archive.url.path) != 0 { throw ArchiveError(.io, "cannot replace archive (errno \(errno))") }
            #endif
            #endif
            report.outputURLs = [archive.url]
        } catch is CancelledError {
            try? FileManager.default.removeItem(at: temp)
            report.cancelled = true
        } catch {
            try? FileManager.default.removeItem(at: temp)
            report.errors.append("\(error)")
        }
        return report
    }
}
