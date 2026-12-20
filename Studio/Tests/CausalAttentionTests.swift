import Foundation

enum CausalAttentionTests {
    static func run() throws {
        try check(rows: 4, jointGate: false, separateGate: false, window: 0, rotated: 4, factors: [1.3, 0.8])
        try check(rows: 4, jointGate: true, separateGate: false, window: 0, rotated: 2, factors: nil)
        try check(rows: 35, jointGate: false, separateGate: true, window: 3, rotated: 4, factors: nil)
    }

    private static func check(rows: Int, jointGate: Bool, separateGate: Bool, window: Int, rotated: Int,
                              factors: [Float]?) throws {
        let d = 4
        let heads = 4
        let kvHeads = 2
        let queryWidth = heads * d * (jointGate ? 2 : 1)
        let keyWidth = kvHeads * d
        let epsilon: Float = 0.0007
        let frequency: Float = 81
        let geometry = AttentionGeometry(dimension: d, rotated: rotated, frequency: frequency, window: window,
                                         usesFactors: factors != nil)
        let qNorm: [Float] = [0.83, -0.75, 1.24, 0.63]
        let kNorm: [Float] = [-0.58, 0.69, 0.94, 1.31]
        func series(_ count: Int, _ stride: Int, _ period: Int, _ scale: Float) -> [Float] {
            (0..<count).map { Float(($0 * stride + 3) % period - period / 2) * scale }
        }
        let inputs = [
            series(rows * queryWidth, 13, 31, 0.023),
            series(rows * keyWidth, 7, 23, 0.043),
            series(rows * keyWidth, 11, 19, 0.071),
            separateGate ? series(rows * heads, 3, 17, 0.087) : []
        ]
        let upstream = series(rows * heads * d, 9, 29, 0.037)
        func attention(_ values: [[Float]]) throws -> CausalAttention {
            try CausalAttention(q: values[0], k: values[1], v: values[2], gate: separateGate ? values[3] : nil,
                                rows: rows, heads: heads, kvHeads: kvHeads, geometry: geometry, jointGate: jointGate,
                                qNorm: qNorm, kNorm: kNorm, epsilon: epsilon, factors: factors)
        }
        let pass = try attention(inputs)

        // Float64 scalar reference with a different traversal and mask applied
        // before any score calculation.
        func normalized(_ raw: ArraySlice<Float>, _ weight: [Float], at row: Int) -> [Double] {
            let raw = raw.map(Double.init)
            let magnitude = sqrt(raw.reduce(0) { $0 + $1 * $1 } / Double(d) + Double(epsilon))
            var result = zip(raw, weight).map { $0.0 * Double($0.1) / magnitude }
            for i in 0..<(rotated / 2) {
                let j = i + rotated / 2
                let angle = Double(row) * pow(Double(frequency), -Double(2 * i) / Double(rotated)) /
                    Double(factors?[i] ?? 1)
                let left = result[i]
                let right = result[j]
                result[i] = left * cos(angle) - right * sin(angle)
                result[j] = left * sin(angle) + right * cos(angle)
            }
            return result
        }
        var expected: [Double] = []
        for row in 0..<rows {
            let first = window > 0 ? max(0, row + 1 - window) : 0
            for head in 0..<heads {
                let group = head / (heads / kvHeads)
                let qBase = row * queryWidth + head * d * (jointGate ? 2 : 1)
                let query = normalized(inputs[0][qBase..<(qBase + d)], qNorm, at: row)
                let weights = (first...row).map { keyRow -> Double in
                    let kBase = keyRow * keyWidth + group * d
                    let key = normalized(inputs[1][kBase..<(kBase + d)], kNorm, at: keyRow)
                    return exp(zip(query, key).reduce(0) { $0 + $1.0 * $1.1 } / sqrt(Double(d)))
                }
                let sum = weights.reduce(0, +)
                for column in 0..<d {
                    let core = (first...row).reduce(0.0) { result, keyRow in
                        result + weights[keyRow - first] * Double(inputs[2][keyRow * keyWidth + group * d + column])
                    } / sum
                    let logit = jointGate ? inputs[0][qBase + d + column] : (separateGate ? inputs[3][row * heads + head] : 0)
                    expected.append(jointGate || separateGate ? core / (1 + exp(-Double(logit))) : core)
                }
            }
        }
        guard pass.output.count == expected.count else { throw SuperGemError("Wrong attention output size") }
        for index in expected.indices {
            guard abs(Double(pass.output[index]) - expected[index]) < 0.000002 else {
                throw SuperGemError("Attention forward mismatch at \(index): \(pass.output[index]) vs \(expected[index])")
            }
        }

        let gradients = try pass.backward(upstream)
        let actual = [gradients.q, gradients.k, gradients.v, gradients.gate ?? []]
        let step: Float = 0.001
        func objective(_ output: [Float]) -> Double {
            zip(output, upstream).reduce(0) { $0 + Double($1.0) * Double($1.1) }
        }
        let widths = [queryWidth, keyWidth, keyWidth, heads]
        for matrix in inputs.indices {
            guard actual[matrix].count == inputs[matrix].count else { throw SuperGemError("Wrong attention gradient size") }
            let width = widths[matrix]
            let coordinates = rows < 32 || inputs[matrix].isEmpty ? Array(inputs[matrix].indices) :
                [0, 1, 29, 30, 31, 32, 33, 34].flatMap { row in
                    [0, width / 2, width - 1].map { row * width + $0 }
                }
            for index in coordinates {
                var changed = inputs
                changed[matrix][index] += step
                let positive = try objective(attention(changed).output)
                changed[matrix][index] = inputs[matrix][index] - step
                let negative = try objective(attention(changed).output)
                let numerical = Float((positive - negative) / (2 * Double(step)))
                let error = abs(actual[matrix][index] - numerical)
                guard error < 0.0001 + abs(numerical) * 0.002 else {
                    throw SuperGemError(
                        "Attention gradient mismatch at \(matrix)/\(index): \(actual[matrix][index]) vs \(numerical)"
                    )
                }
            }
        }
    }
}
