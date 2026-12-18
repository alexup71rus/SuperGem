import Foundation
import llama

/// The frozen prefix ends immediately before the first adapted projection.
/// Reading its *actual* GGUF activations avoids conversion, a second checkpoint,
/// a Python runtime, and gradients through a quantized model.
private final class FeatureTap {
    private let inputName: String
    private let weightName: String
    private let outputName: String
    private let normName: String
    private let residualName: String?
    private let layerGateName: String?
    private let hidden: Int
    private let width: Int
    private let postNorm: Bool
    let history: Int
    private var priorInput = [Float]()
    private var priorProjected = [Float]()
    private var priorResidual = [Float]()
    var rows = 0
    var inputs = [Float]()
    var projected = [Float]()
    var output = [Float]()
    var post = [Float]()

    init(header: StudioGGUF, head: LoRAHead) {
        let block = header.blockCount - (head.tail == nil ? 1 : 2)
        let gemma = header.architecture == "gemma3" || header.architecture == "gemma4"
        inputName = gemma ? "ffn_geglu-\(block)" : "ffn_swiglu-\(block)"
        weightName = "blk.\(block).\(header.projection).weight"
        outputName = "l_out-\(block)"
        normName = "model.layers.{}.post_ffn_norm-\(block)"
        layerGateName = header.projection == "proj" ? "blk.\(block).inp_gate.weight" : nil
        switch header.architecture {
        case "gemma3": residualName = "sa_out-\(block)"
        case "gemma4": residualName = (layerGateName != nil ? "pe_in-" : "attn_out-") + String(block)
        case "qwen3": residualName = "ffn_inp-\(block)"
        default: residualName = nil
        }
        hidden = head.hiddenSize
        width = head.tail?.previousWidth ?? head.inputSize
        postNorm = head.tail.map { $0.previousNorm != nil } ?? (head.postNorm != nil)
        history = (head.tail?.kernel ?? 1) - 1
    }

    func beginSequence() {
        priorInput = [Float](repeating: 0, count: width * history)
        priorProjected = [Float](repeating: 0, count: hidden * history)
        priorResidual = [Float](repeating: 0, count: hidden * history)
    }

    func reset(rows: Int) {
        self.rows = rows
        inputs.removeAll()
        projected.removeAll()
        output.removeAll()
        post.removeAll()
    }

    private func isProjection(_ t: UnsafeMutablePointer<ggml_tensor>, weight: String) -> Bool {
        t.pointee.op == GGML_OP_MUL_MAT && t.pointee.src.0.map {
            String(cString: ggml_get_name($0)) == weight
        } == true
    }

    private func isLayerInput(_ t: UnsafeMutablePointer<ggml_tensor>, gate: String) -> Bool {
        // Gemma 4 multiplies GELU(inp_gate(pe_in)) by a frozen token-specific
        // embedding. The result is the primal input of per_layer_proj.
        guard t.pointee.op == GGML_OP_MUL, let activation = t.pointee.src.0,
              activation.pointee.op == GGML_OP_UNARY, ggml_get_unary_op(activation) == GGML_UNARY_OP_GELU,
              let source = activation.pointee.src.0 else { return false }
        return isProjection(source, weight: gate)
    }

    func visit(_ t: UnsafeMutablePointer<ggml_tensor>, ask: Bool) -> Bool {
        guard rows > 0 else { return false }
        let name = String(cString: ggml_get_name(t))
        let isInput = layerGateName.map { isLayerInput(t, gate: $0) } ?? (name == inputName)
        let isDown = isProjection(t, weight: weightName)
        let isOutput = name == (residualName ?? outputName)
        let isPost = residualName == nil && postNorm && name == normName
        guard isInput || isDown || isOutput || isPost else { return false }
        if ask { return true }
        let columns = isInput ? width : hidden
        guard t.pointee.type == GGML_TYPE_F32, t.pointee.ne.0 == columns, t.pointee.ne.1 == rows,
              ggml_is_contiguous(t), ggml_nbytes(t) == rows * columns * MemoryLayout<Float>.size else { return true }
        var values = [Float](repeating: 0, count: rows * columns)
        values.withUnsafeMutableBytes { ggml_backend_tensor_get(t, $0.baseAddress, 0, $0.count) }
        if isDown { projected = values }
        else if isInput { inputs = values }
        else if isPost { post = values }
        else { output = values }
        return true
    }

    func take(targets: ArraySlice<Int32>) throws -> LoRAFeatures {
        let contribution = postNorm ? post : projected
        guard rows >= targets.count, rows > 0, inputs.count == width * rows,
              projected.count == hidden * rows, output.count == projected.count,
              residualName != nil || contribution.count == output.count else {
            throw SuperGemError("Движок не вернул все тензоры для обучения. Проверьте архитектуру и версию llama.cpp.")
        }
        if residualName == nil {
            // Recover the residual from the unadapted layer output.
            for i in output.indices { output[i] -= contribution[i] }
        }
        if history == 0 {
            return LoRAFeatures(count: rows, inputs: inputs, projected: projected, residuals: output, targets: Array(targets))
        }
        // A token at the beginning of a batch still depends on K-1 positions
        // from the previous batch or the prompt. Never carry these across examples.
        let keep = targets.count + history
        func window(_ current: [Float], _ past: inout [Float], _ columns: Int) -> [Float] {
            let n = columns * keep
            var result = Array(past.suffix(max(0, n - current.count)))
            result += current.suffix(n)
            past = Array(result.suffix(history * columns))
            return result
        }
        return LoRAFeatures(count: targets.count, inputs: window(inputs, &priorInput, width),
                            projected: window(projected, &priorProjected, hidden), residuals: window(output, &priorResidual, hidden),
                            targets: Array(targets), positions: Array(history..<keep))
    }
}

struct TrainingSequence {
    let sourceIndex: Int
    let prefix: [Int32]
    let target: [Int32]
}

final class FrozenTrainingModel {
    private let model: OpaquePointer
    private let ctx: OpaquePointer
    private let vocab: OpaquePointer
    private let tap: FeatureTap
    private let limit: Int
    private let chunkSize = 128
    private let renderer: LocalPrompt

    init(header: StudioGGUF, head: LoRAHead, limit: Int) throws {
        guard let family = ModelFamily.studioFamily(architecture: header.architecture) else {
            throw LocalEngineError.unsupported
        }
        let featureTap = FeatureTap(header: header, head: head)
        tap = featureTap
        llama_log_set({ _,_,_ in }, nil)
        llama_backend_init()
        var params = llama_model_default_params()
        params.n_gpu_layers = -1
        params.load_mode = LLAMA_LOAD_MODE_MMAP
        guard let model = llama_model_load_from_file(header.url.path, params) else { throw LocalEngineError.load }
        var loaded = false
        defer { if !loaded { llama_model_free(model) } }
        guard let vocab = llama_model_get_vocab(model),
              llama_vocab_n_tokens(vocab) == head.vocabularySize,
              llama_model_n_embd(model) == head.hiddenSize,
              llama_model_n_layer(model) == header.blockCount else { throw LocalEngineError.unsupported }
        self.vocab = vocab
        self.model = model
        self.limit = min(limit, Int(llama_model_n_ctx_train(model)))
        guard (128...16_384).contains(self.limit) else { throw LocalEngineError.context }
        var conf = llama_context_default_params()
        conf.n_ctx = UInt32(self.limit)
        conf.n_batch = UInt32(chunkSize)
        conf.n_ubatch = UInt32(chunkSize)
        conf.n_outputs_max = UInt32(chunkSize)
        conf.n_outputs_max_per_seq = UInt32(chunkSize)
        conf.n_threads = 4
        conf.n_threads_batch = 4
        conf.no_perf = true
        conf.cb_eval_user_data = Unmanaged.passUnretained(featureTap).toOpaque()
        conf.cb_eval = { tensor, ask, state in
            guard let tensor, let state else { return false }
            return Unmanaged<FeatureTap>.fromOpaque(state).takeUnretainedValue().visit(tensor, ask: ask)
        }
        guard let context = llama_init_from_model(model, conf) else { throw LocalEngineError.context }
        ctx = context
        loaded = true
        let labelKeys = ["general.name", "general.basename", "general.finetune", "general.description"]
        let labels = labelKeys.map { key -> String in
            var buffer = [CChar](repeating: 0, count: 4_097)
            return llama_model_meta_val_str(model, key, &buffer, buffer.count) >= 0
                ? String(cString: buffer) : ""
        } + [header.url.lastPathComponent]
        let template = llama_model_chat_template(model, nil).map { String(cString: $0) } ?? header.template
        renderer = LocalPrompt(
            family: family, thinking: false,
            lfmThinking: family == .lfm && labels.joined(separator: " ").localizedCaseInsensitiveContains("thinking"),
            gemma4EmptyThought: family == .gemma4 && template.replacingOccurrences(of: "\\n", with: "\n")
                .contains(LocalGemma4.emptyThought),
            lfm3AdditionalTools: family == .lfm3 && template.contains("<additional_tools>")
        )
    }

    deinit {
        llama_free(ctx)
        llama_model_free(model)
    }

    func sequences(_ rows: [StudioRecord]) throws -> [TrainingSequence] {
        var result = [TrainingSequence]()
        var total = 0
        for (i, row) in rows.enumerated() {
            try Task.checkCancellation()
            do {
                try row.check()
                let turns = try row.inferenceOrder.map { try $0.turn() }
                let tools = try row.checkedTools()
                // Each assistant turn gets the same prefix as inference, including
                // any past tool results. The loss is only on this completion.
                for j in turns.indices where turns[j].role == "assistant" {
                    let visible = row.visibleTools(before: j, from: tools)
                    let context = try row.promptMessages(before: j, visible: visible).map { try $0.turn() }
                    let prompt = try renderer.render(system: context.filter { $0.role == "system" },
                                                     conversation: context.filter { $0.role != "system" }, tools: visible)
                    var completionRenderer = renderer
                    completionRenderer.continuesToolTurn = renderer.family == .gemma4
                        && prompt.hasSuffix(LocalGemma4.thoughtPrefix)
                    let completion = try completionRenderer.trainingCompletion(turns[j])
                    let prefix = try tokenize(prompt)
                    let targets = try tokenize(completion)
                    guard prefix.count + targets.count <= limit else { throw LocalEngineError.promptTooLong }
                    total += prefix.count + targets.count
                    guard total < 20_000_000 else { throw SuperGemError("Слишком большой набор. Разделите его на части.") }
                    result.append(TrainingSequence(sourceIndex: i, prefix: prefix, target: targets))
                }
            } catch LocalEngineError.promptTooLong {
                throw SuperGemError("Пример \(i + 1) не помещается в \(limit) токенов. Увеличьте контекст или сократите диалог.")
            } catch {
                throw SuperGemError("Пример \(i + 1). \(error.localizedDescription)")
            }
        }
        guard !result.isEmpty else { throw SuperGemError("Нет ответов для обучения.") }
        return result
    }

    private func tokenize(_ text: String) throws -> [Int32] {
        guard text.utf8.count <= 1_048_576 else { throw LocalEngineError.promptTooLong }
        var buffer = [Int32](repeating: 0, count: limit)
        let n = text.withCString { llama_tokenize(vocab, $0, Int32(text.utf8.count), &buffer, Int32(limit), false, true) }
        guard n > 0 else { throw LocalEngineError.promptTooLong }
        return Array(buffer.prefix(Int(n)))
    }

    /// The logits for input position j predict token j+1. Select the last prefix
    /// token and every target token except the final one. Never predict the prompt.
    func features(_ sample: TrainingSequence, consume: (LoRAFeatures, UnsafeMutablePointer<Float>?) throws -> Void) throws {
        guard !sample.prefix.isEmpty, !sample.target.isEmpty, let memory = llama_get_memory(ctx),
              let batch = llama_batch_ext_init(ctx) else { throw LocalEngineError.context }
        defer { llama_batch_ext_free(batch); tap.reset(rows: 0) }
        llama_memory_clear(memory, true)
        tap.beginSequence()
        let first = sample.prefix.count - 1
        let sequence = sample.prefix + sample.target.dropLast()
        for start in stride(from: 0, to: sequence.count, by: chunkSize) {
            try Task.checkCancellation()
            let end = min(start + chunkSize, sequence.count)
            let outputs = max(0, end - max(first, start))
            tap.reset(rows: tap.history == 0 ? outputs : (end > first - tap.history ? end - start : 0))
            llama_batch_ext_clear(batch)
            for position in start..<end {
                let idx = llama_batch_ext_add_token(batch, 0, sequence[position])
                var pos = Int32(position)
                guard idx >= 0, llama_batch_ext_set_pos(batch, idx, &pos) else { throw LocalEngineError.generation }
                guard llama_batch_ext_set_output_logits(batch, idx, position >= first) else {
                    throw LocalEngineError.generation
                }
            }
            guard llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { throw LocalEngineError.generation }
            if tap.rows > 0 {
                let offset = max(0, start - first)
                let part = try tap.take(targets: sample.target[offset..<(offset + outputs)])
                if outputs > 0 { try consume(part, llama_get_logits_ith(ctx, -Int32(outputs))) }
            }
        }
    }
}
