import Foundation

struct DecoderInput {
    let values: [Float]
    let targets: [Int32]
    var reference = [Float]()
}

/// Replays just the selected decoder suffix above llama.cpp's frozen boundary.
/// A checkpoint per block bounds memory independently of attention/FFN internals.
final class DecoderSuffix {
    typealias Factors = DecoderPass.Factors
    let layouts: [DecoderLayout]
    let head: LoRAHead
    let targets: [StudioAdapter.Target]
    var first: Int { layouts[0].index }
    private let header: StudioGGUF
    let metal: MetalTraining?
    private var retained = [Int: [String: [Float]]]()
    private var remaining: Int

    init(header: StudioGGUF, head: LoRAHead, targets: [StudioAdapter.Target], useMetal: Bool = false) throws {
        guard let first = targets.map(\.layer).min(), first > 0, first < header.blockCount,
              header.blockCount - first <= TrainingOptions.maximumBlocks else { throw StudioAdapter.Failure.incompatible }
        self.header = header
        self.head = head
        self.targets = targets
        layouts = try (first..<header.blockCount).map { try DecoderLayout(header: header, index: $0, hidden: head.hiddenSize) }
        guard Set(targets).isSubset(of: layouts.flatMap(\.targets)) else { throw StudioAdapter.Failure.incompatible }
        metal = useMetal ? try MetalTraining.make(header: header, head: head, layouts: layouts) : nil
        remaining = metal == nil ? min(3 * 1_024 * 1_048_576, Int(ProcessInfo.processInfo.physicalMemory / 6)) : 0
    }

    private func tensors(_ layout: DecoderLayout) throws -> [String: [Float]] {
        if let cached = retained[layout.index] { return cached }
        let weights = try header.readLayerWeights(layout.names)
        if layout.weightBytes <= remaining {
            retained[layout.index] = weights
            remaining -= layout.weightBytes
        }
        return weights
    }

    /// The reference is always the unadapted base, including during continuation.
    /// The first target checks every logit, not just the predicted token.
    func checkBase(_ input: DecoderInput) throws -> Float {
        guard input.reference.count == head.vocabularySize, let token = input.targets.first else {
            throw LocalEngineError.generation
        }
        let rows = input.values.count / head.hiddenSize - input.targets.count + 1
        guard rows > 0 else { throw LocalEngineError.generation }
        let base = DecoderInput(values: Array(input.values.prefix(rows * head.hiddenSize)),
                                targets: [token], reference: input.reference)
        return try evaluate(base, adapters: [:], derivatives: false, check: true).loss
    }

    func evaluate(_ input: DecoderInput, adapters: Factors, derivatives: Bool,
                  check: Bool = false) throws -> (loss: Float, gradients: Factors) {
        let h = head.hiddenSize
        let rows = input.values.count / h
        let count = input.targets.count
        guard count > 0, input.values.count == h * rows, count <= rows, rows <= 16_384,
              input.targets.allSatisfy({ $0 >= 0 && Int($0) < head.vocabularySize }),
              (!check || input.reference.count == head.vocabularySize) else { throw LocalEngineError.generation }
        if let result = try metal?.decoder(input, adapters: adapters, derivatives: derivatives, check: check) {
            return result
        }
        var state = input.values
        var checkpoints = [[Float]]()
        var saved = [DecoderPass]()
        // Short examples can keep their forward tape. Long ones reconstruct a
        // single layer at a time from the actual original sequence, never a slice.
        let retainTape = derivatives && layouts.reduce(0) { $0 + $1.weightBytes } <= 3 * 1_024 * 1_048_576
            && rows * layouts.count * max(h, layouts.map(\.width).max() ?? h) <= 8_388_608
        for layout in layouts {
            try Task.checkCancellation()
            if derivatives && !retainTape { checkpoints.append(state) }
            let pass = try DecoderPass(state, layout: layout, weights: tensors(layout), epsilon: head.epsilon,
                                       adapters: adapters, recording: retainTape)
            state = pass.output
            if retainTape { saved.append(pass) }
        }
        let norm = try RMSNormalization(Array(state.suffix(count * h)), rows: count, width: h, epsilon: head.epsilon)
        let hidden = norm.applying(head.finalNorm)
        var loss = 0.0
        var upstream = [Float]()
        if derivatives { upstream.reserveCapacity(count * h) }
        for start in stride(from: 0, to: count, by: 256) {
            let end = min(start + 256, count)
            let fraction = Double(end - start) / Double(count)
            let value = try input.reference.withUnsafeBufferPointer { reference in
                try LoRAOptimizer.crossEntropy(head: head, Array(hidden[(start * h)..<(end * h)]),
                    targets: Array(input.targets[start..<end]), training: derivatives,
                    referenceLogits: check && start == 0 ? reference.baseAddress : nil)
            }
            loss += Double(value.loss) * fraction
            if let gradient = value.gradient {
                upstream += gradient.map { $0 * Float(fraction) }
            }
        }
        guard derivatives else { return (Float(loss), [:]) }
        var gradient = [Float](repeating: 0, count: (rows - count) * h)
        gradient += norm.backward(upstream, weights: head.finalNorm)
        var result = Factors()
        for layout in layouts.reversed() {
            try Task.checkCancellation()
            let tape: DecoderPass
            if retainTape { tape = saved.removeLast() }
            else {
                tape = try DecoderPass(checkpoints.removeLast(), layout: layout, weights: tensors(layout),
                                       epsilon: head.epsilon, adapters: adapters, recording: true)
            }
            gradient = try tape.backward(gradient, into: &result)
        }
        guard result.keys == adapters.keys else { throw StudioAdapter.Failure.incompatible }
        for delta in result.values {
            try LoRAOptimizer.checkFinite(delta.a)
            try LoRAOptimizer.checkFinite(delta.b)
        }
        return (Float(loss), result)
    }
}

/// The gradient for each complete reply is weighted by its token count.
/// Do not split a reply into independent samples at a minibatch boundary.
final class DecoderOptimizer {
    typealias Factors = DecoderPass.Factors
    private struct Pair {
        var a: AdamParameters
        var b: AdamParameters
        var da: [Float] = []
        var db: [Float] = []
    }
    private var pairs = [String: Pair]()
    private var iteration = 0
    private(set) var pending = 0
    var weights: Factors { pairs.mapValues { LoRAWeights(a: $0.a.values, b: $0.b.values) } }

    init(targets: [StudioAdapter.Target], rank: Int, starting: Factors?) throws {
        var rng = SplitMix64(state: 23071)
        guard !targets.isEmpty, starting == nil || starting?.count == targets.count else { throw StudioAdapter.Failure.incompatible }
        for target in targets {
            let key = target.key
            guard pairs[key] == nil else { throw StudioAdapter.Failure.invalid }
            let a: [Float], b: [Float]
            if let starting {
                guard let pair = starting[key], pair.a.count == target.input * rank,
                      pair.b.count == target.output * rank else { throw StudioAdapter.Failure.incompatible }
                a = pair.a
                b = pair.b
            } else {
                let bound = 1 / sqrtf(Float(target.input))
                a = (0..<(rank * target.input)).map { _ in (2 * rng.unitFloat() - 1) * bound }
                b = [Float](repeating: 0, count: rank * target.output)
            }
            pairs[key] = Pair(a: AdamParameters(a), b: AdamParameters(b))
        }
    }

    func accumulate(_ gradients: Factors, tokens: Int) throws {
        guard tokens > 0, Set(pairs.keys) == Set(gradients.keys) else { throw StudioAdapter.Failure.incompatible }
        for (key, g) in gradients {
            guard var pair = pairs.removeValue(forKey: key), pair.a.values.count == g.a.count,
                  pair.b.values.count == g.b.count else { throw StudioAdapter.Failure.incompatible }
            if pending == 0 {
                pair.da = g.a.map { $0 * Float(tokens) }
                pair.db = g.b.map { $0 * Float(tokens) }
            } else {
                for i in g.a.indices { pair.da[i] += g.a[i] * Float(tokens) }
                for i in g.b.indices { pair.db[i] += g.b[i] * Float(tokens) }
            }
            pairs[key] = pair
        }
        pending += tokens
    }

    func flush(rate: Float, metal: MetalTraining? = nil) throws {
        guard pending > 0 else { return }
        let update = AdamUpdate(iteration: iteration + 1, learningRate: rate)
        let inverse = 1 / Float(pending)
        let keys = Array(pairs.keys)
        var changes = [(AdamParameters, [Float])]()
        for key in keys {
            try Task.checkCancellation()
            guard let pair = pairs[key] else { throw StudioAdapter.Failure.invalid }
            changes.append((pair.a, pair.da.map { $0 * inverse }))
            changes.append((pair.b, pair.db.map { $0 * inverse }))
        }
        let next = try AdamParameters.applying(changes, update: update, metal: metal)
        try Task.checkCancellation()
        for (i,key) in keys.enumerated() {
            pairs[key] = Pair(a: next[2*i], b: next[2*i+1])
        }
        pending = 0
        iteration += 1
    }
}
