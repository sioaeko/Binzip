// SPDX-License-Identifier: MIT
// BinzipEngine - long running jobs: extract, test, compress and modify, with progress,
// cancellation, password and overwrite prompts.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum OverwritePolicy: Int, Sendable, CaseIterable {
    case ask, overwrite, skip, rename, overwriteIfNewer
}

public enum OverwriteDecision: Sendable {
    case overwrite, skip, rename, overwriteAll, skipAll, renameAll, cancel
}

/// Callbacks for a job. All closures are called on the job's thread.
public struct JobCallbacks {
    public var progress: (_ done: Int64, _ total: Int64, _ currentItem: String) -> Void = { _, _, _ in }
    public var askPassword: (_ entry: ArchiveEntry?, _ attempt: Int) -> String? = { _, _ in nil }
    /// Passwords tried, in order, before `askPassword` is called (the user's saved passwords).
    /// They do not count as attempts.
    public var savedPasswords: [String] = []
    public var askOverwrite: (_ entry: ArchiveEntry, _ existing: URL) -> OverwriteDecision = { _, _ in .skip }
    public var message: (_ text: String, _ isError: Bool) -> Void = { _, _ in }
    public var isCancelled: () -> Bool = { false }
    public var waitIfPaused: () -> Void = {}

    public init() {}
}

public struct JobReport: Sendable {
    public var errors: [String] = []
    public var warnings: [String] = []
    public var cancelled = false
    public var outputURLs: [URL] = []
    public var processedFiles = 0
    public var ok: Bool { errors.isEmpty && !cancelled }
    public init() {}
}

struct CancelledError: Error {}

/// Buffered file writer.
final class FileWriteStream: WriteStream {
    private let handle: FileHandle
    private var buffer = Data()
    private let bufferLimit = 32 << 10
    init(url: URL) throws {
        #if os(Windows)
        do {
            try Data().write(to: url, options: .withoutOverwriting)
            do { handle = try FileHandle(forWritingTo: url) }
            catch {
                removeOutputFile(url)
                throw error
            }
        } catch { throw ArchiveError(.io, "cannot create \(url.path)") }
        #else
        // The job resolves collisions before creating the file. Do not follow
        // or truncate a new occupant if the target changes in the meantime.
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o666)
        }
        guard fd >= 0 else { throw ArchiveError(.io, "cannot create \(url.path)") }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        #endif
    }
    func write(_ data: UnsafeRawBufferPointer) throws {
        if data.count >= bufferLimit {
            try flush()
            do { try handle.write(contentsOf: data) } catch { throw ArchiveError(.io, error.localizedDescription) }
        } else {
            if data.count + buffer.count > bufferLimit { try flush() }
            buffer.append(contentsOf: data)
        }
    }
    func flush() throws {
        if buffer.isEmpty { return }
        do { try handle.write(contentsOf: buffer) } catch { throw ArchiveError(.io, error.localizedDescription) }
        buffer.removeAll(keepingCapacity: true)
    }
    func close() throws {
        try flush()
        try handle.close()
    }
}

/// A failed write can only leave a file. Never recursively remove a folder
/// that now occupies the same path.
private func removeOutputFile(_ url: URL) {
    #if os(Windows)
    let path = Array(url.path.utf16) + [0]
    _ = path.withUnsafeBufferPointer { DeleteFileW($0.baseAddress) }
    #else
    _ = unlink(url.path)
    #endif
}

// MARK: - Extraction

public struct ExtractOptions {
    public var destination: URL
    public var entries: [ArchiveEntry]?      // nil = everything
    public var stripPrefix: String?           // archive folder removed from paths
    public var overwrite: OverwritePolicy = .ask
    public var restoreTimes = true
    public var restorePermissions = true
    public var flatten = false
    /// Leave out __MACOSX, "._" files, .DS_Store, Thumbs.db and other system metadata.
    public var skipSystemFiles = false

    public init(destination: URL) { self.destination = destination }
}

/// Decode independent ZIP members before they are needed. Path resolution,
/// overwrite prompts, filesystem writes and callbacks stay on the job thread.
final class ZipReadAhead {
    enum Prepared {
        case decoded([UInt8])
        case verified(Int)

        func copy(to sink: WriteStream, progress: (Int) throws -> Void) throws {
            switch self {
            case .decoded(let bytes):
                try bytes.withUnsafeBytes { raw in
                    for start in stride(from: 0, to: raw.count, by: chunk) {
                        let end = min(start + chunk, raw.count)
                        try sink.write(UnsafeRawBufferPointer(rebasing: raw[start..<end]))
                        try progress(end - start)
                    }
                }
            case .verified(let size):
                // The worker finished the CRC check. Report progress in order
                // on the job thread, with the same pause and cancellation points.
                precondition(sink is NullWriteStream)
                for start in stride(from: 0, to: size, by: chunk) {
                    try progress(min(size - start, chunk))
                }
            }
        }
    }

    private static let chunk = 256 << 10
    private let zip: ZipReader
    private let entries: [ArchiveEntry]
    private let workers: Int
    private let verifyOnly: Bool
    private let jobs: OrderedPipeline<Prepared>
    private var queued: [Int] = []
    private var next = 0
    private var bytes: Int64 = 0

    init?(_ reader: ArchiveFormatReader, entries: [ArchiveEntry], verifyOnly: Bool = false) {
        let workers = min(8, EngineThreads.count)
        guard workers > 1, !EngineThreads.insideJob, let zip = reader as? ZipReader,
              entries.count > 1, entries.lazy.filter(zip.canReadAhead).prefix(2).count == 2 else { return nil }
        self.workers = workers
        self.zip = zip
        self.entries = entries
        self.verifyOnly = verifyOnly
        jobs = OrderedPipeline(maxPending: workers) { _ in }
        if jobs.isInline { return nil }
    }

    func open(at position: Int) throws -> Prepared? {
        // A skipped path must never report a speculative read error.
        while let first = queued.first, first < position {
            bytes -= entries[queued.removeFirst()].size
            _ = try? jobs.take()
        }
        next = max(next, position)
        while next < entries.count && next - position < 32 && queued.count < workers {
            let entry = entries[next]
            if zip.canReadAhead(entry) {
                if !verifyOnly && bytes + entry.size > 64 << 20 { break }
                jobs.enqueue { [zip, verifyOnly] in
                    let stream = try zip.openEntry(entry, password: nil)
                    if verifyOnly {
                        // copy reads through EOF, including the size and CRC checks.
                        try stream.copy(to: NullWriteStream(), bufferSize: min(Int(entry.size), Self.chunk))
                        return .verified(Int(entry.size))
                    }
                    let data = try stream.readExactly(Int(entry.size))
                    // CRC and size are checked by a non-empty read at EOF.
                    guard try stream.readUpTo(1).isEmpty else { throw ArchiveError.corrupt("ZIP size mismatch") }
                    return .decoded(data)
                }
                queued.append(next)
                bytes += entry.size
            }
            next += 1
        }
        guard queued.first == position else { return nil }
        bytes -= entries[queued.removeFirst()].size
        return try jobs.take()
    }
}

public enum Extractor {
    /// Extracts entries to disk. Never writes outside `options.destination`.
    public static func extract(_ archive: Archive, options: ExtractOptions, callbacks: JobCallbacks) -> JobReport {
        var report = JobReport()
        let fm = FileManager.default
        let dest = options.destination.standardizedFileURL
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        } catch {
            report.errors.append("Cannot create \(dest.path): \(error.localizedDescription)")
            return report
        }

        var selected = (options.entries ?? archive.entries).sorted { $0.index < $1.index }
        if let entries = options.entries, entries.count < archive.entries.count {
            // include descendants of selected folders
            let folders = ArchivePathSet(entries.lazy.filter(\.isDirectory).map(\.path))
            if !folders.isEmpty {
                let have = Set(selected.map(\.index))
                selected += archive.entries.filter { e in !have.contains(e.index) && folders.contains(e.path, includeExact: false) }
                selected.sort { $0.index < $1.index }
            }
        }
        if options.skipSystemFiles { selected.removeAll { SystemFiles.isSystemPath($0.path) } }
        let total = selected.reduce(Int64(0)) { $0 + ($1.isDirectory ? 0 : max(0, $1.size)) }
        var done: Int64 = 0
        var policy = options.overwrite
        var dirTimes: [(URL, Date)] = []
        var extracted: [String: URL] = [:]
        let prefix: String? = options.stripPrefix.flatMap { p in
            let n = normalizeArchivePath(p)
            return n.isEmpty ? nil : n + "/"
        }

        let ahead = prefix == nil ? ZipReadAhead(archive.reader, entries: selected) : nil
        for (position, entry) in selected.enumerated() {
            if callbacks.isCancelled() { report.cancelled = true; break }
            callbacks.waitIfPaused()

            var rel = entry.path
            if let p = prefix {
                guard rel.hasPrefix(p) else { continue }
                rel = String(rel.dropFirst(p.count))
            }
            if options.flatten {
                if entry.isDirectory { continue }
                rel = entry.name
            }
            if rel.isEmpty { continue }
            guard var target = PathSafety.join(dest, rel) else {
                report.warnings.append("\(entry.path): unsafe path skipped")
                callbacks.message("\(entry.path): unsafe path skipped", false)
                continue
            }

            if entry.isDirectory {
                try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                if options.restoreTimes, let m = entry.modified { dirTimes.append((target, m)) }
                continue
            }
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            callbacks.progress(done, total, entry.path)

            // existing file?
            var replace = false
            if fm.fileExists(atPath: target.path) || (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil {
                var action = policy
                if action == .ask {
                    switch callbacks.askOverwrite(entry, target) {
                    case .overwrite: action = .overwrite
                    case .skip: action = .skip
                    case .rename: action = .rename
                    case .overwriteAll: policy = .overwrite; action = .overwrite
                    case .skipAll: policy = .skip; action = .skip
                    case .renameAll: policy = .rename; action = .rename
                    case .cancel: report.cancelled = true
                    }
                    if report.cancelled { break }
                }
                switch action {
                case .skip:
                    done += max(0, entry.size)
                    continue
                case .rename:
                    target = PathSafety.uniqueURL(target)
                case .overwriteIfNewer:
                    let existing = (try? fm.attributesOfItem(atPath: target.path)[.modificationDate] as? Date) ?? nil
                    if let m = entry.modified, let e = existing, m <= e {
                        done += max(0, entry.size)
                        continue
                    }
                    replace = true
                default:
                    replace = true
                }
            }

            // Delay replacement until the stream and all integrity checks
            // succeed. Keep the temporary file on the destination volume.
            let output = replace
                ? target.deletingLastPathComponent().appendingPathComponent(".binzip-\(UUID().uuidString)") : target

            // hard links in tar
            if entry.method == "hardlink", let link = entry.linkTarget {
                if let src = extracted[normalizeArchivePath(link)] {
                    do {
                        try fm.copyItem(at: src, to: output)
                        if replace { try replaceOutput(output, target) }
                    } catch {
                        report.warnings.append("\(entry.path): hard link could not be created")
                    }
                }
                continue
            }

            // open + write, retrying with a new password when the archive says it is wrong
            var attempt = 0
            var pw = archive.password
            var saved = callbacks.savedPasswords.makeIterator()
            entryLoop: while true {
                let prepared: ZipReadAhead.Prepared?
                let input: ReadStream?
                do {
                    prepared = try ahead?.open(at: position)
                    input = prepared == nil ? try archive.reader.openEntry(entry, password: pw) : nil
                } catch let e as ArchiveError where e.code == .passwordRequired || e.code == .wrongPassword {
                    if let s = saved.next() { pw = s; continue }
                    guard let next = callbacks.askPassword(entry, attempt) else { report.cancelled = true; break entryLoop }
                    pw = next
                    attempt += 1
                    continue
                } catch {
                    report.errors.append("\(entry.path): \(error)")
                    callbacks.message("\(entry.path): \(error)", true)
                    break entryLoop
                }

                if entry.isSymlink, let input {
                    do {
                        let text = try entry.linkTarget ?? String(decoding: input.readAll(limit: 4096), as: UTF8.self)
                        try createSymlink(at: output, pointingTo: text, inside: dest)
                        if replace { try replaceOutput(output, target) }
                    } catch {
                        report.warnings.append("\(entry.path): symbolic link skipped (\(error))")
                    }
                    break entryLoop
                }

                var written: Int64 = 0
                var created = false
                do {
                    let out = try FileWriteStream(url: output)
                    created = true
                    do {
                        func progress(_ n: Int) throws {
                            written += Int64(n)
                            done += Int64(n)
                            callbacks.progress(done, total, entry.path)
                            if callbacks.isCancelled() { throw CancelledError() }
                            callbacks.waitIfPaused()
                        }
                        if let prepared { try prepared.copy(to: out, progress: progress) }
                        else if let input { try input.copy(to: out, progress: progress) }
                        try out.close()
                    } catch {
                        try? out.close()
                        throw error
                    }
                    if replace { try replaceOutput(output, target) }
                    if pw != nil { archive.password = pw }
                    var attrs: [FileAttributeKey: Any] = [:]
                    if options.restoreTimes, let m = entry.modified { attrs[.modificationDate] = m }
                    #if !os(Windows)
                    if options.restorePermissions, let p = entry.posixPermissions, p != 0 { attrs[.posixPermissions] = NSNumber(value: p | 0o200) }
                    #endif
                    if !attrs.isEmpty { try? fm.setAttributes(attrs, ofItemAtPath: target.path) }
                    extracted[entry.path] = target
                    report.processedFiles += 1
                    break entryLoop
                } catch is CancelledError {
                    if created { removeOutputFile(output) }
                    report.cancelled = true
                    break entryLoop
                } catch let e as ArchiveError where e.code == .wrongPassword && attempt < 10 {
                    // AES-CBC (7z) only reveals a wrong password while decoding.
                    if created { removeOutputFile(output) }
                    done -= written
                    if let s = saved.next() { pw = s; continue entryLoop }
                    guard let next = callbacks.askPassword(entry, attempt) else { report.cancelled = true; break entryLoop }
                    pw = next
                    attempt += 1
                } catch {
                    if created { removeOutputFile(output) }
                    report.errors.append("\(entry.path): \(error)")
                    callbacks.message("\(entry.path): \(error)", true)
                    break entryLoop
                }
            }
            if report.cancelled { break }
        }
        for (url, date) in dirTimes.reversed() {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        if report.ok { callbacks.progress(total, total, "") }
        report.outputURLs = [dest]
        return report
    }

    private static func replaceOutput(_ output: URL, _ target: URL) throws {
        #if os(Windows)
        let from = Array(output.path.utf16) + [0]
        let to = Array(target.path.utf16) + [0]
        let replaced = from.withUnsafeBufferPointer { src in
            to.withUnsafeBufferPointer { dst in
                MoveFileExW(src.baseAddress, dst.baseAddress, DWORD(MOVEFILE_REPLACE_EXISTING))
            }
        }
        #else
        let replaced = rename(output.path, target.path) == 0
        #endif
        if !replaced {
            removeOutputFile(output)
            throw ArchiveError(.io, "cannot replace \(target.path)")
        }
    }

    static func createSymlink(at url: URL, pointingTo target: String, inside dest: URL) throws {
        #if os(Windows)
        throw ArchiveError(.invalidArgument, "symbolic links are not created on Windows")
        #else
        if target.hasPrefix("/") { throw ArchiveError(.unsafePath, "absolute link target") }
        let resolved = url.deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL.path
        let base = dest.standardizedFileURL.path
        guard resolved == base || resolved.hasPrefix(base + "/") else { throw ArchiveError(.unsafePath, "link points outside the destination") }
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        #endif
    }

    /// Verifies every entry (CRC / MAC) without writing anything.
    public static func test(_ archive: Archive, callbacks: JobCallbacks) -> JobReport {
        var report = JobReport()
        let files = archive.entries.filter { !$0.isDirectory }.sorted { $0.index < $1.index }
        let total = files.reduce(Int64(0)) { $0 + max(0, $1.size) }
        var done: Int64 = 0
        let ahead = ZipReadAhead(archive.reader, entries: files, verifyOnly: true)
        for (position, entry) in files.enumerated() {
            if callbacks.isCancelled() { report.cancelled = true; break }
            var attempt = 0
            var pw = archive.password
            var saved = callbacks.savedPasswords.makeIterator()
            while true {
                do {
                    func progress(_ n: Int) throws {
                        done += Int64(n)
                        callbacks.progress(done, total, entry.path)
                        if callbacks.isCancelled() { throw CancelledError() }
                        callbacks.waitIfPaused()
                    }
                    if let prepared = try ahead?.open(at: position) {
                        try prepared.copy(to: NullWriteStream(), progress: progress)
                    } else {
                        let s = try archive.reader.openEntry(entry, password: pw)
                        try s.copy(to: NullWriteStream(), progress: progress)
                    }
                    if pw != nil { archive.password = pw }
                    report.processedFiles += 1
                    break
                } catch let e as ArchiveError where e.code == .passwordRequired || (e.code == .wrongPassword && attempt < 5) {
                    if let s = saved.next() { pw = s; continue }
                    guard let next = callbacks.askPassword(entry, attempt) else { report.cancelled = true; break }
                    pw = next
                    attempt += 1
                } catch is CancelledError {
                    report.cancelled = true
                    break
                } catch {
                    report.errors.append("\(entry.path): \(error)")
                    callbacks.message("\(entry.path): \(error)", true)
                    break
                }
            }
            if report.cancelled { break }
        }
        return report
    }
}
