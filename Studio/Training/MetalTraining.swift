import Foundation

/// One job owns a read-only copy of its frozen weight matrices. The same
/// matrices are reused for the initial check, training and snapshot evaluation.
final class MetalTraining {
    typealias Factors = DecoderPass.Factors
    typealias Result = (loss: Float, gradients: Factors)
    let math: MetalMath
    private let head: LoRAHead
    private let layouts: [DecoderLayout]
    private let output: MetalMatrix
    private let finalNorm: MetalMatrix
    private let postNorm: MetalMatrix?
    private let weights: [String: MetalMatrix]
    private(set) var active = true
    private(set) var passes = 0
    private(set) var fallbacks = 0

    static func compactEngine(header: StudioGGUF, head: LoRAHead) throws -> MetalTraining? {
        var layouts = [DecoderLayout]()
        if let tail = head.tail {
            guard let last = try? DecoderLayout(header: header, index: header.blockCount - 1, hidden: head.hiddenSize),
                  case .shortConv(let size) = last.mixer, size == tail.kernel,
                  last.width == head.inputSize else { return nil }
            layouts.append(last)
        }
        return try make(header: header, head: head, layouts: layouts)
    }

    static func make(header: StudioGGUF, head: LoRAHead, layouts: [DecoderLayout]) throws -> MetalTraining? {
        let qwen = header.architecture == "qwen35"
        let elements = head.hiddenSize * head.vocabularySize
        guard qwen || ["lfm2","lfm3"].contains(header.architecture),
              head.logitSoftcap == 0, head.layerScale == 1,
              head.outputReader != nil || head.output.count == elements,
              head.finalNorm.count == head.hiddenSize, let math = MetalMath(qwen: qwen) else { return nil }
        guard layouts.reduce(elements * 4, { $0 + $1.weightBytes }) <= math.weightLimit else { return nil }
        for layout in layouts {
            switch layout.mixer {
            case let .delta(_, _, dimension, _):
                guard qwen, dimension == 128 else { return nil }
            case let .attention(geo, _, _, _, joint):
                guard joint == qwen, geo.rotated <= geo.dimension, geo.rotated.isMultiple(of: 2),
                      geo.rotated >= 0, geo.window >= 0, geo.window <= Int(UInt32.max) else { return nil }
            case .shortConv: break
            }
        }
        do { return try MetalTraining(math, head: head, header: header, layouts: layouts) }
        catch is MetalTrainingError { return nil }
    }

    private init(_ math: MetalMath, head: LoRAHead, header: StudioGGUF, layouts: [DecoderLayout]) throws {
        self.math = math
        self.head = head
        self.layouts = layouts
        output = try math.uploadOutput(head)
        finalNorm = try math.upload(head.finalNorm, columns: head.hiddenSize)
        let post = head.tail == nil ? head.postNorm : head.tail?.previousNorm
        postNorm = try post.map { try math.upload($0, columns: head.hiddenSize) }
        var buffers = [String: MetalMatrix]()
        for layout in layouts {
            try Task.checkCancellation()
            for (name, tensor) in try header.readLayerWeights(layout.names) {
                guard let cols = header.decodedShape(name)?.first else { throw MetalTrainingError.shape }
                buffers[name] = try math.upload(tensor, columns: cols)
            }
        }
        weights = buffers
    }

    /// The caller can replay on CPU because no live parameters are modified
    /// until all command buffers have completed and their outputs are finite.
    func encode<T>(_ work: (MetalBatch) throws -> T) throws -> T? {
        guard active else { return nil }
        do { return try autoreleasepool { try work(MetalBatch(math)) } }
        catch MetalTrainingError.capacity { fallbacks += 1 }
        catch MetalTrainingError.device { fallbacks += 1; active = false }
        return nil
    }

    func decoder(_ input: DecoderInput, adapters: Factors, derivatives: Bool, check: Bool) throws -> Result? {
        let rows = input.values.count / head.hiddenSize
        // Keep the number of MPS kernel specializations bounded. Both mixers
        // are causal. Right padding cannot influence real tokens, and its
        // output gradient is zero. No position or token in the prompt changes.
        let n = (rows + 63) / 64 * 64
        // Preflight even the smallest independent group before allocation.
        for layout in layouts {
            if case let .attention(_, heads, kv, _, _) = layout.mixer,
               n * n * (heads / kv) * 4 * (derivatives ? 2 : 1) > math.scratchLimit {
                fallbacks += 1
                return nil
            }
        }
        return try encode { batch in
            let x = try math.upload(input.values, columns: head.hiddenSize)
            let padded = try n == rows ? x : batch.resize(x, rows: n, fromEnd: false)
            let positions = n == rows ? [] : Array((rows-input.targets.count)..<rows)
            return try evaluate(batch, padded, targets: input.targets, adapters: adapters, derivatives: derivatives,
                                reference: check ? input.reference : nil, positions: positions)
        }
    }

    func compact(_ features: LoRAFeatures, current: LoRAWeights, targets: [StudioAdapter.Target],
                 derivatives: Bool, reference: UnsafePointer<Float>?) throws -> (Float, LoRAWeights?)? {
        let h = head.hiddenSize
        let span = features.residuals.count / h
        let count = features.count
        let width = head.tail?.previousWidth ?? head.inputSize
        guard count > 0, span > 0, span <= Int32.max,
              features.targets.count == count, features.inputs.count == span * width,
              features.residuals.count == span * h, features.projected.count == span * h,
              features.targets.allSatisfy({ $0 >= 0 && Int($0) < head.vocabularySize }),
              let first = targets.first, let last = targets.last else { throw MetalTrainingError.shape }
        var adapters = [last.key: current]
        if let tail = head.tail {
            guard let prev = current.previous, targets.count == 2, layouts.count == 1,
                  features.positions.count == count, Set(features.positions).count == count,
                  features.positions.allSatisfy({ $0 >= tail.kernel - 1 && $0 < span }) else { return nil }
            adapters[first.key] = LoRAWeights(a: prev.a, b: prev.b)
        } else if count != span || targets.count != 1 { throw MetalTrainingError.shape }
        if reference != nil { adapters = [:] }
        let result = try encode { batch in
            let inputs = try math.upload(features.inputs, columns: width)
            let base = try math.upload(features.projected, columns: h)
            let residual = try math.upload(features.residuals, columns: h)
            let logits = reference.map { Array(UnsafeBufferPointer(start: $0, count: head.vocabularySize)) }
            return try evaluate(batch, inputs, targets: features.targets, adapters: adapters, derivatives: derivatives,
                                reference: logits, positions: head.tail == nil ? [] : features.positions,
                                projected: (base, residual, first.key))
        }
        guard let result else { return nil }
        var delta = result.gradients[last.key]
        if first.key != last.key, let p = result.gradients[first.key] { delta?.previous = (p.a, p.b) }
        return (result.loss, delta)
    }

    private func evaluate(_ batch: MetalBatch, _ input: MetalMatrix, targets: [Int32], adapters: Factors,
                          derivatives: Bool, reference: [Float]?,
                          positions: [Int], projected: (MetalMatrix, MetalMatrix, String)? = nil) throws -> Result {
        let tape = MetalDecoder(batch: batch, epsilon: head.epsilon, adapters: adapters)
        var reverse = [MetalDecoder.Backward]()
        var x = input
        if let (base, residual, key) = projected {
            let (raw, back) = try tape.projected(input, base: base, key: key)
            if derivatives { reverse.append(back) }
            x = raw
            if let postNorm {
                let (normalized, undo) = try tape.norm(raw, postNorm)
                x = normalized
                if derivatives { reverse.append(undo) }
            }
            x = try batch.add(x, residual)
        }
        // For long replies, keep layer inputs and reconstruct a single
        // backward closure at a time instead of retaining the whole tape.
        let tapeBytes = layouts.reduce(0) { partial, layer in
            var floats = 10 * layer.hidden + 3 * layer.width
            if case let .delta(keys, values, d, _) = layer.mixer {
                floats += (4 * keys + 6 * values + values * d / MetalDelta.stride) * d
            }
            return partial + input.rows * floats * 4
        }
        let checkpoint = derivatives && tapeBytes > math.scratchLimit / 2
        for layout in layouts {
            let state = x
            let (next, back) = try tape.layer(state, layout: layout, weights: weights, recording: derivatives && !checkpoint)
            x = next
            if checkpoint {
                reverse.append { [weights] dy in
                    let (_, redo) = try tape.layer(state, layout: layout, weights: weights)
                    return try redo(dy)
                }
            } else if derivatives { reverse.append(back) }
        }
        let rows = x.rows
        let n = targets.count
        let selected = try positions.isEmpty ? batch.resize(x, rows: n) : batch.select(x, positions: positions, span: rows, reverse: false)
        let (hidden, backNorm) = try tape.norm(selected, finalNorm)
        let loss = try batch.empty(n, 1)
        let labels = try math.upload(targets, columns: 1)
        let dh = try derivatives ? batch.empty(n, head.hiddenSize) : nil
        var first: MetalMatrix?
        // Never allocate reply length × vocabulary for the whole answer.
        // All tiles share one normalization by the total real target count.
        for start in stride(from: 0, to: n, by: 128) {
            let range = start..<min(n, start + 128)
            let logits = try batch.product(hidden.slice(range), output, transB: true)
            if reference != nil, start == 0 { first = try logits.slice(0..<1) }
            try objective(batch, logits, labels: labels.slice(range), loss: loss.slice(range),
                          gradient: dh?.slice(range), total: n)
        }
        if let dh {
            let dy = try backNorm(dh)
            var grad = try positions.isEmpty ? batch.resize(dy, rows: rows) : batch.select(dy, positions: positions, span: rows, reverse: true)
            while let op = reverse.popLast() { grad = try op(grad) }
        }
        try batch.finish()
        if let reference {
            guard let first, first.cols == reference.count else { throw MetalTrainingError.shape }
            var squared = 0.0
            for (a,b) in zip(first.read(), reference) {
                let delta = Double(a) - Double(b)
                squared += delta * delta
            }
            try LoRAOptimizer.checkLogits(squared, vocabulary: reference.count)
        }
        let costs = loss.read()
        guard costs.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw LoRAOptimizer.nonFiniteError() }
        var result = Factors()
        if derivatives {
            guard Set(tape.gradients.keys) == Set(adapters.keys) else { throw StudioAdapter.Failure.incompatible }
            for (key, (a,b)) in tape.gradients {
                let da = a.read(), db = b.read()
                try LoRAOptimizer.checkFinite(da)
                try LoRAOptimizer.checkFinite(db)
                result[key] = LoRAWeights(a: da, b: db)
            }
        }
        passes += 1
        return (Float(costs.reduce(0.0) { $0 + Double($1) } / Double(n)), result)
    }

    private func objective(_ batch: MetalBatch, _ logits: MetalMatrix, labels: MetalMatrix,
                           loss: MetalMatrix, gradient: MetalMatrix?, total: Int) throws {
        // A single sum over 128k token weights loses small contributions.
        // Reduce smaller vocabulary shards in parallel, then combine the sums.
        var parts = 1
        while parts < 64 && logits.cols / parts > 2048 && logits.cols.isMultiple(of: parts * 2) { parts *= 2 }
        let width = logits.cols / parts
        let delta = try gradient == nil ? batch.empty(1, 1) : batch.empty(logits.rows * parts, width)
        let p = [UInt32(logits.cols), gradient == nil ? 0 : UInt32(width), UInt32(logits.rows), UInt32(total)]
        try batch.kernel("objective", [logits,labels,loss,delta], p, count: logits.rows, grouped: true)
        if let gradient {
            let partial = try batch.product(delta, output, batch: parts)
            try batch.kernel("sumParts", [partial,gradient], [UInt32(gradient.count),UInt32(parts)], count: gradient.count)
        }
    }
}
