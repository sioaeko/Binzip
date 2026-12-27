// SPDX-License-Identifier: MIT
// BinzipEngine - bounded block scheduling shared by the Deflate and LZMA2 writers.

/// A worker owns its input and returns a byte-aligned fragment. Only the calling thread
/// touches the output or its filters. Block boundaries never depend on write sizes.
final class BlockEncoder: WriteStream {
    struct Block {
        let bytes: [UInt8]
        let history: [[UInt8]]
        var historyLength: Int { (history.first?.count ?? 0) * history.count }
        let last: Bool
    }

    private let unit: Int
    private let historySize: Int
    private let encode: (Block) throws -> [UInt8]
    private let output: WriteStream
    private let jobs: OrderedPipeline<[UInt8]>
    private var input = [UInt8]()
    private var history = [[UInt8]]()
    private var closed = false

    init(output: WriteStream, unit: Int, historySize: Int, parallelism: Int,
         encode: @escaping (Block) throws -> [UInt8]) {
        self.output = output
        self.unit = unit
        self.historySize = historySize
        self.encode = encode
        jobs = OrderedPipeline(maxPending: min(EngineThreads.count, parallelism)) { try output.write($0) }
    }

    func write(_ buffer: UnsafeRawBufferPointer) throws {
        guard !closed else { throw ArchiveError(.invalidArgument, "encoder already finished") }
        var offset = 0
        while offset < buffer.count {
            // Hold a full final unit until there is another byte. No empty sentinel block.
            if input.count == unit { try submit(last: false) }
            let n = min(buffer.count - offset, unit - input.count)
            if n >= 128 * 1024 && input.capacity < unit { input.reserveCapacity(unit) }
            input.append(contentsOf: buffer[offset..<(offset + n)])
            offset += n
        }
    }

    private func submit(last: Bool) throws {
        let block = Block(bytes: input, history: history, last: last)
        input = []
        if last || historySize == 0 {
            history = []
        } else if historySize < unit {
            history = [Array(block.bytes.suffix(historySize))]
        } else {
            // Retain preceding units by reference, without copying a large dictionary.
            history = Array(history.suffix(historySize / unit - 1)) + [block.bytes]
        }
        let encode = self.encode
        if last && jobs.pending == 0 {
            try output.write(encode(block))
        } else {
            try jobs.submit { try encode(block) }
        }
    }

    func finish() throws {
        guard !closed else { return }
        closed = true
        defer { jobs.close() }
        try submit(last: true)
        try jobs.drain()
    }
}
