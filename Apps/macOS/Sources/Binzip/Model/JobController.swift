// SPDX-License-Identifier: MIT
// Binzip for macOS - runs engine jobs in the background and bridges progress, password and
// overwrite questions to the UI.

import AppKit
@preconcurrency import BinzipEngine
import Foundation

@MainActor
final class JobController: ObservableObject, Identifiable {
    enum Kind { case extract, compress, test, modify }

    struct PasswordRequest: Identifiable {
        let id = UUID()
        let itemName: String
        let wrongBefore: Bool
    }

    struct OverwriteRequest: Identifiable {
        let id = UUID()
        let entry: ArchiveEntry
        let existing: URL
    }

    let id = UUID()
    let kind: Kind
    let title: String

    @Published var done: Int64 = 0
    @Published var total: Int64 = 0
    @Published var currentItem = ""
    @Published var isPaused = false
    @Published var finished = false
    @Published var report: JobReport?
    @Published var messages: [String] = []
    @Published var passwordRequest: PasswordRequest?
    @Published var overwriteRequest: OverwriteRequest?
    @Published var startDate = Date()

    private let cancelFlag = AtomicFlag()
    private let pauseGate = PauseGate()
    private let answerBox = AnswerBox()
    private let answerSignal = DispatchSemaphore(value: 0)

    var onFinish: ((JobReport) -> Void)?

    init(kind: Kind, title: String) {
        self.kind = kind
        self.title = title
    }

    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }

    var speed: Double {
        let t = Date().timeIntervalSince(startDate)
        return t > 0.3 ? Double(done) / t : 0
    }

    var remaining: TimeInterval? {
        guard speed > 0, total > done else { return nil }
        return Double(total - done) / speed
    }

    func cancel() {
        cancelFlag.set()
        pauseGate.resume()
        isPaused = false
    }

    func togglePause() {
        isPaused.toggle()
        if isPaused { pauseGate.pause() } else { pauseGate.resume() }
    }

    /// Callbacks for the engine. They run on the worker thread.
    nonisolated func makeCallbacks() -> JobCallbacks {
        var cb = JobCallbacks()
        var lastUpdate = Date.distantPast
        cb.progress = { [weak self] done, total, item in
            let now = Date()
            guard now.timeIntervalSince(lastUpdate) > 0.05 || done >= total else { return }
            lastUpdate = now
            DispatchQueue.main.async {
                self?.done = done
                self?.total = total
                if !item.isEmpty { self?.currentItem = item }
            }
        }
        cb.isCancelled = { [cancelFlag] in cancelFlag.isSet }
        cb.waitIfPaused = { [pauseGate] in pauseGate.wait() }
        cb.message = { [weak self] text, _ in DispatchQueue.main.async { self?.messages.append(text) } }
        cb.savedPasswords = SavedPasswords.forJobs
        cb.askPassword = { [weak self] entry, attempt in
            guard let self else { return nil }
            let name = entry?.path ?? ""
            DispatchQueue.main.async { self.passwordRequest = PasswordRequest(itemName: name, wrongBefore: attempt > 0) }
            self.answerSignal.wait()
            return self.takeAnswer() as? String
        }
        cb.askOverwrite = { [weak self] entry, existing in
            guard let self else { return .cancel }
            DispatchQueue.main.async { self.overwriteRequest = OverwriteRequest(entry: entry, existing: existing) }
            self.answerSignal.wait()
            return (self.takeAnswer() as? OverwriteDecision) ?? .cancel
        }
        return cb
    }

    nonisolated private func takeAnswer() -> Any? { answerBox.take() }

    /// A password the user asked to keep; saved when the job succeeds with it.
    private var passwordToSave: String?

    func answerPassword(_ pw: String?, save: Bool = false) {
        // Only the last answer can be the password that worked.
        passwordToSave = save ? pw : nil
        answerBox.put(pw as Any)
        passwordRequest = nil
        answerSignal.signal()
    }

    func answerOverwrite(_ d: OverwriteDecision) {
        answerBox.put(d)
        overwriteRequest = nil
        answerSignal.signal()
    }

    /// Starts `work` on a background thread.
    func start(_ work: @escaping (JobCallbacks) -> JobReport) {
        startDate = Date()
        let callbacks = makeCallbacks()
        Thread.detachNewThread { [weak self] in
            let r = work(callbacks)
            DispatchQueue.main.async {
                guard let self else { return }
                self.report = r
                self.finished = true
                if r.ok { self.done = self.total }
                if r.ok, let pw = self.passwordToSave { SavedPasswords.add(pw) }
                self.onFinish?(r)
            }
        }
    }
}

final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Any?
    func put(_ v: Any?) { lock.lock(); value = v; lock.unlock() }
    func take() -> Any? { lock.lock(); defer { value = nil; lock.unlock() }; return value }
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

final class PauseGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var paused = false
    func pause() { cond.lock(); paused = true; cond.unlock() }
    func resume() { cond.lock(); paused = false; cond.broadcast(); cond.unlock() }
    func wait() {
        cond.lock()
        while paused { cond.wait() }
        cond.unlock()
    }
}
