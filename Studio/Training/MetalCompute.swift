import Foundation
import Metal
import MetalPerformanceShaders

/// A capacity miss is local to one example. A GPU fault disables Metal for
/// the job. Cancellation, invalid data and numerical failures never retry.
enum MetalTrainingError: Error {
    case capacity, device, shape
}

final class MetalMath {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipelines: [String: MTLComputePipelineState]
    let scratchLimit: Int
    let weightLimit: Int

    init?(qwen: Bool = false) {
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
              device.supportsFamily(.apple7), let queue = device.makeCommandQueue() else { return nil }
        let options = MTLCompileOptions()
        options.mathMode = .safe
        let source = TrainingShaders.source + (qwen ? "\n" + TrainingShaders.delta : "")
        guard let library = try? device.makeLibrary(source: source, options: options) else { return nil }
        var shaders = [String: MTLComputePipelineState]()
        for name in library.functionNames {
            guard let function = library.makeFunction(name: name),
                  let shader = try? device.makeComputePipelineState(function: function),
                  shader.threadExecutionWidth == 32, shader.maxTotalThreadsPerThreadgroup >= 256 else { return nil }
            shaders[name] = shader
        }
        self.device = device
        self.queue = queue
        pipelines = shaders
        let gib = 1 << 30
        let budget = min(Int(device.recommendedMaxWorkingSetSize), Int(ProcessInfo.processInfo.physicalMemory / 2))
        weightLimit = qwen ? min(5 * gib, budget / 2) : min(3 * gib, budget / 3)
        scratchLimit = min(4 * gib, budget / 3)
    }

    /// Qwen's vocabulary alone can occupy more than 2 GiB. Dequantize it
    /// directly into the shared buffer in small tiles, without a second copy.
    func uploadOutput(_ head: LoRAHead) throws -> MetalMatrix {
        let h = head.hiddenSize, rows = head.vocabularySize
        if head.outputReader == nil { return try upload(head.output, columns: h) }
        let bytes = h * rows * 4
        guard bytes <= min(device.maxBufferLength, weightLimit),
              let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw MetalTrainingError.capacity
        }
        for start in stride(from: 0, to: rows, by: 2048) {
            try Task.checkCancellation()
            let range = start..<min(rows, start + 2048)
            try head.withOutput(range) { src in
                buffer.contents().advanced(by: start * h * 4).copyMemory(from: src, byteCount: range.count * h * 4)
            }
        }
        return MetalMatrix(buffer, rows, h)
    }

    func upload<T>(_ values: [T], columns: Int) throws -> MetalMatrix {
        guard MemoryLayout<T>.stride == 4, columns > 0, !values.isEmpty,
              values.count.isMultiple(of: columns) else { throw MetalTrainingError.shape }
        return try values.withUnsafeBytes { bytes in
            guard bytes.count <= device.maxBufferLength, let src = bytes.baseAddress,
                  let buffer = device.makeBuffer(bytes: src, length: bytes.count, options: .storageModeShared)
            else { throw MetalTrainingError.capacity }
            return MetalMatrix(buffer, values.count / columns, columns)
        }
    }
}

/// Scratch storage only re-enters this command's free list after its last
/// encoded use. Tracked Metal resources serialize aliasing on the same queue.
/// CPU uploads never use the free list as commands have not been submitted yet.
private final class MetalScratch {
    var free = [MTLBuffer]()
    var bytes = 0
}

final class MetalMatrix {
    let buffer: MTLBuffer
    let rows: Int
    let cols: Int
    let offset: Int
    var count: Int { rows * cols }
    private let owner: MetalScratch?
    // Keep the entire allocation out of the scratch pool until all views die.
    private let parent: MetalMatrix?

    fileprivate init(_ buffer: MTLBuffer, _ rows: Int, _ cols: Int, _ owner: MetalScratch? = nil) {
        self.buffer = buffer
        self.rows = rows
        self.cols = cols
        self.owner = owner
        offset = 0
        parent = nil
    }

    private init(_ source: MetalMatrix, range: Range<Int>) {
        parent = source
        owner = nil
        buffer = source.buffer
        cols = source.cols
        rows = range.count
        offset = source.offset + range.lowerBound * cols * 4
    }

    func slice(_ range: Range<Int>) throws -> MetalMatrix {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= rows else { throw MetalTrainingError.shape }
        return range.count == rows ? self : MetalMatrix(self, range: range)
    }

    func slice(_ index: Int, of parts: Int) throws -> MetalMatrix {
        guard parts > 0, (0..<parts).contains(index), rows.isMultiple(of: parts) else {
            throw MetalTrainingError.shape
        }
        let length = rows / parts
        return try slice((index * length)..<((index + 1) * length))
    }

    deinit { owner?.free.append(buffer) }

    func read() -> [Float] {
        Array(UnsafeBufferPointer(start: buffer.contents().advanced(by: offset).assumingMemoryBound(to: Float.self), count: count))
    }

    fileprivate func view(batch: Int) -> MPSMatrix {
        let d = MPSMatrixDescriptor(rows: rows / batch, columns: cols, matrices: batch, rowBytes: cols * 4,
                                    matrixBytes: count / batch * 4, dataType: .float32)
        return MPSMatrix(buffer: buffer, offset: offset, descriptor: d)
    }
}

/// One forward/backward pass, with a single synchronization before Swift
/// consumes losses and low-rank gradients. No intermediate Array<Float> copies.
final class MetalBatch {
    typealias Matrix = MetalMatrix
    let math: MetalMath
    private let command: MTLCommandBuffer
    private let pool = MetalScratch()

    init(_ math: MetalMath) throws {
        self.math = math
        guard let buffer = math.queue.makeCommandBuffer() else { throw MetalTrainingError.device }
        command = buffer
    }

    func finish() throws {
        try Task.checkCancellation()
        command.commit()
        command.waitUntilCompleted()
        try Task.checkCancellation()
        guard command.status == .completed else { throw MetalTrainingError.device }
    }

    func empty(_ rows: Int, _ cols: Int) throws -> Matrix {
        guard rows > 0, cols > 0, rows <= math.scratchLimit / 4 / cols else { throw MetalTrainingError.capacity }
        let bytes = rows * cols * 4
        if let i = pool.free.indices.filter({ (bytes...max(65536, 2 * bytes)).contains(pool.free[$0].length) })
            .min(by: { pool.free[$0].length < pool.free[$1].length }) {
            return Matrix(pool.free.remove(at: i), rows, cols, pool)
        }
        guard bytes <= math.device.maxBufferLength, pool.bytes + bytes <= math.scratchLimit,
              let b = math.device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw MetalTrainingError.capacity
        }
        pool.bytes += b.length
        return Matrix(b, rows, cols, pool)
    }

    func resize(_ x: Matrix, rows: Int, fromEnd: Bool = true) throws -> Matrix {
        if rows == x.rows { return x }
        let y = try empty(rows, x.cols)
        guard let blit = command.makeBlitCommandEncoder() else { throw MetalTrainingError.device }
        let copied = min(x.count, y.count) * 4
        let bias = fromEnd ? y.count * 4 - copied : 0
        if y.count > x.count {
            let start = fromEnd ? 0 : copied
            blit.fill(buffer: y.buffer, range: start..<(start + y.count * 4 - copied), value: 0)
        }
        blit.copy(from: x.buffer, sourceOffset: x.offset + (fromEnd ? x.count * 4 - copied : 0),
                  to: y.buffer, destinationOffset: bias, size: copied)
        blit.endEncoding()
        return y
    }

    func select(_ x: Matrix, positions: [Int], span: Int, reverse: Bool) throws -> Matrix {
        let out = try empty(reverse ? span : positions.count, x.cols)
        guard let blit = command.makeBlitCommandEncoder() else { throw MetalTrainingError.device }
        if reverse { blit.fill(buffer: out.buffer, range: 0..<(out.count * 4), value: 0) }
        let stride = x.cols * 4
        for (i,p) in positions.enumerated() {
            blit.copy(from: x.buffer, sourceOffset: x.offset + (reverse ? i : p) * stride,
                      to: out.buffer, destinationOffset: (reverse ? p : i) * stride, size: stride)
        }
        blit.endEncoding()
        return out
    }

    func kernel(_ name: String, _ tensors: [Matrix], _ params: [UInt32] = [],
                count: Int, grouped: Bool = false) throws {
        guard let pipeline = math.pipelines[name], let encoder = command.makeComputeCommandEncoder() else {
            throw MetalTrainingError.device
        }
        encoder.setComputePipelineState(pipeline)
        for (i,t) in tensors.enumerated() { encoder.setBuffer(t.buffer, offset: t.offset, index: i) }
        if !params.isEmpty {
            params.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 15) }
        }
        let grid = MTLSize(width: count, height: 1, depth: 1)
        let threads = MTLSize(width: 256, height: 1, depth: 1)
        if grouped { encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: threads) }
        else { encoder.dispatchThreads(grid, threadsPerThreadgroup: threads) }
        encoder.endEncoding()
    }

    func product(_ a: Matrix, _ b: Matrix, transA: Bool = false, transB: Bool = false,
                 batch: Int = 1, scale: Double = 1, into: Matrix? = nil, accumulate: Bool = false) throws -> Matrix {
        try Task.checkCancellation()
        guard batch > 0, a.rows.isMultiple(of: batch), b.rows.isMultiple(of: batch) else {
            throw MetalTrainingError.shape
        }
        let m = transA ? a.cols : a.rows / batch
        let k = transA ? a.rows / batch : a.cols
        let n = transB ? b.rows / batch : b.cols
        guard k == (transB ? b.cols : b.rows / batch), !accumulate || into != nil else { throw MetalTrainingError.shape }
        let out = try into ?? empty(batch * m, n)
        guard out.rows == batch * m, out.cols == n else { throw MetalTrainingError.shape }
        let gemm = MPSMatrixMultiplication(device: math.device, transposeLeft: transA, transposeRight: transB,
                                           resultRows: m, resultColumns: n, interiorColumns: k,
                                           alpha: scale, beta: accumulate ? 1 : 0)
        gemm.batchSize = batch
        gemm.encode(commandBuffer: command, leftMatrix: a.view(batch: batch), rightMatrix: b.view(batch: batch),
                    resultMatrix: out.view(batch: batch))
        return out
    }

    func add(_ a: Matrix, _ b: Matrix) throws -> Matrix {
        guard a.rows == b.rows, a.cols == b.cols else { throw MetalTrainingError.shape }
        let y = try empty(a.rows, a.cols)
        try kernel("add", [a,b,y], count: y.count)
        return y
    }
}
