import Foundation

enum OptimizerTests {
    static func run() throws {
        try run(updateWeights: true)
    }

    static func runNumericalChecks() throws {
        try run(updateWeights: false)
    }

    private static func run(updateWeights: Bool) throws {
        try matchesReference(postNorm: nil, updateWeights: updateWeights)
        try matchesReference(postNorm: [0.7, 1.2, 0.6], updateWeights: updateWeights)
        try matchesReference(postNorm: [0.7, 1.2, 0.6], streamed: true, updateWeights: updateWeights)
        try checksFrozenLogits(updateWeights: updateWeights)
        try tailGradient(postNorm: nil, updateWeights: updateWeights)
        try tailGradient(postNorm: [0.8, 1.2, 0.9], updateWeights: updateWeights)
        try stableCrossEntropy()
        try rejectsMalformedBatches()
        try rejectsNonfiniteGradients()
    }

    // Differentiate a scalar probe of all three outputs. The first two tokens
    // share history, and the last one starts a separate sequence in this batch.
    private static func tailGradient(postNorm: [Float]?, updateWeights: Bool) throws {
        func data(_ count: Int, _ offset: Int) -> [Float] {
            (0..<count).map { sinf(Float($0 * 17 + offset)) * 0.6 }
        }
        let weights = LoRATail(previousWidth: 4, kernel: 3, previousNorm: postNorm,
                               operatorNorm: [1.1, 0.8, 0.9], convolution: data(9, 1), inputProjection: data(27, 2),
                               outputProjection: data(9, 3), postOperator: postNorm, ffnNorm: [0.8, 0.9, 1.1],
                               gate: data(15, 4), up: data(15, 5), down: data(15, 6))
        let batch = LoRAFeatures(count: 3, inputs: data(28, 7), projected: data(21, 8), residuals: data(21, 9),
                                 targets: [1, 2, 3], positions: [2, 3, 6])
        let parameters = data(14, 10)
        let residual = data(9, 11), down = data(9, 12), low = data(6, 13), lastA = data(10, 14)
        func forward(_ p: [Float]) throws -> TailPass {
            try TailPass(weights: weights, source: batch, hidden: 3, width: 5, epsilon: 0.08,
                         rank: 2, a: Array(p.prefix(8)), b: Array(p.suffix(6)))
        }
        func probe(_ p: [Float]) throws -> Double {
            let out = try forward(p).output
            var total = Double(0)
            for i in residual.indices {
                total += Double(out.residuals[i]) * Double(residual[i]) + Double(out.projected[i]) * Double(down[i])
            }
            for i in out.inputs.indices {
                for j in 0..<2 {
                    total += Double(out.inputs[i]) * Double(low[(i / 5) * 2 + j]) * Double(lastA[j * 5 + i % 5])
                }
            }
            return total
        }
        let gradient = try forward(parameters).backward(residual: residual, down: down, compressed: low, lastA: lastA)
        for (index, value) in (gradient.a + gradient.b).enumerated() {
            var plus = parameters, minus = parameters
            let h: Float = 0.001
            plus[index] += h
            minus[index] -= h
            let numeric = try (probe(plus) - probe(minus)) / Double(2 * h)
            try expect(abs(numeric - Double(value)) < 0.001, "incorrect gradient through the last LFM block")
        }
        let head = LoRAHead(inputSize: 5, hiddenSize: 3, vocabularySize: 4, epsilon: 0.08,
                            postNorm: postNorm, finalNorm: [0.8, 0.9, 1.1], output: data(12, 14), tail: weights)
        let previous = (a: Array(parameters.prefix(8)), b: Array(parameters.suffix(6)))
        let starting = LoRAWeights(a: lastA, b: data(6, 15), previous: previous)
        let optimizer = try LoRAOptimizer(head: head, rank: 2, learningRate: 1e-4, seed: 1, weights: starting)
        try expect(optimizer.a == starting.a && optimizer.b == starting.b
                   && optimizer.previous?.a == previous.a && optimizer.previous?.b == previous.b,
                   "two-block optimizer restores every LoRA factor")
        let projected = try forward(parameters).output
        let expected = referenceLoss(head, projected, starting.a.map(Double.init), starting.b.map(Double.init), 2)
        let actual = try optimizer.lossAndGradients(batch)
        try expect(abs(Double(actual.loss) - expected) < 2e-6, "warm two-block loss uses all restored factors")
        guard let earlier = actual.gradient.previous else { throw Failure(message: "missing earlier gradients") }
        try compareGradients(earlier.a + earlier.b, parameters: parameters.map(Double.init), step: 0.001) { values in
            let batch = try forward(values.map(Float.init)).output
            return referenceLoss(head, batch, starting.a.map(Double.init), starting.b.map(Double.init), 2)
        }
        try compareGradients(actual.gradient.a + actual.gradient.b, parameters: (starting.a + starting.b).map(Double.init)) {
            referenceLoss(head, projected, Array($0.prefix(10)), Array($0.suffix(6)), 2)
        }
        try expect(optimizer.a == starting.a && optimizer.b == starting.b
                   && optimizer.previous?.a == previous.a && optimizer.previous?.b == previous.b,
                   "backward pass preserves every LoRA factor")
        guard updateWeights else { return }
        let lossBeforeUpdate = try optimizer.step(batch, training: true)
        try expect(lossBeforeUpdate == actual.loss && optimizer.previous?.a != previous.a
                   && optimizer.previous?.b != previous.b, "warm update changes both penultimate factors")
    }

    private static func matchesReference(postNorm: [Float]?, streamed: Bool = false, updateWeights: Bool) throws {
        let output: [Float] = (0..<(2053 * 3)).map { index in
            let value = (index * 13 + index / 11) % 97 - 48
            return Float(value) / 75
        }
        func makeHead(_ stream: Bool) -> LoRAHead {
            let reader: LoRAHead.OutputReader = { rows in
                Array(output[(3 * rows.lowerBound)..<(3 * rows.upperBound)])
            }
            return LoRAHead(inputSize: 4, hiddenSize: 3, vocabularySize: 2053, epsilon: 0.03,
                            postNorm: postNorm, finalNorm: [0.9, 0.8, 1.1], output: stream ? [] : output,
                            outputReader: stream ? reader : nil, logitSoftcap: streamed ? 0.6 : 0,
                            layerScale: streamed ? 0.25 : 1)
        }
        let head = makeHead(streamed)
        let reference = makeHead(false)
        let batch = LoRAFeatures(count: 3,
                                 inputs: [0.6, -0.8, 0.1, 0.5, 0.8, 0.2, -0.3, -0.7, 0.1, 0.4, -0.7, 0.9],
                                 projected: [0.3, -0.5, 0.1, 0.8, 0.1, -0.4, -0.2, 0.5, -0.7],
                                 residuals: [0.6, 0.2, -0.3, 0.1, 0.8, -0.3, -0.4, 0.7, 0.1],
                                 targets: [1, 2050, 2048])
        let rank = 2
        let rate: Float = 0.005
        let optimizer = try LoRAOptimizer(head: head, rank: rank, learningRate: rate, seed: 42)
        let sameSeed = try LoRAOptimizer(head: head, rank: rank, learningRate: rate, seed: 42)
        let initialA = optimizer.a
        let initialB = optimizer.b
        try expect(initialA == sameSeed.a && initialA.count == 8 && initialA.contains { $0 != 0 }, "A seeded initialization")
        try expect(initialB == [Float](repeating: 0, count: 6), "B zero initialization")

        var parameters = (initialA + initialB).map(Double.init)
        var firstMoment = parameters.map { _ in 0.0 }
        var secondMoment = firstMoment
        let aCount = initialA.count
        func loss(_ parameters: [Double]) -> Double {
            referenceLoss(reference, batch, Array(parameters[..<aCount]), Array(parameters[aCount...]), rank)
        }

        let initialLoss = try optimizer.step(batch, training: false)
        try expect(abs(Double(initialLoss) - loss(parameters)) < 2e-6, "initial loss")
        try expect(optimizer.a == initialA && optimizer.b == initialB, "evaluation leaves weights intact")

        let initial = try optimizer.lossAndGradients(batch)
        try expect(initial.loss == initialLoss && initial.gradient.a.allSatisfy({ $0 == 0 })
                   && initial.gradient.b.contains(where: { $0 != 0 }), "zero B vanishes only from the first A gradient")
        let warm = LoRAWeights(a: initialA, b: [0.12, -0.02, 0.07, 0.15, -0.08, 0.11])
        let warmOptimizer = try LoRAOptimizer(head: head, rank: rank, learningRate: rate, seed: 42, weights: warm)
        let warmResult = try warmOptimizer.lossAndGradients(batch)
        let warmParameters = (warm.a + warm.b).map(Double.init)
        try expect(abs(Double(warmResult.loss) - loss(warmParameters)) < 2e-6, "warm single-block loss")
        try compareGradients(warmResult.gradient.a + warmResult.gradient.b, parameters: warmParameters, loss: loss)
        try expect(warmOptimizer.a == warm.a && warmOptimizer.b == warm.b, "backward pass preserves both LoRA factors")
        guard updateWeights else { return }

        // Finite differences against a scalar Double implementation test the
        // full backward pass, including both norms and the mean across tokens.
        for iteration in 1...3 {
            let iterationRate = rate / Float(iteration)
            let actualLoss = try optimizer.step(batch, training: true, rate: iterationRate)
            try expect(abs(Double(actualLoss) - loss(parameters)) < 2e-6, "training returns the pre-update loss")
            var next = parameters
            for index in parameters.indices {
                var lower = parameters
                var upper = parameters
                let h = 1e-4
                lower[index] -= h
                upper[index] += h
                let gradient = (loss(upper) - loss(lower)) / (2 * h)
                firstMoment[index] = 0.9 * firstMoment[index] + 0.1 * gradient
                secondMoment[index] = 0.999 * secondMoment[index] + 0.001 * gradient * gradient
                let mean = firstMoment[index] / (1 - pow(0.9, Double(iteration)))
                let deviation = sqrt(secondMoment[index] / (1 - pow(0.999, Double(iteration))))
                next[index] -= Double(iterationRate) * mean / (deviation + 1e-8)
            }
            parameters = next
            for (actual, expected) in zip(optimizer.a + optimizer.b, parameters) {
                try expect(abs(Double(actual) - expected) < 3e-6, "Adam update matches numerical gradient")
            }
            if iteration == 1 {
                try expect(optimizer.a == initialA && optimizer.b != initialB, "zero B vanishes only from the first A gradient")
            }
        }
        let trainedLoss = try optimizer.step(batch, training: false)
        try expect(trainedLoss < initialLoss, "training reduces loss")
    }

    private static func compareGradients(_ analytical: [Float], parameters: [Double], step: Double = 1e-4,
                                         loss: ([Double]) throws -> Double) throws {
        try expect(analytical.count == parameters.count, "number of LoRA gradients")
        for index in parameters.indices {
            var lower = parameters, upper = parameters
            lower[index] -= step
            upper[index] += step
            let numerical = try (loss(upper) - loss(lower)) / (2 * step)
            try expect(abs(numerical - Double(analytical[index])) < 1e-4,
                       "gradient \(index) differs from its numerical derivative")
        }
    }

    private static func checksFrozenLogits(updateWeights: Bool) throws {
        let head = LoRAHead(inputSize: 1, hiddenSize: 1, vocabularySize: 2, epsilon: 3,
                            postNorm: nil, finalNorm: [2], output: [], outputReader: { rows in
            Array(([Float(1), -1])[rows])
        })
        let weights = LoRAWeights(a: [-2], b: [1])
        let optimizer = try LoRAOptimizer(head: head, rank: 1, learningRate: 1e-4, seed: 0, weights: weights)
        let batch = LoRAFeatures(count: 1, inputs: [1], projected: [1], residuals: [0], targets: [0])
        _ = try [Float(1), -1].withUnsafeBufferPointer {
            try optimizer.checkFrozenLogits(batch, referenceLogits: $0.baseAddress!)
        }
        do {
            _ = try [Float(-1), 1].withUnsafeBufferPointer {
                try optimizer.checkFrozenLogits(batch, referenceLogits: $0.baseAddress!)
            }
            throw Failure(message: "accepted inconsistent frozen logits")
        } catch is SuperGemError {}
        let loss = try optimizer.step(batch, training: false)
        try expect(abs(Double(loss) - log1p(exp(2.0))) < 1e-6, "training baseline uses restored LoRA")
        try expect(optimizer.a == weights.a && optimizer.b == weights.b, "frozen check preserves restored LoRA")
        guard updateWeights else { return }
        _ = try optimizer.step(batch, training: true)
        try expect(optimizer.a != weights.a && optimizer.b != weights.b, "updates both previously trained factors")
    }

    private static func stableCrossEntropy() throws {
        let head = LoRAHead(inputSize: 1, hiddenSize: 1, vocabularySize: 2, epsilon: 3,
                            postNorm: nil, finalNorm: [2], output: [30, -30])
        let optimizer = try LoRAOptimizer(head: head, rank: 1, learningRate: 1e-4, seed: 0)
        let certain = LoRAFeatures(count: 1, inputs: [1], projected: [1], residuals: [0], targets: [0])
        let mistaken = LoRAFeatures(count: 1, inputs: [1], projected: [1], residuals: [0], targets: [1])
        let certainLoss = try optimizer.step(certain, training: false)
        try expect(abs(Double(certainLoss) / log1p(exp(-60.0)) - 1) < 1e-5, "retains small loss for confident correct prediction")
        let mistakenLoss = try optimizer.step(mistaken, training: false)
        try expect(abs(mistakenLoss - 60) < 1e-5, "stable loss for confident incorrect prediction")

        let output = [Float](repeating: 0, count: 2048) + [4, -4]
        let blockedHead = LoRAHead(inputSize: 1, hiddenSize: 1, vocabularySize: output.count, epsilon: 3,
                                   postNorm: nil, finalNorm: [2], output: output)
        let blockedOptimizer = try LoRAOptimizer(head: blockedHead, rank: 1, learningRate: 1e-4, seed: 0)
        let blockedLoss = try blockedOptimizer.step(certain, training: false)
        let expected = log(2048.0 + exp(4.0) + exp(-4.0))
        try expect(abs(Double(blockedLoss) - expected) < 1e-6, "a later maximum rescales the earlier vocabulary block")
    }

    private static func rejectsMalformedBatches() throws {
        let head = LoRAHead(inputSize: 2, hiddenSize: 2, vocabularySize: 2, epsilon: 1e-5,
                            postNorm: nil, finalNorm: [1, 1], output: [1, 0, 0, 1])
        let optimizer = try LoRAOptimizer(head: head, rank: 2, learningRate: 1e-4, seed: 0)
        let initialA = optimizer.a
        let initialB = optimizer.b
        let batches: [LoRAFeatures] = [
            .init(count: 0, inputs: [], projected: [], residuals: [], targets: []),
            .init(count: 1, inputs: [1], projected: [1, 1], residuals: [0, 0], targets: [0]),
            .init(count: 1, inputs: [1, 1], projected: [1, 1], residuals: [0, 0], targets: [2]),
            .init(count: 1, inputs: [1, 1], projected: [1, 1], residuals: [0, 0], targets: [-1]),
            .init(count: 1, inputs: [1, .nan], projected: [1, 1], residuals: [0, 0], targets: [1]),
            .init(count: 1, inputs: [1, 1], projected: [.greatestFiniteMagnitude, 1],
                  residuals: [.greatestFiniteMagnitude, 0], targets: [0])
        ]
        for batch in batches {
            do {
                _ = try optimizer.lossAndGradients(batch)
                throw Failure(message: "accepted malformed or overflowing batch")
            } catch is SuperGemError {
                try expect(optimizer.a == initialA && optimizer.b == initialB, "failed step leaves weights intact")
            }
        }
    }

    private static func rejectsNonfiniteGradients() throws {
        let head = LoRAHead(inputSize: 1, hiddenSize: 2, vocabularySize: 2, epsilon: .leastNonzeroMagnitude,
                            postNorm: nil, finalNorm: [1, 1], output: [1e20, 0, 0, 1e20])
        let batch = LoRAFeatures(count: 1, inputs: [1], projected: [0, 0], residuals: [0, 0], targets: [0])
        let optimizer = try LoRAOptimizer(head: head, rank: 1, learningRate: 1e-4, seed: 1)
        let initialA = optimizer.a
        let initialB = optimizer.b
        let loss = try optimizer.step(batch, training: false)
        try expect(abs(Double(loss) - log(2.0)) < 1e-7, "forward loss is finite even if the gradient overflows")
        do {
            _ = try optimizer.lossAndGradients(batch)
            throw Failure(message: "accepted overflowing gradient")
        } catch is SuperGemError {
            try expect(optimizer.a == initialA && optimizer.b == initialB, "overflowing gradient leaves weights intact")
        }
    }

    private static func referenceLoss(
        _ head: LoRAHead, _ batch: LoRAFeatures, _ a: [Double], _ b: [Double], _ rank: Int
    ) -> Double {
        var loss = 0.0
        for row in 0..<batch.count {
            let inputOffset = row * head.inputSize
            let hiddenOffset = row * head.hiddenSize
            let bottleneck = (0..<rank).map { r in
                (0..<head.inputSize).reduce(0.0) { partial, column in
                    partial + a[r * head.inputSize + column] * Double(batch.inputs[inputOffset + column])
                }
            }
            var raw = (0..<head.hiddenSize).map { channel in
                (0..<rank).reduce(Double(batch.projected[hiddenOffset + channel])) { partial, r in
                    partial + b[channel * rank + r] * bottleneck[r]
                }
            }
            func normalized(_ values: [Double], weights: [Float]) -> [Double] {
                let meanSquare = values.reduce(0.0) { $0 + $1 * $1 } / Double(values.count)
                let scale = sqrt(meanSquare + Double(head.epsilon))
                return zip(values, weights).map { $0.0 / scale * Double($0.1) }
            }
            if let postNorm = head.postNorm {
                raw = normalized(raw, weights: postNorm)
            }
            for channel in raw.indices {
                raw[channel] = (raw[channel] + Double(batch.residuals[hiddenOffset + channel])) * Double(head.layerScale)
            }
            let hidden = normalized(raw, weights: head.finalNorm)
            let softcap = Double(head.logitSoftcap)
            let logits = (0..<head.vocabularySize).map { token in
                let score = hidden.indices.reduce(0.0) { partial, channel in
                    partial + Double(head.output[token * head.hiddenSize + channel]) * hidden[channel]
                }
                return softcap > 0 ? softcap * tanh(score / softcap) : score
            }
            let maximum = logits.max()!
            let normalizer = logits.reduce(0.0) { $0 + exp($1 - maximum) }
            loss += log(normalizer) + maximum - logits[Int(batch.targets[row])]
        }
        return loss / Double(batch.count)
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }
}
