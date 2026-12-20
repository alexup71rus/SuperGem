import Foundation

/// Fixed tensors, synthetic input, read-only model. No optimizer step.
enum DecoderTests {
    static func run(_ url: URL) throws {
        let header = try StudioGGUF(url: url)
        guard let options = header.trainingOptions, options.maxBlocks >= 4 else {
            throw SuperGemError("Missing multi-block support \(header.architecture): \(header.trainingOptions?.maxBlocks ?? 0)")
        }
        let hash = try StudioAdapter.checksum(of: url) {}
        let base = try StudioAdapter.inspectBase(at: url, checksum: hash)
        let head = try header.trainingHead()
        let frozen = try FrozenTrainingModel(header: header, head: head, limit: 1024)
        let prompt = try frozen.tokenize(String(repeating: "Red cups and green cups. ", count: 60))
        let target = try frozen.tokenize("A few green cups.")
        for blocks in [4, 8] where blocks <= options.maxBlocks {
            try test(header: header, head: head, options: options, base: base, frozen: frozen,
                     blocks: blocks, prefix: Array(prompt.prefix(blocks == 4 ? 263 : 19)), targets: Array(target.prefix(3)))
        }
    }

    private static func test(header: StudioGGUF, head: LoRAHead, options: TrainingOptions, base: StudioAdapter.Base,
                             frozen: FrozenTrainingModel, blocks: Int, prefix: [Int32], targets: [Int32]) throws {
        let names = options.available(blocks: blocks)
        let rank = 8
        try options.validate(blocks: blocks, projections: names, rank: rank)
        let matrices = try options.targets(blocks: blocks, projections: names)
        guard matrices.count >= blocks * 3, Set(matrices.map(\.layer)).count == blocks, names.contains("attn_q") else {
            throw SuperGemError("Missing projection in \(blocks) blocks")
        }
        let decoder = try DecoderSuffix(header: header, head: head, targets: matrices)
        let sequence = TrainingSequence(sourceIndex: 0, prefix: prefix, target: targets)
        let input = try frozen.boundary(sequence, before: decoder.first, reference: true)
        let unadapted = try decoder.checkBase(input)
        let next = try frozen.boundary(sequence, before: decoder.first, reference: false)
        guard next.reference.isEmpty, next.targets == input.targets, next.values == input.values else {
            throw SuperGemError("The frozen prefix changed without a requested logit")
        }
        let initial = try DecoderOptimizer(targets: matrices, rank: rank, starting: nil)
        let gradients = try decoder.evaluate(input, adapters: initial.weights, derivatives: true)
        guard gradients.gradients.count == matrices.count,
              gradients.gradients.values.allSatisfy({ $0.b.contains(where: { $0 != 0 }) && !$0.a.contains(where: { $0 != 0 }) }) else {
            throw SuperGemError("Missing derivative at initial B = 0")
        }

        try initial.accumulate(gradients.gradients, tokens: targets.count)
        guard initial.pending == targets.count else { throw SuperGemError("Missing complete-reply gradient") }
        let sparse = try options.targets(blocks: blocks, projections: ["attn_q", "attn_v"])
        guard !sparse.isEmpty, sparse.count < matrices.count,
              sparse.allSatisfy({ ["attn_q", "attn_v"].contains($0.projection) }) else {
            throw SuperGemError("Sparse attention target selection failed")
        }
        // Deliberately nonzero factors, unrelated to the gradients. Exercise all
        // projections and check the same serialized weights on both backends.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        defer { try? FileManager.default.removeItem(at: path) }
        var random = SplitMix64(state: 902)
        var fixed = initial.weights
        for matrix in matrices {
            let b = (0..<(rank * matrix.output)).map { _ in (random.unitFloat() - 0.5) * 0.02 }
            fixed[matrix.key] = LoRAWeights(a: fixed[matrix.key]!.a, b: b)
        }
        try StudioGGUF.writeAdapter(to: path, name: "Synthetic", architecture: header.architecture,
                                    baseHash: base.checksum, rank: rank, targets: matrices, weights: fixed, replaceExisting: false)
        let decoded = try StudioGGUF.readAdapter(from: path, against: base, rank: rank, targets: matrices)
        let restored = try DecoderOptimizer(targets: matrices, rank: rank, starting: decoded)
        let native = try frozen.reference(sequence, before: decoder.first, adapter: path)
        guard native.reference.count == head.vocabularySize, native.reference != input.reference else {
            throw SuperGemError("Runtime did not apply the adapter")
        }
        let check = try decoder.evaluate(native, adapters: restored.weights, derivatives: true, check: true)
        guard check.gradients.values.allSatisfy({ $0.a.contains(where: { $0 != 0 }) && $0.b.contains(where: { $0 != 0 }) }) else {
            throw SuperGemError("Warm start lost a projection gradient")
        }
        if blocks == 8 {
            // Differentiate the complete loss through all intervening mixers.
            // Perturb immutable fixture copies only. No optimizer step is taken.
            let firstBlock = matrices.filter { $0.layer == decoder.first }
            guard let key = firstBlock.first(where: { !$0.projection.hasPrefix("ffn_") })?.key,
                  let g = check.gradients[key], let w = decoded[key] else { throw LocalEngineError.generation }
            let norm = sqrt((g.a + g.b).reduce(0.0) { $0 + Double($1) * Double($1) })
            guard norm > 0 else { throw SuperGemError("Missing earliest block gradient") }
            let step = Float(0.003 / max(1, norm))
            func along(_ step: Float) throws -> Float {
                var copy = decoded
                let a = zip(w.a, g.a).map { $0 + step * $1 / Float(norm) }
                let b = zip(w.b, g.b).map { $0 + step * $1 / Float(norm) }
                copy[key] = .init(a: a, b: b)
                return try decoder.evaluate(native, adapters: copy, derivatives: false).loss
            }
            let estimate = try Double(along(step) - along(-step)) / (2 * Double(step))
            print("Earliest projection", key, "analytic", norm, "central difference", estimate)
            guard abs(estimate - norm) < 0.003 + norm * 0.04 else {
                throw SuperGemError("End-to-end gradient mismatch")
            }
        }
        let first = DecoderInput(values: Array(native.values.prefix(prefix.count * head.hiddenSize)),
                                 targets: [targets[0]], reference: native.reference)
        let adapted = try decoder.evaluate(first, adapters: restored.weights, derivatives: false, check: true).loss
        func loss(_ logits: [Float]) -> Float {
            let maximum = Double(logits.max()!)
            return Float(log(logits.reduce(0.0) { $0 + exp(Double($1) - maximum) }) + maximum - Double(logits[Int(targets[0])]))
        }
        let delta = abs(adapted - loss(native.reference))
        let baseDelta = abs(unadapted - loss(input.reference))
        print(header.architecture, "blocks", blocks, "matrices", matrices.count, "rows", prefix.count,
              "base loss delta", baseDelta, "adapter loss delta", delta)
        guard baseDelta < 0.35, delta < 0.35 else { throw SuperGemError("Native decoder mismatch") }
    }
}
