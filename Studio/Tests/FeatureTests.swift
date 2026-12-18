import Foundation

enum FeatureTests {
    static func run(_ url: URL) throws {
        let header = try StudioGGUF(url: url)
        let head = try header.trainingHead()
        let frozen = try FrozenTrainingModel(header: header, head: head, limit: 2048)
        let optimizer = try LoRAOptimizer(head: head, rank: 8, learningRate: 1e-4, seed: 1)
        let sample = StudioRecord(messages: [
            StudioMessage(role: .user, text: UUID().uuidString),
            StudioMessage(role: .assistant, text: (0..<7).map { _ in UUID().uuidString }.joined(separator: " "))
        ])
        let seq = try frozen.sequences([sample])[0]
        var observed = [Int32]()
        var maxError: Float = 0
        try frozen.features(seq) { batch, logits in
            guard let logits else { throw SuperGemError("Missing logits") }
            let t = Int(batch.targets[0])
            let one = LoRAFeatures(count: 1, inputs: Array(batch.inputs.prefix(head.inputSize)),
                                   projected: Array(batch.projected.prefix(head.hiddenSize)),
                                   residuals: Array(batch.residuals.prefix(head.hiddenSize)), targets: [Int32(t)])
            let estimate = try optimizer.step(one, training: false)
            let values = UnsafeBufferPointer(start: logits, count: head.vocabularySize)
            let m = values.max()!
            let exact = Float(log(values.reduce(0.0) { $0 + exp(Double($1 - m)) })) + m - values[t]
            maxError = max(maxError, abs(exact - estimate))
            print("Batch", batch.count, "ref", exact, "head", estimate)
            observed += batch.targets
        }
        guard observed == seq.target, maxError < 0.1 else { throw SuperGemError("Feature mismatch \(maxError)") }
        print("Aligned all \(observed.count) targets, max loss delta \(maxError)")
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
