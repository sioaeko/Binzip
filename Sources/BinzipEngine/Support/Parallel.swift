// SPDX-License-Identifier: MIT
// BinzipEngine - engine-wide parallelism: the thread budget, an ordered pipeline that runs
// independent units of work on all cores, and a pool of reusable scratch contexts.
//
// Codecs cut their input into fixed units, so what they write never depends on how many
// threads ran, only on the input and the options.

import Foundation

/// How many threads the engine may use.
public enum EngineThreads {
    private static let lock = NSLock()
    private static var value: Int = {
        if let text = ProcessInfo.processInfo.environment["BINZIP_THREADS"], let n = Int(text), n >= 1 {
            return min(n, 64)
        }
        return max(1, min(32, ProcessInfo.processInfo.activeProcessorCount))
    }()

    /// Threads used by compressors and decompressors, at least 1 (1 keeps all work on the
    /// calling thread). Defaults to the number of logical cores, or BINZIP_THREADS when set.
    /// The bytes an encoder produces never depend on this value.
    public static var count: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = max(1, min(64, newValue))
            lock.unlock()
        }
    }

    private final class Depth { var value = 0 }
    private static let depthKey = "io.github.binzip.jobDepth"

    private static var depth: Depth {
        let dictionary = Thread.current.threadDictionary
        if let d = dictionary[depthKey] as? Depth { return d }
        let d = Depth()
        dictionary[depthKey] = d
        return d
    }

    /// True while the current thread is running a pipeline job.
    static var insideJob: Bool { depth.value > 0 }

    static func runJob<T>(_ job: () throws -> T) rethrows -> T {
        let d = depth
        d.value += 1
        defer { d.value -= 1 }
        return try job()
    }
}

/// The engine's worker threads. Started on first use, they grow up to the thread budget
/// and then wait for work for the rest of the process.
final class WorkerPool {
    static let shared = WorkerPool()

    private let condition = NSCondition()
    private var queue: [() -> Void] = []
    private var head = 0
    private var threads = 0
    private var waiting = 0

    func submit(_ work: @escaping () -> Void) {
        condition.lock()
        queue.append(work)
        // Start another thread when more jobs are queued than workers are asleep to take
        // them (a worker that was signalled but has not woken yet still counts as asleep,
        // and the job meant for it still counts as queued).
        if queue.count - head > waiting && threads < EngineThreads.count {
            threads += 1
            let thread = Thread { [unowned self] in self.run() }
            thread.name = "binzip-worker-\(threads)"
            thread.stackSize = 1 << 20
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    private func run() {
        condition.lock()
        while true {
            while head == queue.count {
                waiting += 1
                condition.wait()
                waiting -= 1
            }
            let work = queue[head]
            head += 1
            if head == queue.count {
                queue.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 64 && head >= queue.count / 2 {
                queue.removeFirst(head)
                head = 0
            }
            condition.unlock()
            work()
            condition.lock()
        }
    }
}

/// Runs jobs on the worker pool and hands their results to `consume` in submission order,
/// always on the thread that owns the pipeline. At most `maxPending` results are
/// outstanding, which bounds the memory held by units in flight.
///
/// A job's error is rethrown on the owner thread when its result is due. While the owner
/// waits for a job no worker has picked up yet, it runs that job itself. A pipeline created
/// inside another pipeline's job, or with a one-thread budget, runs every job inline, so
/// nested use can never wait on the pool.
///
/// Jobs may still be running when a pipeline is dropped; `close()` (also called on deinit)
/// waits for them, so a job never outlives the buffers of the stream that owns it.
final class OrderedPipeline<T> {
    private final class Slot {
        var job: (() throws -> T)?
        var result: Result<T, Error>?
        var claimed = false
        init(_ job: @escaping () throws -> T) { self.job = job }
    }

    private let consume: (T) throws -> Void
    private let maxPending: Int
    private let condition = NSCondition()
    private var slots: [Slot] = []
    private var head = 0

    /// True when jobs run on the calling thread inside `submit`.
    let isInline: Bool

    init(maxPending: Int = 0, consume: @escaping (T) throws -> Void) {
        self.consume = consume
        let threads = EngineThreads.count
        isInline = threads <= 1 || EngineThreads.insideJob
        self.maxPending = maxPending > 0 ? maxPending : threads * 2
    }

    deinit { close() }

    /// Results not yet handed to the consumer.
    var pending: Int { slots.count - head }

    /// Queues a job. Blocks while `maxPending` results are outstanding, and delivers every
    /// result that is already complete.
    func submit(_ job: @escaping () throws -> T) throws {
        if isInline {
            try consume(try job())
            return
        }
        while pending >= maxPending { try consume(try take()) }
        enqueue(job)
        try tryDrain()
    }

    // Pull mode for independent ZIP reads. The owner bounds the number and
    // total size of queued units and requests a result only when needed.
    func enqueue(_ job: @escaping () throws -> T) {
        precondition(!isInline && pending < maxPending)
        let slot = Slot(job)
        slots.append(slot)
        let condition = self.condition
        WorkerPool.shared.submit {
            condition.lock()
            guard !slot.claimed, let job = slot.job else {
                condition.unlock()
                return
            }
            slot.claimed = true
            slot.job = nil
            condition.unlock()
            let result = Result { try EngineThreads.runJob(job) }
            condition.lock()
            slot.result = result
            condition.broadcast()
            condition.unlock()
        }
    }

    /// Delivers the results that are ready, in order, without waiting.
    func tryDrain() throws {
        while head < slots.count {
            condition.lock()
            let ready = slots[head].result != nil
            condition.unlock()
            if !ready { return }
            try consume(try take())
        }
    }

    /// Waits for and delivers everything submitted so far.
    func drain() throws {
        while head < slots.count { try consume(try take()) }
    }

    /// Waits for jobs still in flight; their results and errors are dropped.
    func close() {
        while head < slots.count { _ = try? take() }
    }

    func take() throws -> T {
        let slot = slots[head]
        head += 1
        if head == slots.count {
            slots.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= maxPending {
            slots.removeFirst(head)
            head = 0
        }
        condition.lock()
        if !slot.claimed, let job = slot.job {
            // No worker has started it: do it here instead of waiting.
            slot.claimed = true
            slot.job = nil
            condition.unlock()
            return try EngineThreads.runJob(job)
        }
        while slot.result == nil { condition.wait() }
        let result = slot.result!
        // A busy producer may never empty the queue. Release this block now.
        slot.result = nil
        condition.unlock()
        return try result.get()
    }
}

/// Free list of scratch contexts (hash tables, symbol buffers ...) shared by all streams of
/// one codec, so thousands of short streams do not each allocate and clear their tables.
final class ContextPool<T: AnyObject> {
    private let lock = NSLock()
    private var free: [T] = []
    private let make: () -> T
    private let capacity: Int

    init(capacity: Int = 0, make: @escaping () -> T) {
        self.make = make
        self.capacity = capacity > 0 ? capacity : 2 * max(1, min(32, ProcessInfo.processInfo.activeProcessorCount)) + 2
    }

    func rent() -> T {
        lock.lock()
        let context = free.popLast()
        lock.unlock()
        return context ?? make()
    }

    func giveBack(_ context: T) {
        lock.lock()
        if free.count < capacity { free.append(context) }
        lock.unlock()
    }
}
