import Foundation

/// Frozen weights between the two FFN down projections. Shape checks happen
/// before Accelerate gets any pointers, including for user-selected GGUFs.
struct LoRATail: Sendable {
    let previousWidth: Int
    let kernel: Int
    let previousNorm: [Float]?
    let operatorNorm: [Float]
    let convolution: [Float]
    let inputProjection: [Float]
    let outputProjection: [Float]
    let postOperator: [Float]?
    let ffnNorm: [Float]
    let gate: [Float]
    let up: [Float]
    let down: [Float]

    func check(hidden: Int, width: Int) throws {
        guard (1...65_536).contains(previousWidth), (2...32).contains(kernel),
              (1...65_536).contains(hidden), (1...65_536).contains(width),
              previousNorm?.count ?? hidden == hidden, postOperator?.count ?? hidden == hidden,
              operatorNorm.count == hidden, ffnNorm.count == hidden,
              convolution.count == kernel * hidden, inputProjection.count == 3 * hidden * hidden,
              outputProjection.count == hidden * hidden, gate.count == width * hidden,
              up.count == width * hidden, down.count == width * hidden else {
            throw SuperGemError("Размеры двух последних блоков LFM несовместимы.")
        }
    }
}

/// Forward and reverse passes through the last causal short convolution and
/// gated FFN. Only the two low-rank updates are trainable. Inputs of the first
/// adapter come from llama.cpp, so earlier blocks and their KV cache stay frozen.
struct TailPass {
    private typealias Matrix = LoRAOptimizer
    private let weights: LoRATail
    private let source: LoRAFeatures
    private let rank: Int
    private let b: [Float]
    private let low: [Float]
    private let pre: RMSNormalization?
    private let operatorInput: RMSNormalization
    private let bcx: [Float]
    private let convolution: [Float]
    private let operatorOutput: RMSNormalization?
    private let ffnInput: RMSNormalization
    private let gate: [Float]
    private let sigmoid: [Float]
    private let up: [Float]
    let output: LoRAFeatures

    init(weights w: LoRATail, source x: LoRAFeatures, hidden h: Int, width: Int, epsilon: Float,
         rank: Int, a: [Float], b: [Float]) throws {
        let rows = x.count
        let span = x.residuals.count / h
        guard rows > 0, span > 0, span <= Int32.max, x.positions.count == rows,
              x.positions.allSatisfy({ $0 >= w.kernel - 1 && $0 < span }),
              x.inputs.count == span * w.previousWidth, x.projected.count == span * h,
              x.residuals.count == span * h, x.targets.count == rows,
              a.count == rank * w.previousWidth, b.count == rank * h else {
            throw SuperGemError("Повреждён контекст обучения двух блоков LFM.")
        }
        self.rank = rank
        self.b = b
        weights = w
        source = x
        low = Matrix.multiply(x.inputs, a, rows: span, inner: w.previousWidth, columns: rank, transposeRight: true)
        var raw = x.projected
        Matrix.multiplyAdd(low, b, into: &raw, rows: span, inner: rank, columns: h, transposeRight: true, beta: 1)
        if let norm = w.previousNorm {
            let post = try RMSNormalization(raw, rows: span, width: h, epsilon: epsilon)
            pre = post
            raw = post.applying(norm, adding: x.residuals)
        } else {
            pre = nil
            for i in raw.indices { raw[i] += x.residuals[i] }
        }

        operatorInput = try RMSNormalization(raw, rows: span, width: h, epsilon: epsilon)
        bcx = Matrix.multiply(operatorInput.applying(w.operatorNorm), w.inputProjection, rows: span,
                              inner: h, columns: 3 * h, transposeRight: true)
        var conv = [Float](repeating: 0, count: rows * h)
        var gated = conv
        var residual = conv
        // The kernel is laid out channel-major, from oldest to current.
        // Each output position includes its own context, even across batch cuts.
        for (row, end) in x.positions.enumerated() {
            for c in 0..<h {
                let i = row * h + c
                var sum: Float = 0
                for k in 0..<w.kernel {
                    let index = (end - w.kernel + 1 + k) * 3 * h + c
                    sum += w.convolution[c * w.kernel + k] * bcx[index] * bcx[index + 2 * h]
                }
                conv[i] = sum
                gated[i] = bcx[end * 3 * h + h + c] * sum
                residual[i] = raw[end * h + c]
            }
        }
        convolution = conv
        var mixed = Matrix.multiply(gated, w.outputProjection, rows: rows, inner: h, columns: h, transposeRight: true)
        if let norm = w.postOperator {
            let post = try RMSNormalization(mixed, rows: rows, width: h, epsilon: epsilon)
            operatorOutput = post
            mixed = post.applying(norm, adding: residual)
        } else {
            operatorOutput = nil
            for i in mixed.indices { mixed[i] += residual[i] }
        }
        try Task.checkCancellation()
        ffnInput = try RMSNormalization(mixed, rows: rows, width: h, epsilon: epsilon)
        let normalized = ffnInput.applying(w.ffnNorm)
        gate = Matrix.multiply(normalized, w.gate, rows: rows, inner: h, columns: width, transposeRight: true)
        up = Matrix.multiply(normalized, w.up, rows: rows, inner: h, columns: width, transposeRight: true)
        sigmoid = gate.map { 1 / (1 + expf(-$0)) }
        var activated = gate
        for i in activated.indices { activated[i] *= sigmoid[i] * up[i] }
        let projected = Matrix.multiply(activated, w.down, rows: rows, inner: width, columns: h, transposeRight: true)
        output = LoRAFeatures(count: rows, inputs: activated, projected: projected, residuals: mixed, targets: x.targets)
    }

    func backward(residual: [Float], down: [Float], compressed: [Float], lastA: [Float]) throws -> (a: [Float], b: [Float]) {
        let w = weights
        let rows = source.count, h = w.ffnNorm.count, width = gate.count / rows
        let span = source.residuals.count / h
        var activationGradient = Matrix.multiply(down, w.down, rows: rows, inner: h, columns: width)
        Matrix.multiplyAdd(compressed, lastA, into: &activationGradient, rows: rows, inner: rank, columns: width, beta: 1)
        var gateGradient = activationGradient
        for i in activationGradient.indices {
            let s = sigmoid[i]
            gateGradient[i] *= up[i] * s * (1 + gate[i] * (1 - s))
            activationGradient[i] *= gate[i] * s
        }
        var inputGradient = Matrix.multiply(activationGradient, w.up, rows: rows, inner: width, columns: h)
        Matrix.multiplyAdd(gateGradient, w.gate, into: &inputGradient, rows: rows, inner: width, columns: h, beta: 1)
        var mixed = ffnInput.backward(inputGradient, weights: w.ffnNorm)
        for i in mixed.indices { mixed[i] += residual[i] }
        var previous = [Float](repeating: 0, count: span * h)
        for (row, end) in source.positions.enumerated() {
            for c in 0..<h { previous[end * h + c] += mixed[row * h + c] }
        }
        try Task.checkCancellation()
        if let operatorOutput, let norm = w.postOperator { mixed = operatorOutput.backward(mixed, weights: norm) }
        let gated = Matrix.multiply(mixed, w.outputProjection, rows: rows, inner: h, columns: h)
        var gradients = [Float](repeating: 0, count: bcx.count)
        for (row, end) in source.positions.enumerated() {
            for c in 0..<h {
                let i = row * h + c
                let ci = end * 3 * h + h + c
                gradients[ci] += gated[i] * convolution[i]
                let d = gated[i] * bcx[ci]
                for k in 0..<w.kernel {
                    let index = (end - w.kernel + 1 + k) * 3 * h + c
                    let scale = d * w.convolution[c * w.kernel + k]
                    gradients[index] += scale * bcx[index + 2 * h]
                    gradients[index + 2 * h] += scale * bcx[index]
                }
            }
        }
        let throughConv = Matrix.multiply(gradients, w.inputProjection, rows: span, inner: 3 * h, columns: h)
        let throughNorm = operatorInput.backward(throughConv, weights: w.operatorNorm)
        for i in previous.indices { previous[i] += throughNorm[i] }
        if let pre, let norm = w.previousNorm { previous = pre.backward(previous, weights: norm) }
        let gradB = Matrix.multiply(previous, low, rows: h, inner: span, columns: rank, transposeLeft: true)
        let gradLow = Matrix.multiply(previous, b, rows: span, inner: h, columns: rank)
        let gradA = Matrix.multiply(gradLow, source.inputs, rows: rank, inner: span,
                                    columns: w.previousWidth, transposeLeft: true)
        return (gradA, gradB)
    }
}
