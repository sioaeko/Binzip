// SPDX-License-Identifier: MIT
// binzip - command line front end for the BinzipEngine engine (macOS, Windows, Linux).

import BinzipEngine
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

#if !os(Windows)
setvbuf(stdout, nil, _IOLBF, 0)
#endif

enum Exit: Int32 { case ok = 0, warnings = 1, errors = 2, cancelled = 3, usage = 7 }

func err(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func usage() {
    print("""
    Binzip \(BinzipVersion.string)

    Usage: binzip <command> [switches] <archive> [files...]

    Commands:
      x     extract with full paths
      e     extract without folders
      a     add files (creates the archive if it does not exist)
      d     delete files or folders from an archive
      l     list contents
      t     test integrity

    Switches:
      -o:<dir>       output folder
      -target:auto   smart folder: a new folder unless the archive has a single top-level item
      -target:name   always extract into a folder named after the archive
      -p:<password>  password
      -y | -aoa      overwrite all      -aos  skip existing      -aou  rename extracted files
      -cp:<cp>       code page for names: auto, utf8, 949, 932, 936, 950, 437 ...
      -fmt:<fmt>     zip, 7z, tar, tgz, txz, gz, xz (default: from the file name, else zip)
      -l:<0-9>       compression level (default 6)
      -enc:<m>       zip encryption: aes256 (default), aes128, zipcrypto
      -ms:off        7z: compress each file on its own (non-solid)
      -mhe           7z: also encrypt file names (needs -p)
      -v:<size>      split into volumes, e.g. -v:100m, -v:4g
      -q             quiet

    Reads: ZIP (incl. ZIP64, split, AES, ZipCrypto), 7Z (incl. AES, BCJ/BCJ2), ALZ, EGG, TAR,
           TGZ/TBZ/TXZ, GZ, BZ2, XZ, LZMA and .001 split archives.
    Writes: ZIP, 7Z (LZMA2, AES-256), TAR, TGZ, TXZ, GZ, XZ.
    """)
}

func readSecret(_ prompt: String) -> String? {
    FileHandle.standardError.write(prompt.data(using: .utf8)!)
    #if os(Windows)
    return readLine()
    #else
    var old = termios()
    let tty = isatty(STDIN_FILENO) == 1 && tcgetattr(STDIN_FILENO, &old) == 0
    if tty {
        var noecho = old
        noecho.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &noecho)
    }
    defer {
        if tty { tcsetattr(STDIN_FILENO, TCSANOW, &old); err("") }
    }
    return readLine()
    #endif
}

func parseSize(_ s: String) -> Int64? {
    var t = s.lowercased()
    var mul: Double = 1
    if t.hasSuffix("k") { mul = 1024; t.removeLast() } else if t.hasSuffix("m") { mul = 1_048_576; t.removeLast() } else if t.hasSuffix("g") { mul = 1_073_741_824; t.removeLast() }
    return Double(t).map { Int64($0 * mul) }
}

func human(_ n: Int64) -> String {
    let u = ["B", "KB", "MB", "GB", "TB"]
    var v = Double(n), i = 0
    while v >= 1024 && i < u.count - 1 { v /= 1024; i += 1 }
    return i == 0 ? "\(n) B" : String(format: "%.1f", v) + " " + u[i]
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first?.lowercased() else { usage(); exit(Exit.usage.rawValue) }
if ["-h", "--help", "help", "/?"].contains(command) { usage(); exit(0) }
args.removeFirst()

var outDir: String?
var target = ""
var password: String?
var overwrite = OverwritePolicy.ask
var codePage = 0
var compress = CompressOptions()
var formatGiven = false
var quiet = false
var positional: [String] = []

for a in args {
    guard a.hasPrefix("-"), a.count > 1 else { positional.append(a); continue }
    let body = a.dropFirst()
    let (key, value): (String, String) = {
        if let i = body.firstIndex(of: ":") { return (String(body[..<i]).lowercased(), String(body[body.index(after: i)...])) }
        return (String(body).lowercased(), "")
    }()
    switch key {
    case "o": outDir = value
    case "target": target = value.lowercased()
    case "p": password = value; compress.password = value
    case "y", "aoa": overwrite = .overwrite
    case "aos": overwrite = .skip
    case "aou": overwrite = .rename
    case "cp":
        switch value.lowercased() {
        case "", "auto": codePage = 0
        case "utf8", "utf-8": codePage = 65001
        case "kor": codePage = 949
        case "jpn": codePage = 932
        default: codePage = Int(value.lowercased().replacingOccurrences(of: "cp", with: "")) ?? 0
        }
    case "fmt":
        guard let f = OutputFormat(name: value) else {
            err("Unknown format: \(value)"); exit(Exit.usage.rawValue)
        }
        compress.format = f
        formatGiven = true
    case "l": compress.level = max(0, min(9, Int(value) ?? 6))
    case "enc":
        switch value.lowercased() {
        case "zipcrypto": compress.encryption = .zipCrypto
        case "aes128": compress.encryption = .aes128
        default: compress.encryption = .aes256
        }
    case "ms": compress.solid = !["off", "-", "0", "false"].contains(value.lowercased())
    case "mhe": compress.encryptHeaders = !["off", "-", "0", "false"].contains(value.lowercased())
    case "v":
        guard let s = parseSize(value) else { err("Bad size: \(value)"); exit(Exit.usage.rawValue) }
        compress.splitSize = s
    case "q": quiet = true
    default:
        err("Unknown switch: \(a)")
        exit(Exit.usage.rawValue)
    }
}

guard !positional.isEmpty else { err("Missing archive name."); exit(Exit.usage.rawValue) }
let archivePath = positional.removeFirst()
let archiveURL = URL(fileURLWithPath: archivePath)

// Redraw the progress line in place only on a terminal; redirected output gets plain lines.
#if os(Windows)
let interactive = _isatty(2) != 0
#else
let interactive = isatty(2) != 0
#endif
let clearLine = interactive ? "\r\u{1B}[K" : ""

var givenPasswordUsed = false
var callbacks = JobCallbacks()
var lastPrint = Date.distantPast
var lastItem = ""
callbacks.progress = { done, total, item in
    guard !quiet else { return }
    if item != lastItem && !item.isEmpty {
        lastItem = item
        err("\(clearLine)  \(item)")
    }
    if interactive && total > 0 && Date().timeIntervalSince(lastPrint) > 0.2 {
        lastPrint = Date()
        FileHandle.standardError.write("\(clearLine)  \(done * 100 / max(total, 1))%  \(human(done)) / \(human(total))".data(using: .utf8)!)
    }
}
callbacks.askPassword = { entry, attempt in
    if let p = password, !givenPasswordUsed { givenPasswordUsed = true; return p }
    if attempt > 0 { err("\rWrong password.") }
    let what = entry?.path ?? archiveURL.lastPathComponent
    let pw = readSecret("Password for \(what): ")
    return (pw?.isEmpty ?? true) ? nil : pw
}
callbacks.askOverwrite = { _, existing in
    while true {
        FileHandle.standardError.write("\nFile exists: \(existing.path)\n[y]es [n]o [A]lways [N]ever [r]ename [R]ename all [q]uit? ".data(using: .utf8)!)
        switch readLine() ?? "q" {
        case "y": return .overwrite
        case "n": return .skip
        case "A": return .overwriteAll
        case "N": return .skipAll
        case "r": return .rename
        case "R": return .renameAll
        case "q": return .cancel
        default: continue
        }
    }
}
callbacks.message = { text, isError in err("\(clearLine)\(isError ? "ERROR" : "WARNING"): \(text)") }

func finish(_ r: JobReport) -> Never {
    if !quiet && interactive { FileHandle.standardError.write(clearLine.data(using: .utf8)!) }
    if r.cancelled { err("Cancelled."); exit(Exit.cancelled.rawValue) }
    if !r.errors.isEmpty { err("\(r.errors.count) error(s)."); exit(Exit.errors.rawValue) }
    if !r.warnings.isEmpty { err("Done with \(r.warnings.count) warning(s)."); exit(Exit.warnings.rawValue) }
    err("Everything is OK.")
    exit(Exit.ok.rawValue)
}

func openArchive() -> Archive {
    do {
        let a = try Archive.open(archiveURL, codePage: codePage, password: password, passwordProvider: callbacks.askPassword)
        if a.password == nil { a.password = password }
        return a
    } catch {
        err("Cannot open \(archivePath): \(error)")
        exit(Exit.errors.rawValue)
    }
}

switch command {
case "l":
    let a = openArchive()
    print("Archive: \(a.url.path)")
    print("Format:  \(a.formatName)\(a.isSolid ? " (solid)" : "")\(a.isEncrypted ? " (encrypted)" : "")\(a.volumes.count > 1 ? ", \(a.volumes.count) volumes" : "")")
    if a.codePage != 0 && a.codePage != 65001 { print("Names:   code page \(a.codePage)") }
    if let c = a.comment, !c.isEmpty { print("Comment: \(c)") }
    print("")
    print("   Date      Time          Size      Packed  Attr  Method            Name")
    print("------------------- ----------- ----------- ----- ----------------- ----------------")
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    var files = 0, dirs = 0
    var size: Int64 = 0
    for e in a.entries {
        let date = e.modified.map {
            #if os(Windows)
            WindowsArchiveTime.listing($0) ?? df.string(from: $0)
            #else
            df.string(from: $0)
            #endif
        } ?? String(repeating: " ", count: 19)
        let attr = (e.isDirectory ? "D" : ".") + (e.isEncrypted ? "*" : ".") + (e.isSymlink ? "L" : ".") + ".."
        let s = e.isDirectory ? "" : String(e.size)
        let p = e.compressedSize >= 0 && !e.isDirectory ? String(e.compressedSize) : ""
        let m = e.method.padding(toLength: 17, withPad: " ", startingAt: 0)
        print("\(date) \(s.leftPad(11)) \(p.leftPad(11)) \(attr) \(m) \(e.path)\(e.isDirectory ? "/" : "")")
        if e.isDirectory { dirs += 1 } else { files += 1; size += max(0, e.size) }
    }
    print("------------------- ----------- ----------- ----- ----------------- ----------------")
    print("\(String(repeating: " ", count: 19)) \(String(size).leftPad(11))                                     \(files) files, \(dirs) folders")
    exit(0)

case "t":
    let a = openArchive()
    if !quiet { err("Testing \(a.url.lastPathComponent) (\(a.formatName))") }
    finish(Extractor.test(a, callbacks: callbacks))

case "x", "e":
    let a = openArchive()
    var base = URL(fileURLWithPath: outDir ?? FileManager.default.currentDirectoryPath)
    if target == "auto" { base = PathSafety.smartDestination(archive: a.url, entries: a.entries, base: base) }
    else if target == "name" { base = PathSafety.folderNamedAfter(archive: a.url, base: base) }
    var o = ExtractOptions(destination: base)
    o.overwrite = overwrite
    o.flatten = command == "e"
    if !positional.isEmpty {
        let wanted = positional.map { normalizeArchivePath($0) }
        o.entries = a.entries.filter { e in wanted.contains { e.path == $0 || e.path.hasPrefix($0 + "/") } }
        if o.entries!.isEmpty { err("No matching files in archive."); exit(Exit.errors.rawValue) }
    }
    if !quiet { err("Extracting \(a.url.lastPathComponent) -> \(base.path)") }
    finish(Extractor.extract(a, options: o, callbacks: callbacks))

case "a":
    guard !positional.isEmpty else { err("Nothing to add."); exit(Exit.usage.rawValue) }
    let sources = positional.map { URL(fileURLWithPath: $0) }
    var url = archiveURL
    if !formatGiven { compress.format = OutputFormat.forURL(url) ?? .zip }
    if OutputFormat.forURL(url) == nil { url = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "." + compress.format.fileExtension) }
    if FileManager.default.fileExists(atPath: url.path) {
        let a = (try? Archive.open(url, password: password, passwordProvider: callbacks.askPassword)) ?? { err("Cannot open \(url.path)"); exit(Exit.errors.rawValue) }()
        if !quiet { err("Updating \(url.lastPathComponent)") }
        finish(ArchiveEditor.modify(a, adding: sources, options: compress, callbacks: callbacks))
    }
    if !quiet { err("Creating \(url.lastPathComponent) (\(compress.format.displayName))") }
    finish(Compressor.create(at: url, from: sources, options: compress, callbacks: callbacks))

case "d":
    guard !positional.isEmpty else { err("Nothing to delete."); exit(Exit.usage.rawValue) }
    let a = openArchive()
    finish(ArchiveEditor.modify(a, adding: [], removing: positional, options: compress, callbacks: callbacks))

default:
    err("Unknown command: \(command)")
    usage()
    exit(Exit.usage.rawValue)
}

extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}
