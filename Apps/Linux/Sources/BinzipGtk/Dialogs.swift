// SPDX-License-Identifier: MIT
// Binzip for Linux - dialogs and the job progress window.

import BinzipEngine
import BinzipShared
import CGtk
import Foundation

func T(_ key: String, _ args: CustomStringConvertible...) -> String {
    var s = Strings.t(key)
    for a in args {
        guard let r = s.range(of: #"%(@|d|\.\df|lld)"#, options: .regularExpression) else { break }
        s.replaceSubrange(r, with: a.description)
    }
    return s
}

func makeWindow(parent: Widget?, title: String, content: Widget, modal: Bool = true) -> Widget {
    let w = gtk_window_new()!
    gtk_window_set_title(cast(w), title)
    if let p = parent {
        gtk_window_set_transient_for(cast(w), cast(p))
        gtk_window_set_modal(cast(w), modal ? gTRUE : gFALSE)
    }
    margins(content, 16)
    gtk_window_set_child(cast(w), content)
    return w
}

func present(_ w: Widget) { gtk_window_present(cast(w)) }
func destroy(_ w: Widget) { gtk_window_destroy(cast(w)) }

func buttonRow(_ buttons: [Widget]) -> Widget {
    let row = box(false, spacing: 8)
    let spacer = label("")
    gtk_widget_set_hexpand(spacer, gTRUE)
    append(row, spacer)
    for b in buttons { append(row, b) }
    gtk_widget_set_margin_top(row, 8)
    return row
}

func showMessage(parent: Widget?, title: String, text: String) {
    let content = box(true, spacing: 8)
    let l = label(text)
    gtk_label_set_wrap(cast(l), gTRUE)
    gtk_label_set_selectable(cast(l), gTRUE)
    gtk_label_set_max_width_chars(cast(l), 60)
    append(content, l)
    var win: Widget?
    append(content, buttonRow([button(T("OK")) { if let w = win { destroy(w) } }]))
    win = makeWindow(parent: parent, title: title, content: content)
    present(win!)
}

func confirm(parent: Widget?, title: String, text: String, ok: String, _ done: @escaping (Bool) -> Void) {
    let content = box(true, spacing: 8)
    let l = label(text)
    gtk_label_set_wrap(cast(l), gTRUE)
    append(content, l)
    var win: Widget?
    let okButton = button(ok) { if let w = win { destroy(w) }; done(true) }
    gtk_widget_add_css_class(okButton, "destructive-action")
    append(content, buttonRow([button(T("Cancel")) { if let w = win { destroy(w) }; done(false) }, okButton]))
    win = makeWindow(parent: parent, title: title, content: content)
    present(win!)
}

/// Asks for a password; `done` gets it (nil when cancelled) and whether to save it once it
/// turns out to be right.
func askPassword(parent: Widget?, item: String, wrongBefore: Bool, _ done: @escaping (String?, Bool) -> Void) {
    let content = box(true, spacing: 8)
    let head = box(false, spacing: 12)
    let img = gtk_image_new_from_icon_name("dialog-password")!
    gtk_image_set_pixel_size(cast(img), 40)
    let texts = box(true, spacing: 4, [label(T("This file is encrypted. Enter the password."))])
    if !item.isEmpty { append(texts, label(item)) }
    if wrongBefore {
        let wrong = label(T("The password is incorrect. Try again."))
        gtk_widget_add_css_class(wrong, "error")
        append(texts, wrong)
    }
    append(head, img)
    append(head, texts)
    append(content, head)
    let entry = gtk_password_entry_new()!
    gtk_password_entry_set_show_peek_icon(cast(entry), gTRUE)
    append(content, entry)
    let save = checkButton(T("Save this password"), active: false)
    gtk_widget_set_tooltip_text(save, T("Saved passwords are tried automatically next time. Manage them in Settings."))
    append(content, save)
    var win: Widget?
    var answered = false
    let finish: (String?) -> Void = { pw in
        guard !answered else { return }
        answered = true
        let keep = pw != nil && isChecked(save)
        if let w = win { destroy(w) }
        done(pw, keep)
    }
    onSignal(raw(entry), "activate") { let t = entryText(entry); if !t.isEmpty { finish(t) } }
    append(content, buttonRow([button(T("Cancel")) { finish(nil) }, button(T("OK")) { let t = entryText(entry); finish(t.isEmpty ? nil : t) }]))
    win = makeWindow(parent: parent, title: T("Password"), content: content)
    onSignal(raw(win!), "close-request") { finish(nil) }
    present(win!)
    gtk_widget_grab_focus(entry)
}

func askOverwrite(parent: Widget?, entry: ArchiveEntry, existing: URL, _ done: @escaping (OverwriteDecision) -> Void) {
    let content = box(true, spacing: 8)
    append(content, label(T("\"%@\" already exists.", existing.lastPathComponent)))
    let attrs = try? FileManager.default.attributesOfItem(atPath: existing.path)
    let oldSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    let oldDate = attrs?[.modificationDate] as? Date
    append(content, label(T("Existing file:") + "  " + Format.size(oldSize) + "  " + Format.date(oldDate)))
    append(content, label(T("File in archive:") + "  " + Format.size(entry.size) + "  " + Format.date(entry.modified)))
    let all = checkButton(T("Do this for all remaining files"), active: false)
    append(content, all)
    var win: Widget?
    var answered = false
    let finish: (OverwriteDecision, OverwriteDecision) -> Void = { one, every in
        guard !answered else { return }
        answered = true
        if let w = win { destroy(w) }
        done(isChecked(all) ? every : one)
    }
    append(content, buttonRow([
        button(T("Cancel")) { finish(.cancel, .cancel) },
        button(T("Rename")) { finish(.rename, .renameAll) },
        button(T("Skip")) { finish(.skip, .skipAll) },
        button(T("Overwrite")) { finish(.overwrite, .overwriteAll) },
    ]))
    win = makeWindow(parent: parent, title: T("Overwrite"), content: content)
    onSignal(raw(win!), "close-request") { finish(.cancel, .cancel) }
    present(win!)
}

// MARK: - progress window

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set(_ b: Bool) { lock.lock(); v = b; lock.unlock() }
}

/// A password the user asked to keep, saved when the job succeeds (set on the main thread).
final class PasswordToSave: @unchecked Sendable {
    private(set) var value: String?
    func set(_ pw: String?) { value = pw }
}

final class PauseGate: @unchecked Sendable {
    private let c = NSCondition()
    private var paused = false
    func set(_ p: Bool) { c.lock(); paused = p; c.broadcast(); c.unlock() }
    func wait() { c.lock(); while paused { c.wait() }; c.unlock() }
}

/// Runs a job on a worker thread and shows its progress.
final class ProgressWindow {
    let window: Widget
    private let titleLabel: Widget
    private let itemLabel: Widget
    private let bar: Widget
    private let detail: Widget
    private let pauseButton: Widget
    private let cancelButton: Widget
    private let cancelled = Flag()
    private let gate = PauseGate()
    private var paused = false
    private var finished = false
    private let start = Date()
    private let parent: Widget?
    private static var live: [ProgressWindow] = []
    static var isIdle: Bool { live.isEmpty }
    var onFinish: ((JobReport) -> Void)?
    private var passwordToSave: PasswordToSave?
    var closeWhenDone = SharedSettings.load().closeProgressWhenDone
    /// Title shown once the job succeeded (e.g. "Test complete").
    var doneTitle: String?
    /// Line shown under the title once the job succeeded (e.g. "No errors found in 4 file(s)").
    var doneDetail: ((JobReport) -> String)?

    init(parent: Widget?, title: String) {
        self.parent = parent
        titleLabel = label(title)
        gtk_widget_add_css_class(titleLabel, "heading")
        itemLabel = label(T("Preparing…"))
        gtk_label_set_ellipsize(cast(itemLabel), PANGO_ELLIPSIZE_MIDDLE)
        bar = gtk_progress_bar_new()!
        detail = label("")
        gtk_widget_add_css_class(detail, "dim-label")
        pauseButton = gtk_button_new_with_label(T("Pause"))!
        cancelButton = gtk_button_new_with_label(T("Cancel"))!
        let content = box(true, spacing: 8, [titleLabel, itemLabel, bar, detail, buttonRow([pauseButton, cancelButton])])
        gtk_widget_set_size_request(content, 440, -1)
        window = makeWindow(parent: parent, title: title, content: content, modal: false)
        onClicked(pauseButton) { [unowned self] in
            paused.toggle()
            gate.set(paused)
            gtk_button_set_label(cast(pauseButton), paused ? T("Resume") : T("Pause"))
        }
        onClicked(cancelButton) { [unowned self] in
            if finished { destroy(window) } else { cancelled.set(true); gate.set(false) }
        }
        ProgressWindow.live.append(self)
        onSignal(raw(window), "destroy") { [unowned self] in
            if !finished { cancelled.set(true); gate.set(false) }
            ProgressWindow.live.removeAll { $0 === self }
        }
    }

    func run(_ work: @escaping (JobCallbacks) -> JobReport) {
        present(window)
        var cb = JobCallbacks()
        var last = Date.distantPast
        cb.progress = { [weak self] done, total, item in
            let now = Date()
            guard now.timeIntervalSince(last) > 0.08 || done >= total else { return }
            last = now
            onMain { self?.update(done: done, total: total, item: item) }
        }
        cb.savedPasswords = SavedPasswords.forJobs
        let cancelFlag = cancelled
        let pauseGate = gate
        cb.isCancelled = { cancelFlag.value }
        cb.waitIfPaused = { pauseGate.wait() }
        let parentWindow = window
        let keep = PasswordToSave()
        passwordToSave = keep
        cb.askPassword = { entry, attempt in
            let sem = DispatchSemaphore(value: 0)
            var answer: String?
            onMain {
                askPassword(parent: parentWindow, item: entry?.path ?? "", wrongBefore: attempt > 0) { pw, save in
                    answer = pw
                    // Only the last answer can be the password that worked.
                    keep.set(save ? pw : nil)
                    sem.signal()
                }
            }
            sem.wait()
            return answer
        }
        cb.askOverwrite = { entry, existing in
            let sem = DispatchSemaphore(value: 0)
            var answer = OverwriteDecision.cancel
            onMain { askOverwrite(parent: parentWindow, entry: entry, existing: existing) { answer = $0; sem.signal() } }
            sem.wait()
            return answer
        }
        Thread.detachNewThread { [weak self] in
            let report = work(cb)
            onMain { self?.finish(report) }
        }
    }

    private func update(done: Int64, total: Int64, item: String) {
        if total > 0 { gtk_progress_bar_set_fraction(cast(bar), min(1, Double(done) / Double(total))) }
        if !item.isEmpty { setLabel(itemLabel, item) }
        let t = Date().timeIntervalSince(start)
        var text = Format.size(done) + " / " + Format.size(total)
        if t > 0.5 && done > 0 {
            let speed = Double(done) / t
            text += "   " + Format.size(Int64(speed)) + "/s"
            if total > done { text += "   " + T("%@ left", Format.duration(Double(total - done) / speed)) }
        }
        setLabel(detail, text)
    }

    private func finish(_ r: JobReport) {
        finished = true
        if r.ok, let pw = passwordToSave?.value { SavedPasswords.add(pw) }
        gtk_widget_set_visible(pauseButton, gFALSE)
        gtk_button_set_label(cast(cancelButton), T("Close"))
        if r.ok {
            gtk_progress_bar_set_fraction(cast(bar), 1)
            if let t = doneTitle {
                setLabel(titleLabel, t)
                gtk_window_set_title(cast(window), t)
            }
        }
        if r.cancelled {
            setLabel(itemLabel, T("Cancelled"))
        } else if !r.errors.isEmpty {
            setLabel(itemLabel, T("Finished with %d error(s)", r.errors.count))
            showMessage(parent: window, title: T("Error"), text: (r.errors + r.warnings).prefix(30).joined(separator: "\n"))
        } else {
            setLabel(itemLabel, doneDetail?(r) ?? T("Done"))
        }
        setLabel(detail, T("Elapsed %@", Format.duration(Date().timeIntervalSince(start))))
        onFinish?(r)
        if r.ok && r.warnings.isEmpty && closeWhenDone { destroy(window) }
    }
}
