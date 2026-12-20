import Accelerate
import Foundation

/// Qwen3.5 gated delta attention over one sequence with zero initial state.
/// Inputs and outputs are flattened token rows in GGUF projection order.
struct DeltaNet {
    private let qkv: [Float]
    private let gate: [Float]
    private let alpha: [Float]
    private let beta: [Float]
    private let rows: Int
    private let keyHeads: Int
    private let valueHeads: Int
    private let dimension: Int
    private let kernel: Int
    private let convolution: [Float]
    private let decay: [Float]
    private let bias: [Float]
    private let norm: [Float]
    private let epsilon: Float
    private let keyWidth: Int
    private let valueWidth: Int
    private let channels: Int
    let output: [Float]

    init(qkv: [Float], gate: [Float], alpha: [Float], beta: [Float], rows: Int, keyHeads: Int,
         valueHeads: Int, dimension: Int, kernel: Int, convolution: [Float], decay: [Float],
         bias: [Float], norm: [Float], epsilon: Float) throws {
        guard rows > 0, (1...65_536).contains(keyHeads), (1...65_536).contains(valueHeads),
              valueHeads.isMultiple(of: keyHeads), (1...1024).contains(dimension), (1...32).contains(kernel),
              epsilon.isFinite, epsilon > 0 else {
            throw SuperGemError("Несовместимые параметры рекуррентного блока Qwen3.5.")
        }
        let keyWidth = keyHeads * dimension
        let valueWidth = valueHeads * dimension
        let channels = 2 * keyWidth + valueWidth
        // Quotient checks avoid calculating untrusted rows * width.
        guard qkv.count.isMultiple(of: channels), qkv.count / channels == rows,
              gate.count.isMultiple(of: valueWidth), gate.count / valueWidth == rows,
              alpha.count.isMultiple(of: valueHeads), alpha.count / valueHeads == rows, beta.count == alpha.count,
              convolution.count == kernel * channels, decay.count == valueHeads,
              decay.allSatisfy({ $0.isFinite && $0 <= 0 }), bias.count == valueHeads, norm.count == dimension else {
            throw SuperGemError("Несовместимые размеры тензоров рекуррентного блока Qwen3.5.")
        }
        self.qkv = qkv
        self.gate = gate
        self.alpha = alpha
        self.beta = beta
        self.rows = rows
        self.keyHeads = keyHeads
        self.valueHeads = valueHeads
        self.dimension = dimension
        self.kernel = kernel
        self.convolution = convolution
        self.decay = decay
        self.bias = bias
        self.norm = norm
        self.epsilon = epsilon
        self.keyWidth = keyWidth
        self.valueWidth = valueWidth
        self.channels = channels

        let projections = try Self.prepare(qkv, rows: rows, channels: channels, keyWidth: keyWidth,
                                           dimension: dimension, kernel: kernel, weights: convolution, epsilon: epsilon,
                                           derivatives: false).normalized
        let queryScale = 1 / sqrtf(Float(dimension))
        var result = [Float](repeating: 0, count: gate.count)
        try projections.withUnsafeBufferPointer { buffer in
            let inputs = buffer.baseAddress!
            for head in 0..<valueHeads {
                try Task.checkCancellation()
                let offsets = HeadOffsets(head: head, keyHeads: keyHeads, dimension: dimension, keyWidth: keyWidth)
                var state = [Float](repeating: 0, count: dimension * dimension)
                var residual = [Float](repeating: 0, count: dimension)
                var delta = residual
                var core = residual
                for row in 0..<rows {
                    if row.isMultiple(of: 64) { try Task.checkCancellation() }
                    let rowInputs = inputs + row * channels
                    let scalarIndex = row * valueHeads + head
                    let retention = Self.retention(alpha[scalarIndex] + bias[head], decay[head])
                    let mixing = Self.sigmoid(beta[scalarIndex])
                    Self.advance(&state, rowInputs + offsets.key, rowInputs + offsets.value,
                                 retention, mixing, dimension, residual: &residual, delta: &delta)
                    Self.project(state, rowInputs + offsets.query, dimension, queryScale, into: &core)
                    let inverseRMS = Self.inverseRMS(core, epsilon: epsilon)
                    let base = row * valueWidth + offsets.output
                    for column in 0..<dimension {
                        let index = base + column
                        result[index] = (core[column] * inverseRMS * norm[column]) * Self.silu(gate[index])
                    }
                }
            }
        }
        output = result
    }

    func backward(_ gradient: [Float]) throws -> (qkv: [Float], gate: [Float], alpha: [Float], beta: [Float]) {
        guard gradient.count == output.count else {
            throw SuperGemError("Несовместимый градиент рекуррентного блока Qwen3.5.")
        }

        let projections = try Self.prepare(qkv, rows: rows, channels: channels, keyWidth: keyWidth,
                                           dimension: dimension, kernel: kernel, weights: convolution, epsilon: epsilon,
                                           derivatives: true)
        var projectionGradient = [Float](repeating: 0, count: qkv.count)
        var gateGradient = [Float](repeating: 0, count: gate.count)
        var alphaGradient = [Float](repeating: 0, count: alpha.count)
        var betaGradient = alphaGradient
        let queryScale = 1 / sqrtf(Float(dimension))
        let matrixSize = dimension * dimension
        let vectorSize = Int32(dimension)
        // Process heads independently. Only the current head's checkpoints and one
        // replay chunk are live, with O(sqrt(rows) * dimension²) state space.
        let chunkSize = max(1, Int(sqrt(Double(rows)).rounded(.up)))
        try projections.normalized.withUnsafeBufferPointer { buffer in
            let inputs = buffer.baseAddress!
            for head in 0..<valueHeads {
                try Task.checkCancellation()
                let offsets = HeadOffsets(head: head, keyHeads: keyHeads, dimension: dimension, keyWidth: keyWidth)
                let initialState = [Float](repeating: 0, count: matrixSize)
                var state = initialState
                var stateGradient = initialState
                var residual = [Float](repeating: 0, count: dimension)
                var delta = residual
                var core = residual
                var start = 0
                var checkpoints: [[Float]] = []
                while start < rows {
                    try Task.checkCancellation()
                    checkpoints.append(state)
                    // Only the start-of-chunk state is needed for the final chunk.
                    guard rows - start > chunkSize else { break }
                    for row in start..<(start + chunkSize) {
                        let rowInputs = inputs + row * channels
                        let scalarIndex = row * valueHeads + head
                        Self.advance(&state, rowInputs + offsets.key, rowInputs + offsets.value,
                                     Self.retention(alpha[scalarIndex] + bias[head], decay[head]),
                                     Self.sigmoid(beta[scalarIndex]), dimension, residual: &residual, delta: &delta)
                    }
                    start += chunkSize
                }

                var coreGradient = residual
                var queryGradient = residual
                var keyGradient = residual
                var deltaGradient = residual
                for chunk in checkpoints.indices.reversed() {
                    try Task.checkCancellation()
                    let first = chunk * chunkSize
                    let length = min(chunkSize, rows - first)
                    state = checkpoints.removeLast()
                    var states = [state]
                    states.reserveCapacity(length + 1)
                    for row in first..<(first + length) {
                        let rowInputs = inputs + row * channels
                        let scalarIndex = row * valueHeads + head
                        Self.advance(&state, rowInputs + offsets.key, rowInputs + offsets.value,
                                     Self.retention(alpha[scalarIndex] + bias[head], decay[head]),
                                     Self.sigmoid(beta[scalarIndex]), dimension, residual: &residual, delta: &delta)
                        states.append(state)
                    }
                    for local in (0..<length).reversed() {
                        let row = first + local
                        let projectionBase = row * channels
                        let query = inputs + projectionBase + offsets.query
                        let key = inputs + projectionBase + offsets.key
                        let value = inputs + projectionBase + offsets.value
                        let scalarIndex = row * valueHeads + head
                        let biasedAlpha = alpha[scalarIndex] + bias[head]
                        let retention = Self.retention(biasedAlpha, decay[head])
                        let mixing = Self.sigmoid(beta[scalarIndex])
                        let base = row * valueWidth + offsets.output
                        Self.project(states[local + 1], query, dimension, queryScale, into: &core)
                        let inverseRMS = Self.inverseRMS(core, epsilon: epsilon)
                        var dot: Float = 0
                        for column in 0..<dimension {
                            let index = base + column
                            coreGradient[column] = gradient[index] * norm[column] * Self.silu(gate[index])
                            gateGradient[index] = gradient[index] * core[column] * inverseRMS * norm[column] *
                                Self.siluSlope(gate[index])
                            dot += coreGradient[column] * core[column]
                        }
                        let rmsCorrection = dot * inverseRMS * inverseRMS / Float(dimension)
                        for column in 0..<dimension {
                            coreGradient[column] = (coreGradient[column] - core[column] * rmsCorrection) * inverseRMS
                        }

                        let previous = states[local]
                        Self.innovation(previous, key, value, retention, mixing, dimension,
                                        residual: &residual, delta: &delta)
                        // core = scale * state * query
                        cblas_sgemv(CblasRowMajor, CblasTrans, vectorSize, vectorSize, queryScale,
                                    states[local + 1], vectorSize, coreGradient, 1, 0, &queryGradient, 1)
                        cblas_sger(CblasRowMajor, vectorSize, vectorSize, queryScale, coreGradient, 1, query, 1,
                                   &stateGradient, vectorSize)
                        // state = retention * previous + outer(delta, key)
                        Self.project(stateGradient, key, dimension, 1, into: &deltaGradient)
                        cblas_sgemv(CblasRowMajor, CblasTrans, vectorSize, vectorSize, 1,
                                    stateGradient, vectorSize, delta, 1, 0, &keyGradient, 1)

                        // delta = mixing * (value - retention * previous * key)
                        var mixingGradient: Float = 0
                        for column in 0..<dimension {
                            mixingGradient += deltaGradient[column] * residual[column]
                            deltaGradient[column] *= mixing
                            projectionGradient[projectionBase + offsets.value + column] = deltaGradient[column]
                        }
                        cblas_sgemv(CblasRowMajor, CblasTrans, vectorSize, vectorSize, -retention,
                                    previous, vectorSize, deltaGradient, 1, 1, &keyGradient, 1)
                        cblas_sger(CblasRowMajor, vectorSize, vectorSize, -1, deltaGradient, 1, key, 1,
                                   &stateGradient, vectorSize)
                        let retentionGradient = cblas_sdot(Int32(matrixSize), previous, 1, stateGradient, 1)
                        cblas_sscal(Int32(matrixSize), retention, &stateGradient, 1)
                        alphaGradient[scalarIndex] = retentionGradient * retention * decay[head] * Self.sigmoid(biasedAlpha)
                        betaGradient[scalarIndex] = mixingGradient * mixing * (1 - mixing)
                        for column in 0..<dimension {
                            projectionGradient[projectionBase + offsets.query + column] += queryGradient[column]
                            projectionGradient[projectionBase + offsets.key + column] += keyGradient[column]
                        }
                    }
                }
            }
        }

        var qkvGradient = [Float](repeating: 0, count: qkv.count)
        for row in 0..<rows {
            if row.isMultiple(of: 64) { try Task.checkCancellation() }
            let base = row * channels
            for head in 0..<(2 * keyHeads) {
                let headBase = base + head * dimension
                var dot: Float = 0
                for column in 0..<dimension {
                    let index = headBase + column
                    dot += projectionGradient[index] * projections.normalized[index]
                }
                let inverse = projections.inverseL2[row * 2 * keyHeads + head]
                for column in 0..<dimension {
                    let index = headBase + column
                    projectionGradient[index] = inverse *
                        (projectionGradient[index] - projections.normalized[index] * dot)
                }
            }
            let firstTap = max(0, kernel - 1 - row)
            for channel in 0..<channels {
                let index = base + channel
                let rawGradient = projectionGradient[index] * projections.slope[index]
                for tap in firstTap..<kernel {
                    let source = row - (kernel - 1 - tap)
                    qkvGradient[source * channels + channel] += rawGradient * convolution[channel * kernel + tap]
                }
            }
        }
        return (qkvGradient, gateGradient, alphaGradient, betaGradient)
    }

    private struct HeadOffsets {
        let query: Int
        let key: Int
        let value: Int
        let output: Int

        init(head: Int, keyHeads: Int, dimension: Int, keyWidth: Int) {
            // GGML repeats the Q/K groups cyclically for the value heads.
            query = (head % keyHeads) * dimension
            key = keyWidth + query
            output = head * dimension
            value = 2 * keyWidth + output
        }
    }

    private static func prepare(_ qkv: [Float], rows: Int, channels: Int, keyWidth: Int, dimension: Int,
                                kernel: Int, weights: [Float], epsilon: Float, derivatives: Bool) throws
        -> (normalized: [Float], slope: [Float], inverseL2: [Float]) {
        let normalizationHeads = 2 * keyWidth / dimension
        var normalized = [Float](repeating: 0, count: qkv.count)
        var slope = [Float](repeating: 0, count: derivatives ? qkv.count : 0)
        var inverseL2 = [Float](repeating: 0, count: derivatives ? rows * normalizationHeads : 0)
        for row in 0..<rows {
            if row.isMultiple(of: 64) { try Task.checkCancellation() }
            let base = row * channels
            let firstTap = max(0, kernel - 1 - row)
            // GGUF stores kernel taps contiguously within each channel, oldest first.
            for channel in 0..<channels {
                var sum: Float = 0
                for tap in firstTap..<kernel {
                    let source = row - (kernel - 1 - tap)
                    sum += qkv[source * channels + channel] * weights[channel * kernel + tap]
                }
                let activation = silu(sum)
                normalized[base + channel] = activation
                if derivatives { slope[base + channel] = siluSlope(sum) }
            }
            for head in 0..<normalizationHeads {
                let first = base + head * dimension
                var sum: Float = 0
                for index in first..<(first + dimension) { sum += normalized[index] * normalized[index] }
                let inverse = 1 / sqrtf(sum + epsilon)
                if derivatives { inverseL2[row * normalizationHeads + head] = inverse }
                for index in first..<(first + dimension) { normalized[index] *= inverse }
            }
        }
        return (normalized, slope, inverseL2)
    }

    private static func advance(_ state: inout [Float], _ key: UnsafePointer<Float>,
                                _ value: UnsafePointer<Float>, _ retention: Float, _ mixing: Float,
                                _ dimension: Int, residual: inout [Float], delta: inout [Float]) {
        innovation(state, key, value, retention, mixing, dimension, residual: &residual, delta: &delta)
        let size = Int32(dimension)
        cblas_sscal(size * size, retention, &state, 1)
        cblas_sger(CblasRowMajor, size, size, 1, delta, 1, key, 1, &state, size)
    }

    private static func innovation(_ previous: [Float], _ key: UnsafePointer<Float>, _ value: UnsafePointer<Float>,
                                   _ retention: Float, _ mixing: Float, _ dimension: Int,
                                   residual: inout [Float], delta: inout [Float]) {
        project(previous, key, dimension, retention, into: &residual)
        for column in 0..<dimension {
            residual[column] = value[column] - residual[column]
            delta[column] = mixing * residual[column]
        }
    }

    private static func project(_ state: [Float], _ vector: UnsafePointer<Float>, _ dimension: Int,
                                _ scale: Float, into result: inout [Float]) {
        let size = Int32(dimension)
        cblas_sgemv(CblasRowMajor, CblasNoTrans, size, size, scale, state, size, vector, 1, 0, &result, 1)
    }

    private static func sigmoid(_ value: Float) -> Float {
        let exponential = expf(-abs(value))
        return value >= 0 ? 1 / (1 + exponential) : exponential / (1 + exponential)
    }

    private static func silu(_ value: Float) -> Float {
        value * sigmoid(value)
    }

    private static func siluSlope(_ value: Float) -> Float {
        let probability = sigmoid(value)
        return probability * (1 + value * (1 - probability))
    }

    private static func retention(_ alpha: Float, _ decay: Float) -> Float {
        let softplus = max(0, alpha) + log1pf(expf(-abs(alpha)))
        return expf(decay * softplus)
    }

    private static func inverseRMS(_ values: [Float], epsilon: Float) -> Float {
        var squares: Float = 0
        for value in values { squares += value * value }
        return 1 / sqrtf(squares / Float(values.count) + epsilon)
    }
}
