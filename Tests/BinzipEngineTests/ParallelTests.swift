import XCTest
@testable import BinzipEngine

final class ParallelTests: XCTestCase {
    private func withThreads(_ count: Int, _ body: () throws -> Void) rethrows {
        let saved = EngineThreads.count
        EngineThreads.count = count
        defer { EngineThreads.count = saved }
        try body()
    }

    /// Takes a moment, so jobs finish in an order the pipeline has to undo.
    private func spin(_ rounds: Int) -> Int {
        Thread.sleep(forTimeInterval: Double(rounds % 7) * 0.0002)
        return rounds
    }

    private final class Counter {
        private let lock = NSLock()
        private var count = 0
        func add() {
            lock.lock()
            count += 1
            lock.unlock()
        }
        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    func testResultsArriveInSubmissionOrder() throws {
        for threads in [1, 2, 8] {
            try withThreads(threads) {
                var got: [Int] = []
                let owner = Thread.current
                let pipeline = OrderedPipeline<Int> { value in
                    XCTAssertTrue(Thread.current === owner)
                    got.append(value)
                }
                XCTAssertEqual(pipeline.isInline, threads == 1)
                for n in 0..<60 {
                    // Jobs take different times, so order must come from the pipeline, not from timing.
                    try pipeline.submit {
                        _ = self.spin(60 - n)
                        return n
                    }
                }
                try pipeline.drain()
                XCTAssertEqual(got, Array(0..<60), "threads \(threads)")
                XCTAssertEqual(pipeline.pending, 0)
            }
        }
    }

    func testPendingResultsAreBounded() throws {
        try withThreads(8) {
            var delivered = 0, worst = 0
            let pipeline = OrderedPipeline<Int>(maxPending: 3) { _ in delivered += 1 }
            for submitted in 1...100 {
                try pipeline.submit {
                    _ = self.spin(submitted)
                    return 0
                }
                worst = max(worst, submitted - delivered)
            }
            try pipeline.drain()
            XCTAssertEqual(delivered, 100)
            XCTAssertTrue((1...3).contains(worst), "\(worst)")
        }
    }

    func testJobErrorSurfacesInOrderOnTheOwner() throws {
        try withThreads(4) {
            var got: [Int] = []
            let pipeline = OrderedPipeline<Int> { got.append($0) }
            XCTAssertThrowsError(try {
                for n in 0..<50 {
                    try pipeline.submit {
                        if n == 20 { throw ArchiveError.corrupt("job 20") }
                        return n
                    }
                }
                try pipeline.drain()
            }()) { error in
                XCTAssertEqual((error as? ArchiveError)?.code, .corrupted)
            }
            XCTAssertEqual(got, Array(0..<20))
        }
    }

    func testCloseWaitsForJobsInFlight() throws {
        try withThreads(4) {
            let finished = Counter()
            let pipeline = OrderedPipeline<Int> { _ in }
            for _ in 0..<6 {
                try pipeline.submit {
                    Thread.sleep(forTimeInterval: 0.03)
                    finished.add()
                    return 0
                }
            }
            pipeline.close()
            XCTAssertEqual(finished.value, 6)
        }
    }

    func testNestedPipelineRunsInline() throws {
        try withThreads(4) {
            var inner: [Bool] = []
            let outer = OrderedPipeline<Bool> { inner.append($0) }
            for _ in 0..<8 {
                try outer.submit {
                    let thread = Thread.current
                    var sameThread = true
                    let nested = OrderedPipeline<Int> { _ in }
                    for k in 0..<4 {
                        try nested.submit {
                            if Thread.current !== thread { sameThread = false }
                            return k
                        }
                    }
                    return nested.isInline && sameThread
                }
            }
            try outer.drain()
            XCTAssertEqual(inner, [Bool](repeating: true, count: 8))
        }
    }

    func testManyPipelinesAtOnce() throws {
        try withThreads(8) {
            let group = DispatchGroup()
            let failures = Counter()
            for seed in 0..<8 {
                group.enter()
                Thread.detachNewThread {
                    defer { group.leave() }
                    var got: [Int] = []
                    let pipeline = OrderedPipeline<Int> { got.append($0) }
                    do {
                        for n in 0..<60 {
                            try pipeline.submit {
                                _ = self.spin(n &* 37 &+ seed)
                                return n
                            }
                        }
                        try pipeline.drain()
                    } catch {
                        got = []
                    }
                    if got != Array(0..<60) { failures.add() }
                }
            }
            group.wait()
            XCTAssertEqual(failures.value, 0)
        }
    }

    func testContextPoolReusesAndCapsItsFreeList() {
        final class Box {}
        var made = 0
        let pool = ContextPool<Box>(capacity: 2) {
            made += 1
            return Box()
        }
        let a = pool.rent(), b = pool.rent(), c = pool.rent()
        pool.giveBack(a)
        pool.giveBack(b)
        pool.giveBack(c) // over capacity: dropped
        XCTAssertEqual(made, 3)
        XCTAssertTrue(pool.rent() === b)
        XCTAssertTrue(pool.rent() === a)
        XCTAssertFalse(pool.rent() === c)
        XCTAssertEqual(made, 4)
    }

    func testCRC32CombineMatchesOnePass() {
        let data = TestData.random(300_007)
        let whole = CRC32.checksum(data)
        for split in [0, 1, 7, 8, 255, 65536, 150_000, 300_006, 300_007] {
            let a = CRC32.checksum(Array(data[..<split]))
            let b = CRC32.checksum(Array(data[split...]))
            XCTAssertEqual(CRC32.combine(a, b, lengthB: Int64(data.count - split)), whole, "split \(split)")
        }
        // Folding many units in order, as the parallel writers do.
        var folded: UInt32 = 0
        var offset = 0
        while offset < data.count {
            let n = min(4099, data.count - offset)
            folded = CRC32.combine(folded, CRC32.checksum(Array(data[offset..<offset + n])), lengthB: Int64(n))
            offset += n
        }
        XCTAssertEqual(folded, whole)
    }
}
