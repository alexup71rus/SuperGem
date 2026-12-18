import Foundation
import llama

/// Measure the saved adapter using llama.cpp alone, with a fresh model/context.
/// Feeding the same target tokens catches transposed matrices, incorrect scale,
/// and adapters that load successfully but have no effect on inference.
enum ReplayTests {
    static func run(_ url: URL) throws {
        let key = UUID().uuidString
        let tool = StudioTool(name: "fn", summary: "", parameters: #"{"type":"object"}"#)
        let call = StudioCall(name: tool.name)
        let record = StudioRecord(messages: [
            .init(role: .user, text: (0..<8).map { _ in UUID().uuidString }.joined(separator: " ")),
            .init(role: .assistant, calls: [call]),
            .init(role: .tool, text: "0", resultFor: call.id),
            .init(role: .assistant, text: (0..<8).map { _ in UUID().uuidString }.joined(separator: " "))
        ], tools: [tool])
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(key + ".gguf")
        let next = path.deletingPathExtension().appendingPathExtension("continued.gguf")
        defer {
            try? FileManager.default.removeItem(at: path)
            try? FileManager.default.removeItem(at: next)
        }
        let header = try StudioGGUF(url: url)
        let blocks = header.supportsTwoBlocks ? 2 : 1
        let job = TrainingJob(settings: .init(epochs: 2, rate: 0.0005, context: 2048, batch: 64, blocks: blocks),
                              records: [record], target: path, name: key)
        let summary = try StudioTrainer.run(model: url, job: job, send: { _ in })
        let original = try StudioAdapter.read(from: path)
        var continued = TrainingJob(settings: job.settings, records: job.records, target: next, name: key,
                                    startingAdapter: path, startingDigest: summary.adapterDigest)
        continued.settings.epochs = 1
        continued.settings.rate = 0.0001
        let resumed = try StudioTrainer.run(model: url, job: continued, send: { _ in })
        guard try StudioAdapter.read(from: path) == original, summary.adapterDigest?.count == 32,
              resumed.adapterDigest?.count == 32, resumed.adapterDigest != summary.adapterDigest,
              resumed.steps > 0, resumed.tokens == summary.tokens else {
            throw SuperGemError("Warm start changed the source file or skipped training")
        }
        let sequences: [TrainingSequence] = try autoreleasepool {
            let engine = try FrozenTrainingModel(header: header, head: header.trainingHead(), limit: 2048)
            return try engine.sequences([record])
        }
        guard sequences.count == 2, sequences[0].prefix.count > 128, sequences[1].target.count > 128,
              sequences.reduce(0, { $0 + $1.target.count }) == summary.tokens else {
            throw SuperGemError("Expected a multi-batch prompt and two masked completions")
        }
        var params = llama_model_default_params()
        params.n_gpu_layers = -1
        params.load_mode = LLAMA_LOAD_MODE_MMAP
        guard let model = llama_model_load_from_file(url.path, params) else { throw LocalEngineError.load }
        defer { llama_model_free(model) }
        guard let input = fopen(path.path, "rb") else { throw StudioAdapter.Failure.load }
        defer { fclose(input) }
        guard let weights = llama_adapter_lora_init_from_file_ptr(model, input) else { throw StudioAdapter.Failure.load }
        defer { llama_adapter_lora_free(weights) }
        let before = try loss(model: model, weights: nil, sequences: sequences)
        let after = try loss(model: model, weights: weights, sequences: sequences)
        print("Training", summary.before, "->", summary.after, " | real GGUF", before, "->", after)
        guard after < before - 0.001, abs(summary.before - before) < 0.01,
              abs(summary.after - after) < 0.01 else { throw SuperGemError("Mismatch after loading exported LoRA") }
        guard let nextInput = fopen(next.path, "rb") else { throw StudioAdapter.Failure.load }
        defer { fclose(nextInput) }
        guard let nextWeights = llama_adapter_lora_init_from_file_ptr(model, nextInput) else {
            throw StudioAdapter.Failure.load
        }
        defer { llama_adapter_lora_free(nextWeights) }
        let nextLoss = try loss(model: model, weights: nextWeights, sequences: sequences)
        print("Warm start (\(blocks) blocks)", resumed.before, "->", resumed.after, " | real GGUF", after, "->", nextLoss)
        guard abs(resumed.before - after) < min(0.01, (before - after) / 2),
              abs(resumed.after - nextLoss) < 0.01 else {
            throw SuperGemError("Warm-start losses do not match the saved LoRA versions loaded by llama.cpp")
        }
    }

    private static func loss(model: OpaquePointer, weights: OpaquePointer?, sequences: [TrainingSequence]) throws -> Float {
        var config = llama_context_default_params()
        config.n_ctx = 2048
        config.n_batch = 128
        config.n_ubatch = 128
        config.n_outputs_max = 128
        config.n_outputs_max_per_seq = 128
        guard let context = llama_init_from_model(model, config) else { throw LocalEngineError.context }
        defer { llama_free(context) }
        if let weights {
            var pointer: OpaquePointer? = weights
            var strength: Float = 1
            guard llama_set_adapters_lora(context, &pointer, 1, &strength) == 0 else { throw StudioAdapter.Failure.load }
        }
        guard let batch = llama_batch_ext_init(context), let memory = llama_get_memory(context),
              let vocab = llama_model_get_vocab(model) else { throw LocalEngineError.context }
        defer { llama_batch_ext_free(batch) }
        let width = Int(llama_vocab_n_tokens(vocab))
        var total = 0.0
        var tokens = 0
        for sample in sequences {
            llama_memory_clear(memory, true)
            let start = sample.prefix.count - 1
            let input = sample.prefix + sample.target.dropLast()
            for i in stride(from: 0, to: input.count, by: 128) {
                llama_batch_ext_clear(batch)
                let end = min(i + 128, input.count)
                for j in i..<end {
                    var position = Int32(j)
                    let idx = llama_batch_ext_add_token(batch, 0, input[j])
                    guard idx >= 0, llama_batch_ext_set_pos(batch, idx, &position),
                          llama_batch_ext_set_output_logits(batch, idx, j >= start) else { throw LocalEngineError.generation }
                }
                guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { throw LocalEngineError.generation }
                for j in i..<end where j >= start {
                    guard let raw = llama_get_logits_ith(context, Int32(j - end)) else { throw LocalEngineError.generation }
                    let values = UnsafeBufferPointer(start: raw, count: width)
                    let highest = values.max()!
                    total += log(values.reduce(0.0) { $0 + exp(Double($1 - highest)) })
                        + Double(highest - values[Int(sample.target[j - start])])
                    tokens += 1
                }
            }
        }
        return Float(total / Double(tokens))
    }
}
