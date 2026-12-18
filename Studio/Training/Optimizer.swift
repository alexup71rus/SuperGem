import Accelerate
import Foundation

struct LoRAFeatures: Sendable {
    let count: Int
    let inputs: [Float]
    let projected: [Float]
    let residuals: [Float]
    let targets: [Int32]
    // In a two-block batch, each contiguous span includes its own convolution history.
    var positions: [Int] = []

    var byteCount: Int {
        (inputs.count + projected.count + residuals.count) * MemoryLayout<Float>.stride
            + targets.count * MemoryLayout<Int32>.stride + positions.count * MemoryLayout<Int>.stride
    }
}

struct LoRAHead: Sendable {
    typealias OutputReader = @Sendable (Range<Int>) throws -> [Float]

    let inputSize: Int
    let hiddenSize: Int
    let vocabularySize: Int
    let epsilon: Float
    let postNorm: [Float]?
    let finalNorm: [Float]
    let output: [Float]
    var tail: LoRATail?
    var outputReader: OutputReader? = nil
    var logitSoftcap: Float = 0
    var layerScale: Float = 1

    func withOutput<R>(_ rows: Range<Int>, _ consume: (UnsafePointer<Float>) throws -> R) throws -> R {
        if let outputReader {
            let block = try outputReader(rows)
            guard block.count == rows.count * hiddenSize else {
                throw SuperGemError("Не удалось прочитать все веса выходного слоя.")
            }
            return try block.withUnsafeBufferPointer { try consume($0.baseAddress!) }
        }
        return try output.withUnsafeBufferPointer { try consume($0.baseAddress! + rows.lowerBound * hiddenSize) }
    }
}

struct LoRAWeights {
    let a: [Float]
    let b: [Float]
    var previous: (a: [Float], b: [Float])? = nil
}

final class LoRAOptimizer {
    private static let vocabularyBlockSize = 2048
    private let head: LoRAHead
    private let rank: Int
    private let learningRate: Float
    private var inputProjection: AdamParameters
    private var outputProjection: AdamParameters
    private var previousA: AdamParameters?
    private var previousB: AdamParameters?
    private var iteration = 0

    var a: [Float] { inputProjection.values }
    var b: [Float] { outputProjection.values }
    var previous: (a: [Float], b: [Float])? {
        guard let previousA, let previousB else { return nil }
        return (previousA.values, previousB.values)
    }

    init(head: LoRAHead, rank: Int, learningRate: Float, seed: UInt64, weights: LoRAWeights? = nil) throws {
        guard let outputCount = Self.elementCount(head.vocabularySize, head.hiddenSize),
              let inputCount = Self.elementCount(rank, head.inputSize),
              let adapterOutputCount = Self.elementCount(head.hiddenSize, rank),
              head.outputReader == nil ? head.output.count == outputCount : head.output.isEmpty,
              head.logitSoftcap.isFinite, head.logitSoftcap >= 0,
              head.layerScale.isFinite, head.layerScale != 0,
              head.finalNorm.count == head.hiddenSize,
              head.postNorm.map({ $0.count == head.hiddenSize }) ?? true,
              head.epsilon.isFinite, head.epsilon > 0,
              learningRate.isFinite, learningRate > 0 else {
            throw SuperGemError("Некорректные размеры или параметры LoRA.")
        }
        try Self.checkFinite(head.output)
        try Self.checkFinite(head.finalNorm)
        if let postNorm = head.postNorm {
            try Self.checkFinite(postNorm)
        }

        self.head = head
        self.rank = rank
        self.learningRate = learningRate
        let previousCount: Int?
        if let tail = head.tail {
            try tail.check(hidden: head.hiddenSize, width: head.inputSize)
            guard let count = Self.elementCount(rank, tail.previousWidth) else {
                throw SuperGemError("Некорректные размеры параметров LoRA.")
            }
            previousCount = count
        } else {
            previousCount = nil
        }

        if let weights {
            guard weights.a.count == inputCount, weights.b.count == adapterOutputCount,
                  weights.previous?.a.count == previousCount,
                  weights.previous.map({ $0.b.count == adapterOutputCount }) ?? true else {
                throw SuperGemError("Размеры исходных весов LoRA не совпадают с параметрами обучения.")
            }
            try Self.checkFinite(weights.a)
            try Self.checkFinite(weights.b)
            inputProjection = AdamParameters(weights.a)
            outputProjection = AdamParameters(weights.b)
            if let previous = weights.previous {
                try Self.checkFinite(previous.a)
                try Self.checkFinite(previous.b)
                previousA = AdamParameters(previous.a)
                previousB = AdamParameters(previous.b)
            }
            return
        }

        var generator = SplitMix64(state: seed)
        let limit = 1 / sqrt(Float(head.inputSize))
        let initialA = (0..<inputCount).map { _ in
            (2 * generator.unitFloat() - 1) * limit
        }
        inputProjection = AdamParameters(initialA)
        outputProjection = AdamParameters([Float](repeating: 0, count: adapterOutputCount))
        if let tail = head.tail, let previousCount {
            let bound = 1 / sqrt(Float(tail.previousWidth))
            previousA = AdamParameters((0..<previousCount).map { _ in (2 * generator.unitFloat() - 1) * bound })
            previousB = AdamParameters([Float](repeating: 0, count: adapterOutputCount))
        }
    }

    /// Returns mean cross-entropy at the current parameters, before any update.
    func step(_ features: LoRAFeatures, training: Bool) throws -> Float {
        try step(features, training: training, referenceLogits: nil)
    }

    // Frozen model logits supervise reconstruction of the unadapted single-block head.
    func checkFrozenLogits(_ features: LoRAFeatures, referenceLogits: UnsafePointer<Float>) throws {
        guard head.tail == nil else { throw LocalEngineError.generation }
        _ = try step(features, training: false, referenceLogits: referenceLogits)
    }

    private func step(_ features: LoRAFeatures, training: Bool, referenceLogits: UnsafePointer<Float>?) throws -> Float {
        try Task.checkCancellation()
        let pass: TailPass?
        if let tail = head.tail, let previous {
            pass = try TailPass(weights: tail, source: features, hidden: head.hiddenSize, width: head.inputSize,
                                epsilon: head.epsilon, rank: rank, a: previous.a, b: previous.b)
        } else { pass = nil }
        let batch = pass?.output ?? features
        guard let inputCount = Self.elementCount(batch.count, head.inputSize),
              let hiddenCount = Self.elementCount(batch.count, head.hiddenSize),
              Self.elementCount(batch.count, rank) != nil,
              Self.elementCount(batch.count, min(head.vocabularySize, Self.vocabularyBlockSize)) != nil,
              batch.inputs.count == inputCount,
              batch.projected.count == hiddenCount,
              batch.residuals.count == hiddenCount,
              batch.targets.count == batch.count,
              batch.targets.allSatisfy({ $0 >= 0 && Int($0) < head.vocabularySize }) else {
            throw SuperGemError("Некорректные размеры пакета LoRA или номера токенов.")
        }
        try Self.checkFinite(batch.inputs)
        try Self.checkFinite(batch.projected)
        try Self.checkFinite(batch.residuals)

        let rows = batch.count
        let hiddenSize = head.hiddenSize
        let inputs = batch.inputs
        var bottleneck: [Float] = []
        var raw = batch.projected
        if referenceLogits == nil {
            bottleneck = Self.multiply(inputs, a, rows: rows, inner: head.inputSize, columns: rank, transposeRight: true)
            try Self.checkFinite(bottleneck)
            Self.multiplyAdd(bottleneck, b, into: &raw, rows: rows, inner: rank, columns: hiddenSize, transposeRight: true, beta: 1)
        }

        let post = try head.postNorm.map { _ in
            try RMSNormalization(raw, rows: rows, width: hiddenSize, epsilon: head.epsilon)
        }
        if let post, let weights = head.postNorm {
            raw = post.applying(weights, adding: batch.residuals)
        } else {
            for index in raw.indices {
                raw[index] += batch.residuals[index]
            }
        }
        if head.layerScale != 1 {
            for index in raw.indices { raw[index] *= head.layerScale }
        }
        let norm = try RMSNormalization(raw, rows: rows, width: hiddenSize, epsilon: head.epsilon)
        let hidden = norm.applying(head.finalNorm)
        try Self.checkFinite(hidden)
        let result = try crossEntropy(hidden, targets: batch.targets, training: training, referenceLogits: referenceLogits)
        guard let gradient = result.gradient else { return result.loss }

        var residualGradient = norm.backward(gradient, weights: head.finalNorm)
        if head.layerScale != 1 {
            for index in residualGradient.indices { residualGradient[index] *= head.layerScale }
        }
        var rawGradient = residualGradient
        if let post, let weights = head.postNorm {
            rawGradient = post.backward(rawGradient, weights: weights)
        }
        try Self.checkFinite(rawGradient)
        let gradientB = Self.multiply(rawGradient, bottleneck, rows: hiddenSize, inner: rows, columns: rank, transposeLeft: true)
        let bottleneckGradient = Self.multiply(rawGradient, b, rows: rows, inner: hiddenSize, columns: rank)
        let gradientA = Self.multiply(bottleneckGradient, inputs, rows: rank, inner: rows, columns: head.inputSize, transposeLeft: true)

        let update = AdamUpdate(iteration: iteration + 1, learningRate: learningRate)
        let nextA = try inputProjection.applying(gradientA, update: update)
        let nextB = try outputProjection.applying(gradientB, update: update)
        if let pass, let previousA, let previousB {
            // The earlier adapter sees both the residual and the full downstream
            // FFN path, including the current (not yet updated) last adapter.
            let gradients = try pass.backward(residual: residualGradient, down: rawGradient,
                                              compressed: bottleneckGradient, lastA: a)
            let nextPreviousA = try previousA.applying(gradients.a, update: update)
            let nextPreviousB = try previousB.applying(gradients.b, update: update)
            try Task.checkCancellation()
            self.previousA = nextPreviousA
            self.previousB = nextPreviousB
        } else { try Task.checkCancellation() }
        inputProjection = nextA
        outputProjection = nextB
        iteration += 1
        return result.loss
    }

    private func crossEntropy(_ hidden: [Float], targets: [Int32], training: Bool,
                              referenceLogits: UnsafePointer<Float>?) throws -> (loss: Float, gradient: [Float]?) {
        let rows = targets.count
        let hiddenSize = head.hiddenSize
        let vocabularySize = head.vocabularySize
        let weightRows = max(1, (32 * 1_048_576) / (MemoryLayout<Float>.stride * hiddenSize))
        let blockSize = min(vocabularySize, Self.vocabularyBlockSize, weightRows)
        let softcap = head.logitSoftcap
        let inverseSoftcap = softcap > 0 ? 1 / softcap : 0
        var logits = [Float](repeating: 0, count: rows * blockSize)
        var maximums = [Float](repeating: -.infinity, count: rows)
        var denominator = [Double](repeating: 0, count: rows)
        var targetLogits = [Float](repeating: 0, count: rows)
        var hiddenGradient = [Float](repeating: 0, count: training ? hidden.count : 0)
        var targetWeights = hiddenGradient
        var derivative = [Float](repeating: 1, count: training && softcap > 0 ? blockSize : 0)
        var targetDerivative = [Float](repeating: 1, count: rows)
        var squaredLogitError: Double = 0

        // Keep only one vocabulary block in memory. Carry each row's
        // normalizer and weighted output sum forward under a running maximum.
        for start in stride(from: 0, to: vocabularySize, by: blockSize) {
            try Task.checkCancellation()
            let columns = min(blockSize, vocabularySize - start)
            try head.withOutput(start..<(start + columns)) { weightBlock in
                var expCount = Int32(columns)
                try logits.withUnsafeMutableBufferPointer { buffer in
                    let block = buffer.baseAddress!
                    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(rows), Int32(columns), Int32(hiddenSize),
                                1, hidden, Int32(hiddenSize), weightBlock, Int32(hiddenSize), 0, block, Int32(columns))
                    try hiddenGradient.withUnsafeMutableBufferPointer { gradient in
                        for rowIndex in 0..<rows {
                            let row = block + rowIndex * columns
                            let target = Int(targets[rowIndex])
                            let hasTarget = target >= start && target < start + columns
                            if softcap > 0 {
                                for column in 0..<columns {
                                    guard row[column].isFinite else { throw Self.nonFiniteError() }
                                    let t = tanhf(row[column] * inverseSoftcap)
                                    row[column] = softcap * t
                                    if training { derivative[column] = (1 - t) * (1 + t) }
                                }
                            }
                            if let referenceLogits, rowIndex == 0 {
                                for column in 0..<columns {
                                    let difference = Double(row[column]) - Double(referenceLogits[start + column])
                                    squaredLogitError += difference * difference
                                }
                            }
                            var blockMaximum: Float = 0
                            var blockMinimum: Float = 0
                            vDSP_maxv(row, 1, &blockMaximum, vDSP_Length(columns))
                            vDSP_minv(row, 1, &blockMinimum, vDSP_Length(columns))
                            guard blockMaximum.isFinite, blockMinimum.isFinite else { throw Self.nonFiniteError() }

                            let oldMaximum = maximums[rowIndex]
                            let newMaximum = max(oldMaximum, blockMaximum)
                            if newMaximum != oldMaximum {
                                let correction = exp(Double(oldMaximum) - Double(newMaximum))
                                denominator[rowIndex] *= correction
                                if training, let base = gradient.baseAddress {
                                    let accumulator = base + rowIndex * hiddenSize
                                    var scale = Float(correction)
                                    vDSP_vsmul(accumulator, 1, &scale, accumulator, 1, vDSP_Length(hiddenSize))
                                }
                                maximums[rowIndex] = newMaximum
                            }

                            // Accumulate non-target terms separately so a very
                            // confident correct prediction retains its small loss and gradient.
                            if hasTarget {
                                let targetLogit = row[target - start]
                                guard targetLogit.isFinite else { throw Self.nonFiniteError() }
                                targetLogits[rowIndex] = targetLogit
                                row[target - start] = -.infinity
                                if training {
                                    if softcap > 0 { targetDerivative[rowIndex] = derivative[target - start] }
                                    let source = weightBlock + (target - start) * hiddenSize
                                    let offset = rowIndex * hiddenSize
                                    targetWeights.withUnsafeMutableBufferPointer {
                                        ($0.baseAddress! + offset).update(from: source, count: hiddenSize)
                                    }
                                }
                            }
                            var shift = -newMaximum
                            vDSP_vsadd(row, 1, &shift, row, 1, vDSP_Length(columns))
                            vvexpf(row, row, &expCount)
                            var blockSum: Float = 0
                            vDSP_sve(row, 1, &blockSum, vDSP_Length(columns))
                            guard blockSum.isFinite else { throw Self.nonFiniteError() }
                            denominator[rowIndex] += Double(blockSum)
                            if training && softcap > 0 {
                                vDSP_vmul(row, 1, derivative, 1, row, 1, vDSP_Length(columns))
                            }
                        }
                        if training, let base = gradient.baseAddress {
                            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(rows), Int32(hiddenSize), Int32(columns),
                                        1, block, Int32(columns), weightBlock, Int32(hiddenSize), 1, base, Int32(hiddenSize))
                        }
                    }
                }
            }

        }

        try Task.checkCancellation()
        // The unadapted replay must reproduce llama.cpp within the error
        // expected from dequantizing its weights and multiplying in F32.
        if referenceLogits != nil, !(squaredLogitError / Double(vocabularySize) <= 0.35 * 0.35) {
            throw SuperGemError("Выходной слой Studio не воспроизводит логиты базовой модели. Обучение остановлено.")
        }
        var loss = 0.0
        targetWeights.withUnsafeBufferPointer { weights in
            hiddenGradient.withUnsafeMutableBufferPointer { gradient in
                for rowIndex in 0..<rows {
                    let distance = Double(maximums[rowIndex]) - Double(targetLogits[rowIndex])
                    let target = exp(-distance)
                    let other = denominator[rowIndex]
                    let normalizer = other + target
                    loss += target > 0.5 ? log1p(other / target) : distance + log(normalizer)
                    if training, let base = gradient.baseAddress, let values = weights.baseAddress {
                        let row = base + rowIndex * hiddenSize
                        let targetRow = values + rowIndex * hiddenSize
                        let meanScale = 1 / (normalizer * Double(rows))
                        var gradientScale = Float(meanScale)
                        var targetScale = Float(-other * meanScale) * targetDerivative[rowIndex]
                        vDSP_vsmul(row, 1, &gradientScale, row, 1, vDSP_Length(hiddenSize))
                        vDSP_vsma(targetRow, 1, &targetScale, row, 1, row, 1, vDSP_Length(hiddenSize))
                    }
                }
            }
        }
        let meanLoss = Float(loss / Double(rows))
        guard meanLoss.isFinite, meanLoss >= 0 else { throw Self.nonFiniteError() }
        return (meanLoss, training ? hiddenGradient : nil)
    }

    fileprivate static func nonFiniteError() -> SuperGemError {
        SuperGemError("При обучении LoRA появились бесконечные значения или NaN.")
    }

    private static func checkFinite(_ values: [Float]) throws {
        try values.withUnsafeBufferPointer { buffer in
            for start in stride(from: 0, to: buffer.count, by: 65536) {
                try Task.checkCancellation()
                let end = min(start + 65536, buffer.count)
                guard buffer[start..<end].allSatisfy(\.isFinite) else { throw nonFiniteError() }
            }
        }
    }

    private static func elementCount(_ rows: Int, _ columns: Int) -> Int? {
        guard rows > 0, rows <= Int32.max, columns > 0, columns <= Int32.max else { return nil }
        let (count, overflow) = rows.multipliedReportingOverflow(by: columns)
        guard !overflow, count <= Int.max / MemoryLayout<Float>.stride else { return nil }
        return count
    }

    static func multiply(
        _ left: [Float], _ right: [Float], rows: Int, inner: Int, columns: Int,
        transposeLeft: Bool = false, transposeRight: Bool = false
    ) -> [Float] {
        var result = [Float](repeating: 0, count: rows * columns)
        multiplyAdd(left, right, into: &result, rows: rows, inner: inner, columns: columns,
                    transposeLeft: transposeLeft, transposeRight: transposeRight, beta: 0)
        return result
    }

    static func multiplyAdd(
        _ left: [Float], _ right: [Float], into result: inout [Float],
        rows: Int, inner: Int, columns: Int, transposeLeft: Bool = false, transposeRight: Bool = false, beta: Float
    ) {
        cblas_sgemm(CblasRowMajor, transposeLeft ? CblasTrans : CblasNoTrans, transposeRight ? CblasTrans : CblasNoTrans,
                    Int32(rows), Int32(columns), Int32(inner),
                    1, left, Int32(transposeLeft ? rows : inner), right, Int32(transposeRight ? inner : columns),
                    beta, &result, Int32(columns))
    }
}

struct RMSNormalization {
    let width: Int
    let unitValues: [Float]
    let inverseRMS: [Double]

    init(_ values: [Float], rows: Int, width: Int, epsilon: Float) throws {
        self.width = width
        var inverseRMS = [Double](repeating: 0, count: rows)
        var unitValues = [Float](repeating: 0, count: values.count)
        for row in 0..<rows {
            let start = row * width
            let indices = start..<(start + width)
            var squares = 0.0
            for index in indices {
                let value = Double(values[index])
                squares += value * value
            }
            guard squares.isFinite else { throw LoRAOptimizer.nonFiniteError() }
            let inverse = 1 / sqrt(squares / Double(width) + Double(epsilon))
            inverseRMS[row] = inverse
            for index in indices {
                unitValues[index] = Float(Double(values[index]) * inverse)
            }
        }
        self.unitValues = unitValues
        self.inverseRMS = inverseRMS
    }

    func applying(_ weights: [Float], adding residuals: [Float]? = nil) -> [Float] {
        var result = [Float](repeating: 0, count: unitValues.count)
        for row in inverseRMS.indices {
            let start = row * width
            for column in 0..<width {
                let index = start + column
                result[index] = unitValues[index] * weights[column] + (residuals?[index] ?? 0)
            }
        }
        return result
    }

    func backward(_ gradient: [Float], weights: [Float]) -> [Float] {
        var result = [Float](repeating: 0, count: gradient.count)
        for row in inverseRMS.indices {
            let start = row * width
            var dot = 0.0
            for column in 0..<width {
                let index = start + column
                dot += Double(gradient[index]) * Double(weights[column]) * Double(unitValues[index])
            }
            let mean = dot / Double(width)
            for column in 0..<width {
                let index = start + column
                let weightedGradient = Double(gradient[index]) * Double(weights[column])
                result[index] = Float(inverseRMS[row] * (weightedGradient - Double(unitValues[index]) * mean))
            }
        }
        return result
    }
}

private struct AdamUpdate {
    static let beta1 = 0.9
    static let beta2 = 0.999
    let rate: Double
    let firstCorrection: Double
    let secondCorrection: Double

    init(iteration: Int, learningRate: Float) {
        rate = Double(learningRate)
        firstCorrection = 1 - pow(Self.beta1, Double(iteration))
        secondCorrection = 1 - pow(Self.beta2, Double(iteration))
    }
}

private struct AdamParameters {
    var values: [Float]
    private var firstMoment: [Double]
    private var secondMoment: [Double]

    init(_ values: [Float]) {
        self.values = values
        firstMoment = [Double](repeating: 0, count: values.count)
        secondMoment = [Double](repeating: 0, count: values.count)
    }

    func applying(_ gradient: [Float], update: AdamUpdate) throws -> Self {
        var next = self
        for index in values.indices {
            let g = Double(gradient[index])
            let first = AdamUpdate.beta1 * firstMoment[index] + (1 - AdamUpdate.beta1) * g
            let second = AdamUpdate.beta2 * secondMoment[index] + (1 - AdamUpdate.beta2) * g * g
            let mean = first / update.firstCorrection
            let deviation = sqrt(second / update.secondCorrection)
            let value = Float(Double(values[index]) - update.rate * mean / (deviation + 1e-8))
            guard g.isFinite, value.isFinite else { throw LoRAOptimizer.nonFiniteError() }
            next.firstMoment[index] = first
            next.secondMoment[index] = second
            next.values[index] = value
        }
        return next
    }
}

private struct SplitMix64 {
    var state: UInt64

    mutating func unitFloat() -> Float {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        value ^= value >> 31
        return Float(value >> 40) / 16_777_216
    }
}
