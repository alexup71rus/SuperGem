import Foundation

enum FeatureTests {
    static func run(_ url: URL) throws {
        let header = try StudioGGUF(url: url)
        try checkReplay(header, blocks: 1)
        if header.supportsTwoBlocks { try checkReplay(header, blocks: 2) }
    }

    private static func checkReplay(_ header: StudioGGUF, blocks: Int) throws {
        let head = try header.trainingHead(blocks: blocks)
        let frozen = try FrozenTrainingModel(header: header, head: head, limit: 2048)
        func factor(_ count: Int) -> [Float] {
            (0..<count).map { Float($0 % 11 - 5) / 32 }
        }
        let rank = 4
        let b = factor(head.hiddenSize * rank)
        let initial = LoRAWeights(a: factor(head.inputSize * rank), b: b,
                                  previous: head.tail.map { (factor($0.previousWidth * rank), b) })
        let optimizer = try LoRAOptimizer(head: head, rank: rank, learningRate: 1e-4, seed: 1, weights: initial)
        let sample = StudioRecord(messages: [
            StudioMessage(role: .user, text: String(repeating: "Count the red, blue and green squares. ", count: 32)),
            StudioMessage(role: .assistant, text: String(repeating: "Red: two. Blue: three. Green: four. ", count: 32))
        ])
        guard let rendered = try frozen.sequences([sample]).first, rendered.prefix.count >= 129,
              rendered.target.count >= 131 else { throw SuperGemError("Replay fixture is too short") }
        // The first target uses logits at input position 128. Its preceding
        // convolution history is in the previous chunk, which produces no logits.
        let seq = TrainingSequence(sourceIndex: 0, prefix: Array(rendered.prefix.prefix(129)),
                                   target: Array(rendered.target.prefix(131)))
        var observed = [Int32]()
        var chunkSizes = [Int]()
        var maxError: Float = 0
        try frozen.features(seq) { batch, logits in
            guard let logits, let target = batch.targets.first else { throw SuperGemError("Missing logits or targets") }
            let estimate = try optimizer.checkFrozenLogits(batch, referenceLogits: UnsafePointer(logits))
            let values = UnsafeBufferPointer(start: logits, count: head.vocabularySize)
            let m = Double(values.max()!)
            let exact = Float(log(values.reduce(0.0) { $0 + exp(Double($1) - m) }) + m - Double(values[Int(target)]))
            maxError = max(maxError, abs(exact - estimate))
            chunkSizes.append(batch.count)
            observed += batch.targets
        }
        guard chunkSizes == [128, 3], observed == seq.target, maxError < 0.1,
              optimizer.a == initial.a, optimizer.b == initial.b,
              optimizer.previous?.a == initial.previous?.a, optimizer.previous?.b == initial.previous?.b else {
            throw SuperGemError("Feature mismatch for \(blocks) blocks, chunks \(chunkSizes), max loss delta \(maxError)")
        }
        print("Blocks", blocks, "aligned targets", observed.count, "chunks", chunkSizes, "max loss delta", maxError)
    }
}

extension FeatureTests {
    static func roundTrip(_ url: URL) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        defer { try? FileManager.default.removeItem(at: path) }
        let m = { UUID().uuidString }
        let tool = StudioTool(name: "fn", summary: "", parameters: #"{"type":"object"}"#)
        let call = StudioCall(name: tool.name)
        let row = StudioRecord(messages: [
            .init(role: .user, text: m()), .init(role: .assistant, calls: [call]),
            .init(role: .tool, text: m(), resultFor: call.id), .init(role: .assistant, text: m())
        ], tools: [tool])
        let train = TrainingJob(settings: .init(rank: 8, epochs: 3, rate: 0.0005, context: 2048, batch: 64, blocks: 1),
                                records: [row], target: path, name: "test")
        let result = try StudioTrainer.run(model: url, job: train) { event in
            if case let .progress(text, _) = event { print(text) }
        }
        let file = try StudioGGUF(url: path)
        guard file.kind == "adapter", file.baseHash == result.sha256, result.tokens > 3, result.steps > 1, result.before > result.after else {
            throw SuperGemError("Training failed")
        }
        let engine = LocalEngine()
        let input = [Turn(role: "user", text: m())]
        for strength: Float in [0, 0.5, 1, 0] {
            let option = LocalOptions(temperature: 0, maxOutputTokens: 32, adapter: .init(url: path, scale: strength))
            _ = try await engine.generate(file: url, family: .auto, messages: input, tools: [], thinking: false,
                                          options: option, onText: { _ in })
            let reuse = await engine.reusedTokenCount
            guard reuse == 0 else { throw SuperGemError("Reused stale KV cache") }
        }
        let loads = await engine.weightLoadCount
        await engine.unload()
        guard loads == 1 else { throw SuperGemError("Reopened base model") }
        print("PASS", file.architecture, result.before, "->", result.after, "steps", result.steps)
    }
}
