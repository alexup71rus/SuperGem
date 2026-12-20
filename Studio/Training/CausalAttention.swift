import Accelerate
import Foundation

/// One zero-based token sequence. Recompute softmax by query tile in the reverse
/// pass so no head retains a full attention matrix.
struct CausalAttention {
    private let queries: [Float]
    private let keys: [Float]
    private let values: [Float]
    private let qNormalization: RMSNormalization
    private let kNormalization: RMSNormalization
    private let qNorm: [Float]
    private let kNorm: [Float]
    private let probabilities: [Float]?
    private let core: [Float]
    private let rows: Int
    private let heads: Int
    private let kvHeads: Int
    private let geometry: AttentionGeometry
    private let jointGate: Bool
    private let angles: (cosine: [Float], sine: [Float])
    let output: [Float]

    private var dimension: Int { geometry.dimension }
    private var queryWidth: Int { heads * dimension }
    private var keyWidth: Int { kvHeads * dimension }
    private static let tile = 32

    init(q: [Float], k: [Float], v: [Float], gate: [Float]?, rows: Int, heads: Int, kvHeads: Int,
         geometry: AttentionGeometry, jointGate: Bool, qNorm: [Float], kNorm: [Float],
         epsilon: Float, factors: [Float]?) throws {
        let d = geometry.dimension
        let rotated = geometry.rotated
        guard (1...Int(Int32.max)).contains(rows),
              (1...65_536).contains(heads), (1...65_536).contains(kvHeads), heads.isMultiple(of: kvHeads),
              (1...1024).contains(d), (0...d).contains(rotated), rotated.isMultiple(of: 2),
              geometry.frequency.isFinite, geometry.frequency > 0, geometry.window >= 0,
              epsilon.isFinite, epsilon > 0,
              !jointGate || gate == nil, geometry.usesFactors == (factors != nil) else {
            throw SuperGemError("Несовместимые параметры механизма внимания.")
        }
        let queryWidth = heads * d
        let keyWidth = kvHeads * d
        let inputWidth = jointGate ? 2 * queryWidth : queryWidth
        let half = rotated / 2
        guard q.count.isMultiple(of: inputWidth), q.count / inputWidth == rows,
              k.count.isMultiple(of: keyWidth), k.count / keyWidth == rows, v.count == k.count,
              gate.map({ $0.count.isMultiple(of: heads) && $0.count / heads == rows }) ?? true,
              qNorm.count == d, kNorm.count == d,
              factors.map({ $0.count == half && $0.allSatisfy { $0.isFinite && $0 > 0 } }) ?? true else {
            throw SuperGemError("Несовместимые размеры тензоров механизма внимания.")
        }
        self.rows = rows
        self.heads = heads
        self.kvHeads = kvHeads
        self.geometry = geometry
        self.jointGate = jointGate
        self.qNorm = qNorm
        self.kNorm = kNorm
        values = v
        var unpackedQueries = q
        if jointGate {
            unpackedQueries = [Float](repeating: 0, count: q.count / 2)
            var gates = unpackedQueries
            for headRow in 0..<(unpackedQueries.count / d) {
                let base = headRow * d
                for column in 0..<d {
                    unpackedQueries[base + column] = q[2 * base + column]
                    gates[base + column] = Self.sigmoid(q[2 * base + d + column])
                }
            }
            probabilities = gates
        } else {
            probabilities = gate?.map(Self.sigmoid)
        }

        let queryNormalization = try RMSNormalization(unpackedQueries, rows: unpackedQueries.count / d,
                                                        width: d, epsilon: epsilon)
        let keyNormalization = try RMSNormalization(k, rows: k.count / d, width: d, epsilon: epsilon)
        qNormalization = queryNormalization
        kNormalization = keyNormalization
        let angles = Self.rotaryAngles(rows: rows, width: rotated, frequency: geometry.frequency, factors: factors)
        self.angles = angles
        var queries = queryNormalization.applying(qNorm)
        var keys = keyNormalization.applying(kNorm)
        Self.rotate(&queries, rows: rows, heads: heads, dimension: d, angles: angles, reverse: false)
        Self.rotate(&keys, rows: rows, heads: kvHeads, dimension: d, angles: angles, reverse: false)
        self.queries = queries
        self.keys = keys

        let scale = 1 / sqrtf(Float(d))
        let group = heads / kvHeads
        var result = [Float](repeating: 0, count: queries.count)
        for head in 0..<heads {
            let keyHead = head / group
            for first in stride(from: 0, to: rows, by: Self.tile) {
                try Task.checkCancellation()
                let end = min(first + Self.tile, rows)
                let keyFirst = Self.firstKey(first, window: geometry.window)
                let scores = Self.softmax(queries: queries, keys: keys, head: head, keyHead: keyHead,
                                          queryWidth: queryWidth, keyWidth: keyWidth, dimension: d, scale: scale,
                                          first: first, end: end, keyFirst: keyFirst, window: geometry.window)
                Self.gemm(scores, 0, end - keyFirst, false,
                          v, keyFirst * keyWidth + keyHead * d, keyWidth, false,
                          into: &result, first * queryWidth + head * d, queryWidth,
                          rows: end - first, columns: d, inner: end - keyFirst, scale: 1, accumulate: false)
            }
        }
        core = result
        if let probabilities {
            let gateStride = jointGate ? d : 1
            for headRow in 0..<(result.count / d) {
                let base = headRow * d
                let gateBase = headRow * gateStride
                for column in 0..<d {
                    result[base + column] *= probabilities[gateBase + (jointGate ? column : 0)]
                }
            }
        }
        output = result
    }

    func backward(_ gradient: [Float]) throws -> (q: [Float], k: [Float], v: [Float], gate: [Float]?) {
        guard gradient.count == output.count else { throw SuperGemError("Несовместимый градиент механизма внимания.") }
        let d = dimension
        var coreGradient = gradient
        var gateGradient: [Float]?
        if let probabilities {
            var result = [Float](repeating: 0, count: probabilities.count)
            for headRow in 0..<(gradient.count / d) {
                let base = headRow * d
                let gateBase = jointGate ? base : headRow
                for column in 0..<d {
                    let index = base + column
                    let gateIndex = gateBase + (jointGate ? column : 0)
                    let probability = probabilities[gateIndex]
                    coreGradient[index] *= probability
                    result[gateIndex] += gradient[index] * core[index] * probability * (1 - probability)
                }
            }
            gateGradient = result
        }

        let scale = 1 / sqrtf(Float(d))
        let group = heads / kvHeads
        var queryGradient = [Float](repeating: 0, count: queries.count)
        var keyGradient = [Float](repeating: 0, count: keys.count)
        var valueGradient = keyGradient
        for head in 0..<heads {
            let keyHead = head / group
            for first in stride(from: 0, to: rows, by: Self.tile) {
                try Task.checkCancellation()
                let end = min(first + Self.tile, rows)
                let keyFirst = Self.firstKey(first, window: geometry.window)
                let queryCount = end - first
                let keyCount = end - keyFirst
                let queryOffset = first * queryWidth + head * d
                let keyOffset = keyFirst * keyWidth + keyHead * d
                let scores = Self.softmax(queries: queries, keys: keys, head: head, keyHead: keyHead,
                                          queryWidth: queryWidth, keyWidth: keyWidth, dimension: d, scale: scale,
                                          first: first, end: end, keyFirst: keyFirst, window: geometry.window)
                Self.gemm(scores, 0, keyCount, true, coreGradient, queryOffset, queryWidth, false,
                          into: &valueGradient, keyOffset, keyWidth,
                          rows: keyCount, columns: d, inner: queryCount, scale: 1, accumulate: true)
                var scoreGradient = [Float](repeating: 0, count: scores.count)
                Self.gemm(coreGradient, queryOffset, queryWidth, false, values, keyOffset, keyWidth, true,
                          into: &scoreGradient, 0, keyCount,
                          rows: queryCount, columns: keyCount, inner: d, scale: 1, accumulate: false)
                for row in 0..<queryCount {
                    let base = row * keyCount
                    var dot: Float = 0
                    for column in 0..<keyCount {
                        let index = base + column
                        dot += scores[index] * scoreGradient[index]
                    }
                    for column in 0..<keyCount {
                        let index = base + column
                        scoreGradient[index] = scores[index] * (scoreGradient[index] - dot)
                    }
                }
                Self.gemm(scoreGradient, 0, keyCount, false, keys, keyOffset, keyWidth, false,
                          into: &queryGradient, queryOffset, queryWidth,
                          rows: queryCount, columns: d, inner: keyCount, scale: scale, accumulate: false)
                Self.gemm(scoreGradient, 0, keyCount, true, queries, queryOffset, queryWidth, false,
                          into: &keyGradient, keyOffset, keyWidth,
                          rows: keyCount, columns: d, inner: queryCount, scale: scale, accumulate: true)
            }
        }
        Self.rotate(&queryGradient, rows: rows, heads: heads, dimension: d, angles: angles, reverse: true)
        Self.rotate(&keyGradient, rows: rows, heads: kvHeads, dimension: d, angles: angles, reverse: true)
        let q = qNormalization.backward(queryGradient, weights: qNorm)
        let k = kNormalization.backward(keyGradient, weights: kNorm)
        if jointGate, let gateGradient {
            var packed = [Float](repeating: 0, count: 2 * q.count)
            for headRow in 0..<(q.count / d) {
                let base = headRow * d
                for column in 0..<d {
                    packed[2 * base + column] = q[base + column]
                    packed[2 * base + d + column] = gateGradient[base + column]
                }
            }
            return (packed, k, valueGradient, nil)
        }
        return (q, k, valueGradient, gateGradient)
    }

    private static func sigmoid(_ argument: Float) -> Float {
        let exponential = expf(-abs(argument))
        return argument >= 0 ? 1 / (1 + exponential) : exponential / (1 + exponential)
    }

    private static func firstKey(_ row: Int, window: Int) -> Int {
        window == 0 ? 0 : max(0, row - window + 1)
    }

    static func rotaryAngles(rows: Int, width: Int, frequency: Float, factors: [Float]?)
        -> (cosine: [Float], sine: [Float]) {
        let half = width / 2
        var cosine = [Float](repeating: 0, count: rows * half)
        var sine = cosine
        for column in 0..<half {
            let divisor = factors?[column] ?? 1
            let rate = powf(frequency, -Float(column) / Float(half)) / divisor
            for row in 0..<rows {
                let index = row * half + column
                let phase = Float(row) * rate
                cosine[index] = cosf(phase)
                sine[index] = sinf(phase)
            }
        }
        return (cosine, sine)
    }

    private static func rotate(_ values: inout [Float], rows: Int, heads: Int, dimension: Int,
                               angles: (cosine: [Float], sine: [Float]), reverse: Bool) {
        let half = angles.sine.count / rows
        guard half > 0 else { return }
        let sign: Float = reverse ? -1 : 1
        for row in 0..<rows {
            let phaseRow = row * half
            for head in 0..<heads {
                let base = (row * heads + head) * dimension
                for column in 0..<half {
                    let cosine = angles.cosine[phaseRow + column]
                    let sine = sign * angles.sine[phaseRow + column]
                    let left = values[base + column]
                    let right = values[base + half + column]
                    values[base + column] = cosine * left - sine * right
                    values[base + half + column] = sine * left + cosine * right
                }
            }
        }
    }

    private static func softmax(queries: [Float], keys: [Float], head: Int, keyHead: Int,
                                queryWidth: Int, keyWidth: Int, dimension: Int, scale: Float,
                                first: Int, end: Int, keyFirst: Int, window: Int) -> [Float] {
        let keyCount = end - keyFirst
        var scores = [Float](repeating: 0, count: (end - first) * keyCount)
        gemm(queries, first * queryWidth + head * dimension, queryWidth, false,
             keys, keyFirst * keyWidth + keyHead * dimension, keyWidth, true,
             into: &scores, 0, keyCount, rows: end - first, columns: keyCount, inner: dimension,
             scale: scale, accumulate: false)
        for row in first..<end {
            let base = (row - first) * keyCount
            let allowed = (base + firstKey(row, window: window) - keyFirst)..<(base + row - keyFirst + 1)
            var maximum: Float = -.infinity
            for index in allowed { maximum = max(maximum, scores[index]) }
            var sum: Float = 0
            for index in allowed {
                let exponential = expf(scores[index] - maximum)
                sum += exponential
                scores[index] = exponential
            }
            for index in base..<allowed.lowerBound { scores[index] = 0 }
            for index in allowed { scores[index] /= sum }
            for index in allowed.upperBound..<(base + keyCount) { scores[index] = 0 }
        }
        return scores
    }

    private static func gemm(_ left: [Float], _ leftOffset: Int, _ leftStride: Int, _ transposeLeft: Bool,
                             _ right: [Float], _ rightOffset: Int, _ rightStride: Int, _ transposeRight: Bool,
                             into result: inout [Float], _ resultOffset: Int, _ resultStride: Int,
                             rows: Int, columns: Int, inner: Int, scale: Float, accumulate: Bool) {
        left.withUnsafeBufferPointer { left in
            right.withUnsafeBufferPointer { right in
                result.withUnsafeMutableBufferPointer { result in
                    cblas_sgemm(CblasRowMajor, transposeLeft ? CblasTrans : CblasNoTrans,
                                transposeRight ? CblasTrans : CblasNoTrans, Int32(rows), Int32(columns), Int32(inner),
                                scale, left.baseAddress! + leftOffset, Int32(leftStride),
                                right.baseAddress! + rightOffset, Int32(rightStride), accumulate ? 1 : 0,
                                result.baseAddress! + resultOffset, Int32(resultStride))
                }
            }
        }
    }
}
