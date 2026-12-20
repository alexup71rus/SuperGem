import Foundation

enum DeltaNetTests {
    static func run() throws {
        let rows = 5
        let keyHeads = 2
        let valueHeads = 4
        let dimension = 3
        let kernel = 3
        let channels = (2 * keyHeads + valueHeads) * dimension
        let valueWidth = valueHeads * dimension
        func series(_ count: Int, _ stride: Int, _ period: Int, _ scale: Float) -> [Float] {
            (0..<count).map { Float(($0 * stride + 3) % period - period / 2) * scale }
        }

        let inputs = [
            series(rows * channels, 13, 31, 0.023),
            series(rows * valueWidth, 7, 23, 0.043),
            series(rows * valueHeads, 11, 19, 0.071),
            series(rows * valueHeads, 3, 17, 0.087)
        ]
        let convolution = series(channels * kernel, 5, 21, 0.11)
        let upstream = series(rows * valueWidth, 9, 29, 0.037)
        func run(_ parameters: [[Float]]) throws -> DeltaNet {
            try DeltaNet(qkv: parameters[0], gate: parameters[1], alpha: parameters[2], beta: parameters[3],
                         rows: rows, keyHeads: keyHeads, valueHeads: valueHeads, dimension: dimension, kernel: kernel,
                         convolution: convolution, decay: [-0.31, -0.48, -0.17, -0.65],
                         bias: [-0.08, 0.12, 0.43, -0.16], norm: [0.95, -0.57, 1.31], epsilon: 0.0007)
        }
        let pass = try run(inputs)
        // Scalar Float64 reference using the GGML recurrence, including cyclic
        // head reuse, a padded prefix and the unequal convolution taps.
        let expected: [Float] = [
            0.023401156, -0.000532979, -0.021892640, -0.005877329, -0.011007863, -0.022119712,
            0, -0.014950350, 0, 0.045916828, 0.005715487, 0,
            -0.001966984, 0.004451409, 0.001901179, 0.024850902, -0.044027889, 0.040407455,
            -0.000893522, -0.004504374, -0.001534640, 0.005257091, -0.059775048, 0.077871019,
            0.011421067, -0.055023657, 0.167058116, -0.003844791, 0.016971660, -0.085504201,
            0.049267367, 0.012388485, 0.106261192, 0.021272092, 0, -0.054933176,
            0.092754490, 0.021104106, 0.013975763, 0.007809766, 0.046356004, -0.006990018,
            -0.189617824, -0.034149938, 0.016319487, -0.098219762, 0.002144039, 0.006286437,
            -0.058963189, 0.087192171, -0.027797206, -0.004593205, -0.087807237, 0.007370864,
            -0.032946519, 0.043436527, -0.111047991, 0, -0.000369520, -0.082095606
        ]
        guard pass.output.count == expected.count else { throw SuperGemError("Wrong DeltaNet output size") }
        for index in expected.indices {
            guard abs(pass.output[index] - expected[index]) < 0.000002 else {
                throw SuperGemError("DeltaNet forward mismatch at \(index): \(pass.output[index]) vs \(expected[index])")
            }
        }

        let gradients = try pass.backward(upstream)
        let actual = [gradients.qkv, gradients.gate, gradients.alpha, gradients.beta]
        let step: Float = 0.001
        func objective(_ output: [Float]) -> Double {
            zip(output, upstream).reduce(0) { $0 + Double($1.0) * Double($1.1) }
        }
        for matrix in inputs.indices {
            guard actual[matrix].count == inputs[matrix].count else {
                throw SuperGemError("Wrong DeltaNet gradient size")
            }
            for index in inputs[matrix].indices {
                var changed = inputs
                changed[matrix][index] += step
                let positive = try objective(run(changed).output)
                changed[matrix][index] = inputs[matrix][index] - step
                let negative = try objective(run(changed).output)
                let numerical = Float((positive - negative) / (2 * Double(step)))
                let error = abs(actual[matrix][index] - numerical)
                guard error < 0.0001 + abs(numerical) * 0.002 else {
                    throw SuperGemError(
                        "DeltaNet gradient mismatch at \(matrix)/\(index): \(actual[matrix][index]) vs \(numerical)"
                    )
                }
            }
        }
    }
}
