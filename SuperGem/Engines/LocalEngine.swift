import Foundation

#if canImport(llama)
import llama
import CoreGraphics
import ImageIO

actor LocalEngine {
    private static let backend: Void = {
        let logger: ggml_log_callback = { level, message, _ in
            guard level == GGML_LOG_LEVEL_WARN || level == GGML_LOG_LEVEL_ERROR, let message else { return }
            fputs(message, stderr)
        }
        llama_log_set(logger, nil)
        mtmd_helper_log_set(logger, nil)
        llama_backend_init()
    }()
    private var loaded: Model?

    func generate(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool = false, options: LocalOptions = .init(), onText: @escaping @Sendable (String) -> Void
    ) async throws -> Reply {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            try run(file: file, family: family, messages: messages, tools: tools,
                    thinking: thinking, forceTool: forceTool, options: options, cancellation: cancellation, onText: onText)
        } onCancel: {
            cancellation.cancel()
        }
    }

    func unload() { loaded = nil }

    private func run(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool, options: LocalOptions, cancellation: CancellationFlag, onText: (String) -> Void
    ) throws -> Reply {
        try cancellation.check()
        let model = try load(file, cancellation: cancellation)
        guard family == .auto || family == model.family else { throw LocalEngineError.unsupported }
        let single = forceTool && messages.last?.role == "user" && tools.count == 1 ? tools.first : nil
        let first = (single?.schema["required"] as? [String])?.first
        let properties = single?.schema["properties"] as? [String: [String: Any]]
        let requestedThinking = thinking && model.supportsThinking
        let imageData = messages.filter { $0.role == "user" }.flatMap(\.images)
        let projector: VisionProjector?
        if imageData.isEmpty {
            model.unloadProjector()
            projector = nil
        } else {
            guard model.family == .lfm3 || model.family == .gemma4 else {
                throw LocalEngineError.invalidProjector
            }
            guard let file = options.projector else { throw LocalEngineError.missingProjector }
            projector = try model.loadProjector(file, cancellation: cancellation)
        }
        var prompt = LocalPrompt(
            family: model.family, thinking: requestedThinking, lfmThinking: model.lfmThinking,
            forcedTool: single?.name,
            mediaMarker: projector.map { String(cString: mtmd_get_marker($0.pointer)) },
            gemma4EmptyThought: model.gemma4EmptyThought,
            firstStringArgument: first.flatMap { properties?[$0]?["type"] as? String == "string" ? $0 : nil }
        )
        let contextLimit = min(max(4096, options.contextLimit), 16384, Int(llama_model_n_ctx_train(model.pointer)))
        guard contextLimit >= 512 else { throw LocalEngineError.context }
        let formatted = try prompt.render(
            system: messages.filter { $0.role == "system" },
            conversation: messages.filter { $0.role != "system" }, tools: tools
        )
        prompt.continuesToolTurn = model.family == .gemma4 && formatted.hasSuffix(LocalGemma4.thoughtPrefix)
        let requestedOutput = options.maxOutputTokens.map { max(1, $0) } ?? contextLimit
        let minimumOutput = min(384, contextLimit / 4, requestedOutput)
        let tokens: [llama_token]
        let media: VisionInput?
        if let projector {
            media = try VisionInput(prompt: formatted, images: imageData, projector: projector, cancellation: cancellation)
            tokens = []
        } else {
            media = nil
            tokens = try promptTokens(formatted, vocab: model.vocab, maxTokens: contextLimit - minimumOutput,
                                      onUsage: options.onUsage)
        }
        let promptTokens = media?.tokens ?? tokens.count
        let occupancy = max(promptTokens, media?.positions ?? 0)
        options.onUsage(promptTokens)
        if options.autoCompact && occupancy > contextLimit * 4 / 5 { throw LocalEngineError.promptTooLong }
        guard occupancy + minimumOutput <= contextLimit else { throw LocalEngineError.promptTooLong }
        let outputLimit = min(requestedOutput, contextLimit - occupancy)
        let required = occupancy + outputLimit
        let contextSize = min(contextLimit, max(4096, ((required + 255) / 256) * 256))
        let batchSize = 128
        let callbackData = Unmanaged.passUnretained(cancellation).toOpaque()
        var parameters = llama_context_default_params()
        parameters.n_ctx = UInt32(contextSize)
        parameters.n_batch = UInt32(batchSize)
        parameters.n_ubatch = UInt32(batchSize)
        parameters.n_outputs_max = 1
        parameters.n_threads = Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)))
        parameters.n_threads_batch = parameters.n_threads
        parameters.no_perf = true
        #if targetEnvironment(simulator)
        parameters.op_offload = false
        #endif
        parameters.abort_callback = { data in
            guard let data else { return false }
            return Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }
        parameters.abort_callback_data = callbackData
        try cancellation.check()
        guard let context = llama_init_from_model(model.pointer, parameters) else {
            throw LocalEngineError.context
        }
        defer {
            llama_free(context)
            withExtendedLifetime(cancellation) {}
        }
        guard Int(llama_n_ctx_seq(context)) >= required,
              let batch = llama_batch_ext_init(context) else { throw LocalEngineError.context }
        defer { llama_batch_ext_free(batch) }

        func evaluate(_ batchTokens: ArraySlice<llama_token>, start: Int, logits: Bool) throws {
            try cancellation.check()
            llama_batch_ext_clear(batch)
            for (offset, token) in batchTokens.enumerated() {
                let index = llama_batch_ext_add_token(batch, 0, token)
                var position = llama_pos(start + offset)
                guard index >= 0, llama_batch_ext_set_pos(batch, index, &position) else {
                    throw LocalEngineError.generation
                }
                if logits, offset == batchTokens.count - 1 {
                    guard llama_batch_ext_set_output_logits(batch, index, true) else {
                        throw LocalEngineError.generation
                    }
                }
            }
            let status = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
            try cancellation.check()
            guard status == 0 else { throw LocalEngineError.generation }
        }

        let promptLength: Int
        if let media {
            promptLength = try media.evaluate(context: context, batchSize: batchSize, cancellation: cancellation)
        } else {
            let reportProgress = tokens.count > 256
            if reportProgress { options.onPrefill(0, tokens.count) }
            for start in stride(from: 0, to: tokens.count, by: batchSize) {
                let end = min(start + batchSize, tokens.count)
                try evaluate(tokens[start..<end], start: start, logits: end == tokens.count)
                if reportProgress { options.onPrefill(end, tokens.count) }
            }
            promptLength = tokens.count
        }
        let defaultTemperature: Float = model.suggestedTemperature
            ?? (tools.isEmpty ? (requestedThinking ? 0.6 : 0.45) : 0)
        let selected = options.temperature.flatMap { $0.isFinite ? min(max(0, $0), 2) : nil }
        let temperature = selected ?? (prompt.forcedToolPrefix != nil ? 0 : defaultTemperature)
        guard let sampler = Self.makeSampler(temperature: temperature, model: model) else {
            throw LocalEngineError.generation
        }
        // Preserve the model's normal sampling for prose and tool selection.
        // Once it opens a tool call, prefer the most likely schema tokens.
        let structured = options.temperature == nil && temperature > 0 && !tools.isEmpty
            ? llama_sampler_init_greedy() : nil
        defer {
            llama_sampler_free(sampler)
            if let structured { llama_sampler_free(structured) }
        }

        var output = LocalOutput(prompt: prompt, tools: tools, onReasoning: options.onReasoning)
        var generated = 0
        defer { if generated > 0 { options.onUsage(promptTokens + generated) } }
        if let prefix = prompt.forcedToolPrefix {
            try output.append(Array(prefix.utf8)) { _ in }
        }
        for offset in 0..<outputLimit {
            try cancellation.check()
            let token = llama_sampler_sample(output.generatingToolCall ? structured ?? sampler : sampler, context, -1)
            generated += 1
            if generated.isMultiple(of: 16) { options.onUsage(promptTokens + generated) }
            let piece = try Self.piece(model.vocab, token)
            if model.family == .gemma4,
               token == llama_vocab_eot(model.vocab) || piece.elementsEqual("<turn|>".utf8) {
                try output.endGemmaTurn()
                break
            }
            if llama_vocab_is_eog(model.vocab, token) {
                if piece.elementsEqual(prompt.callMarkers.1.utf8) { try output.append(piece, emit: onText) }
                break
            }
            try output.append(piece, emit: onText)
            if output.stopped || offset + 1 == outputLimit { break }
            try evaluate([token][...], start: promptLength + offset, logits: true)
        }
        try cancellation.check()
        return try output.finish(emit: onText)
    }

    private func load(_ file: URL, cancellation: CancellationFlag) throws -> Model {
        let url = file.standardizedFileURL
        guard let identity = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              identity.isRegularFile == true, let size = identity.fileSize, size > 0 else {
            throw LocalEngineError.load
        }
        if let loaded,
           loaded.url == url, loaded.size == size, loaded.modified == identity.contentModificationDate {
            return loaded
        }
        loaded = nil
        #if os(iOS)
        let available = os_proc_available_memory()
        if available > 0, size > max(0, available - 384 * 1024 * 1024) {
            throw LocalEngineError.load
        }
        #endif
        _ = Self.backend
        var parameters = llama_model_default_params()
        parameters.load_mode = LLAMA_LOAD_MODE_MMAP
        #if targetEnvironment(simulator)
        parameters.n_gpu_layers = 0
        #else
        parameters.n_gpu_layers = -1
        #endif
        parameters.progress_callback = { _, data in
            guard let data else { return true }
            return !Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }
        parameters.progress_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        let pointer = url.withUnsafeFileSystemRepresentation { path -> OpaquePointer? in
            guard let path else { return nil }
            #if targetEnvironment(simulator)
            // Exclude accelerator devices from the model's scheduler on the simulator.
            var noDevices: ggml_backend_dev_t? = nil
            return withUnsafeMutablePointer(to: &noDevices) { devices in
                parameters.devices = devices
                return llama_model_load_from_file(path, parameters)
            }
            #else
            return llama_model_load_from_file(path, parameters)
            #endif
        }
        guard let pointer else {
            try cancellation.check()
            throw LocalEngineError.load
        }
        do {
            try cancellation.check()
            let model = try Model(pointer: pointer, url: url, size: size, modified: identity.contentModificationDate)
            loaded = model
            return model
        } catch {
            llama_model_free(pointer)
            throw error
        }
    }

    private func promptTokens(
        _ formatted: String, vocab: OpaquePointer, maxTokens: Int, onUsage: (Int) -> Void
    ) throws -> [llama_token] {
        let bytes = formatted.utf8.count
        guard bytes <= 1024 * 1024 else { throw LocalEngineError.promptTooLong }
        var tokens = [llama_token](repeating: 0, count: maxTokens)
        let count = formatted.withCString { text in
            llama_tokenize(vocab, text, Int32(bytes), &tokens, Int32(maxTokens), false, true)
        }
        if count < 0 {
            if count != Int32.min { onUsage(-Int(count)) }
            throw LocalEngineError.promptTooLong
        }
        guard count > 0 else { throw LocalEngineError.generation }
        return Array(tokens.prefix(Int(count)))
    }

    private static func makeSampler(temperature: Float, model: Model) -> UnsafeMutablePointer<llama_sampler>? {
        if temperature == 0 { return llama_sampler_init_greedy() }
        guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { return nil }
        let topK = llama_sampler_init_top_k(model.topK)
        let topP = llama_sampler_init_top_p(model.topP, 1)
        let scale = llama_sampler_init_temp(temperature)
        // Gemma's generation config applies temperature before the probability cutoff.
        var stages = model.family == .gemma4 ? [topK, scale, topP] : [topK, topP, scale]
        stages.append(llama_sampler_init_dist(UInt32.max))
        if model.repeatPenalty != 1 {
            stages.insert(llama_sampler_init_penalties(llama_vocab_n_tokens(model.vocab), 64, model.repeatPenalty, 0, 0), at: 0)
        }
        for stage in stages {
            if let stage { llama_sampler_chain_add(sampler, stage) }
        }
        guard !stages.contains(nil) else {
            llama_sampler_free(sampler)
            return nil
        }
        return sampler
    }

    private static func piece(_ vocab: OpaquePointer, _ token: llama_token) throws -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        if count < 0 {
            guard count >= -4096 else { throw LocalEngineError.generation }
            buffer = [CChar](repeating: 0, count: -Int(count))
            count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        }
        guard count >= 0 else { throw LocalEngineError.generation }
        return buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private var cancelled = false
    private let lock = NSLock()

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    func check() throws {
        if isCancelled { throw CancellationError() }
        try Task.checkCancellation()
    }
}

private final class Model {
    let pointer: OpaquePointer
    let vocab: OpaquePointer
    let url: URL
    let size: Int
    let modified: Date?
    let family: ModelFamily
    let lfmThinking: Bool
    let lfm3Thinking: Bool
    let gemma4Thinking: Bool
    let gemma4EmptyThought: Bool
    let suggestedTemperature: Float?
    let topK: Int32
    let topP: Float
    let repeatPenalty: Float
    private var projector: VisionProjector?

    var supportsThinking: Bool { family == .qwen3 || lfmThinking || lfm3Thinking || gemma4Thinking }

    init(pointer: OpaquePointer, url: URL, size: Int, modified: Date?) throws {
        self.pointer = pointer
        self.url = url
        self.size = size
        self.modified = modified
        guard let vocab = llama_model_get_vocab(pointer) else { throw LocalEngineError.load }
        self.vocab = vocab
        switch Self.metadata(pointer, "general.architecture") {
        case "lfm2", "lfm2moe": family = .lfm
        case "lfm3": family = .lfm3
        case "gemma3": family = .gemma3
        case "gemma4": family = .gemma4
        case "qwen3", "qwen3moe": family = .qwen3
        default: throw LocalEngineError.unsupported
        }
        let modelLabels = ["general.name", "general.basename", "general.finetune", "general.description"]
            .map { Self.metadata(pointer, $0) }
        let labels = (modelLabels + [url.lastPathComponent]).joined(separator: " ").lowercased()
        lfmThinking = family == .lfm && labels.contains("thinking")
        lfm3Thinking = family == .lfm3 && !labels.contains("omni") && !labels.contains("audio")
        let template = family == .gemma4 ? llama_model_chat_template(pointer, nil).map { String(cString: $0) } : nil
        gemma4Thinking = template?.contains("<|think|>") == true
        // E2B and E4B use a plain model prefix. Larger Gemma 4 models explicitly close an empty thought.
        gemma4EmptyThought = template?.replacingOccurrences(of: "\\n", with: "\n")
            .contains(LocalGemma4.emptyThought) == true
        let gemma4 = family == .gemma4
        let temperature = Float(Self.metadata(pointer, "general.sampling.temp"))
        suggestedTemperature = temperature.flatMap { (0...2).contains($0) ? $0 : nil } ?? (gemma4 ? 1 : nil)
        topK = Int32(Self.metadata(pointer, "general.sampling.top_k")).flatMap { $0 >= 0 ? $0 : nil } ?? (gemma4 ? 64 : 40)
        topP = Float(Self.metadata(pointer, "general.sampling.top_p")).flatMap { (0...1).contains($0) ? $0 : nil } ?? (gemma4 ? 0.95 : 0.9)
        repeatPenalty = Float(Self.metadata(pointer, "general.sampling.penalty_repeat"))
            .flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
    }

    func loadProjector(_ file: URL, cancellation: CancellationFlag) throws -> VisionProjector {
        let file = file.standardizedFileURL
        if let projector, projector.file == file { return projector }
        projector = nil
        let loaded = try VisionProjector(file: file, model: pointer, cancellation: cancellation)
        projector = loaded
        return loaded
    }

    func unloadProjector() { projector = nil }

    deinit {
        unloadProjector()
        llama_model_free(pointer)
    }

    private static func metadata(_ pointer: OpaquePointer, _ key: String) -> String {
        var value = [CChar](repeating: 0, count: 256)
        guard llama_model_meta_val_str(pointer, key, &value, value.count) >= 0 else { return "" }
        return String(cString: value)
    }
}
private final class VisionProjector {
    let file: URL
    let pointer: OpaquePointer

    init(file: URL, model: OpaquePointer, cancellation: CancellationFlag) throws {
        self.file = file
        try cancellation.check()
        guard let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else {
            throw LocalEngineError.invalidProjector
        }
        #if os(iOS)
        let available = os_proc_available_memory()
        if available > 0, size > max(0, available - 384 * 1024 * 1024) {
            throw LocalEngineError.context
        }
        #endif
        var parameters = mtmd_context_params_default()
        #if targetEnvironment(simulator)
        parameters.use_gpu = false
        #endif
        parameters.warmup = false
        parameters.print_timings = false
        parameters.n_threads = Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)))
        parameters.progress_callback = { _, data in
            guard let data else { return true }
            return !Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }
        parameters.progress_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        let loaded = withExtendedLifetime(cancellation) {
            file.withUnsafeFileSystemRepresentation { path in
                path.flatMap { mtmd_init_from_file($0, model, parameters) }
            }
        }
        guard let loaded else {
            try cancellation.check()
            throw LocalEngineError.invalidProjector
        }
        guard mtmd_support_vision(loaded), !cancellation.isCancelled else {
            mtmd_free(loaded)
            try cancellation.check()
            throw LocalEngineError.invalidProjector
        }
        pointer = loaded
    }

    deinit { mtmd_free(pointer) }
}

private final class VisionInput {
    private let projector: VisionProjector
    private let chunks: OpaquePointer
    let tokens: Int
    let positions: Int

    init(prompt: String, images: [Data], projector: VisionProjector, cancellation: CancellationFlag) throws {
        self.projector = projector
        guard prompt.utf8.count <= 1024 * 1024 else { throw LocalEngineError.promptTooLong }
        guard images.count <= 12 else { throw LocalEngineError.promptTooLong }
        var bitmaps: [OpaquePointer?] = []
        defer { bitmaps.forEach { mtmd_bitmap_free($0) } }
        for image in images {
            try cancellation.check()
            bitmaps.append(try Self.bitmap(from: image))
        }
        guard let chunks = mtmd_input_chunks_init() else { throw LocalEngineError.context }
        let result = prompt.withCString { text in
            var input = mtmd_input_text(text: text, text_len: prompt.utf8.count, add_special: false, parse_special: true)
            return bitmaps.withUnsafeBufferPointer {
                mtmd_tokenize(projector.pointer, chunks, &input, $0.baseAddress, $0.count)
            }
        }
        guard result == 0 else {
            mtmd_input_chunks_free(chunks)
            throw LocalEngineError.invalidImage
        }
        self.chunks = chunks
        tokens = mtmd_helper_get_n_tokens(chunks)
        positions = Int(mtmd_helper_get_n_pos(chunks))
    }

    func evaluate(context: OpaquePointer, batchSize: Int, cancellation: CancellationFlag) throws -> Int {
        let count = mtmd_input_chunks_size(chunks)
        var position: llama_pos = 0
        for index in 0..<count {
            try cancellation.check()
            guard let chunk = mtmd_input_chunks_get(chunks, index) else { throw LocalEngineError.generation }
            let result = mtmd_helper_eval_chunk_single(
                projector.pointer, context, chunk, position, 0, Int32(batchSize), index == count - 1, &position
            )
            try cancellation.check()
            guard result == 0 else { throw LocalEngineError.generation }
        }
        return Int(position)
    }

    deinit { mtmd_input_chunks_free(chunks) }

    private static func bitmap(from data: Data) throws -> OpaquePointer {
        guard data.count <= 20 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1280
              ] as CFDictionary) else { throw LocalEngineError.invalidImage }
        let width = image.width
        let height = image.height
        guard let surface = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        ), let storage = surface.data else { throw LocalEngineError.invalidImage }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        surface.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        surface.fill(bounds)
        surface.draw(image, in: bounds)
        let rgba = storage.assumingMemoryBound(to: UInt8.self)
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for pixel in 0..<(width * height) {
            rgb[pixel * 3] = rgba[pixel * 4]
            rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
            rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
        }
        guard let result = rgb.withUnsafeBufferPointer({
            mtmd_bitmap_init(UInt32(width), UInt32(height), $0.baseAddress)
        }) else { throw LocalEngineError.invalidImage }
        return result
    }
}
#elseif targetEnvironment(simulator)
actor LocalEngine {
    func generate(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool = false, options: LocalOptions = .init(), onText: @escaping @Sendable (String) -> Void
    ) async throws -> Reply {
        throw SuperGemError("Для симулятора выполните Scripts/bootstrap.sh --simulator.")
    }

    func unload() {}
}
#else
#error("The device build requires Vendor/llama.xcframework")
#endif
