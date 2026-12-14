import Foundation

#if canImport(CLiteRTLM)
import CLiteRTLM
import OSLog

actor LiteRTEngine {
    private static let log = Logger(subsystem: "SuperGem", category: "LiteRT-LM")
    private static let visualTokens = 280
    // Catalog downloads are verified and stored under their SHA-256 filenames.
    // Only these two artifacts contain the older tool-response template.
    private static let gemma4TemplateWeights: [String: Int] = [
        "181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c.litertlm": 2_588_147_712,
        "0b2a8980ce155fd97673d8e820b4d29d9c7d99b8fa6806f425d969b145bd52e0.litertlm": 3_659_530_240,
    ]
    private var loaded: Model?
    private var conversation: Conversation?
    private var idleUnload: Task<Void, Never>?
    private(set) var weightLoadCount = 0
    private(set) var reusedTokenCount = 0
    var backend: String? { loaded?.backend }

    func generate(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool = false, options: LocalOptions = .init(), onText: @escaping @Sendable (String) -> Void
    ) async throws -> Reply {
        guard !forceTool else { throw LocalEngineError.unsupported }
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try cancellation.check()
            idleUnload?.cancel()
            reusedTokenCount = 0
            defer { scheduleIdleUnload(contextLimit: options.contextLimit) }
            do {
                return try run(file: file, family: family, messages: messages, tools: tools, thinking: thinking,
                               options: options, cancellation: cancellation, onText: onText)
            } catch let error as NativeError {
                try cancellation.check()
                Self.log.error("LiteRT request failed (\(error.status.rawValue, privacy: .public))")
                throw error.localError
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func unload() {
        idleUnload?.cancel()
        idleUnload = nil
        conversation = nil
        if loaded != nil { Self.log.debug("Released LiteRT weights") }
        loaded = nil
        reusedTokenCount = 0
    }

    func resetConversation() async {
        conversation = nil
        reusedTokenCount = 0
    }

    private func scheduleIdleUnload(contextLimit: Int) {
        guard loaded != nil else { return }
        let minutes = LocalOptions.idleMinutes(for: contextLimit)
        idleUnload = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            await self?.unloadAfterIdle()
        }
    }

    private func unloadAfterIdle() {
        if !Task.isCancelled { unload() }
    }

    deinit { idleUnload?.cancel() }

    private func run(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        options: LocalOptions, cancellation: Cancellation, onText: @escaping @Sendable (String) -> Void
    ) throws -> Reply {
        try cancellation.check()
        guard family == .gemma4 || family == .auto else { throw LocalEngineError.unsupported }
        let history = try Message.history(from: messages, includeTimes: tools.contains(where: ToolGroup.reminders.includes))
        guard let input = history.last, input.role == "user" || input.role == "tool" else {
            throw LocalEngineError.generation
        }
        let request = try LocalPrompt.json(input.json(includeReasoning: false))
        let limit = min(16_384, max(512, options.contextLimit))
        let temperature = options.temperature.flatMap { $0.isFinite ? min(2, max(0, $0)) : nil } ?? 1
        let system = messages.filter { $0.role == "system" }.map { LocalPrompt.escape($0.text) }.joined(separator: "\n\n")
        let config = Conversation.Config(system: system, tools: try Self.toolJSON(tools),
                                         thinking: thinking, temperature: temperature)
        let model = try load(file, limit: limit, needsVision: history.contains { !$0.images.isEmpty },
                             cancellation: cancellation, onLoad: options.onLoad)
        let prefix = history.dropLast()
        let latestUser = history.lastIndex(where: { $0.role == "user" }) ?? -1
        let cached = conversation.flatMap { state in
            state.config == config && Message.matches(prefix, cached: state.history, latestUser: latestUser) ? state : nil
        }
        let state: Conversation
        if let cached {
            state = cached
        } else {
            if let conversation {
                if conversation.config != config {
                    Self.log.debug("Rebuilding LiteRT conversation after a configuration change")
                } else {
                    Self.log.debug("Rebuilding LiteRT conversation after a history change")
                }
            } else {
                Self.log.debug("Creating LiteRT conversation")
            }
            conversation = nil
            state = try Conversation(model: model, config: config, history: Array(prefix),
                                     latestUser: latestUser, hasTools: !tools.isEmpty)
        }

        let priorTokens = try cached?.tokenCount() ?? 0
        // The first native send includes the initial messages and system/tool preface.
        let imageCount = cached == nil ? history.reduce(0) { $0 + $1.images.count } : input.images.count
        let inputTokens = try state.inputTokenCount(request) + imageCount * Self.visualTokens
        let promptTokens = priorTokens + inputTokens
        Self.log.debug("LiteRT \(model.backend, privacy: .public): cached \(priorTokens, privacy: .public) tokens, incoming ~\(inputTokens, privacy: .public) tokens")
        options.onUsage(promptTokens)
        options.onContext(ContextUsage(tokens: promptTokens, limit: limit))
        let requestedOutput = max(1, options.maxOutputTokens ?? limit)
        let reservedOutput = min(384, limit / 4, requestedOutput)
        guard promptTokens + reservedOutput <= limit,
              !options.autoCompact || promptTokens <= limit * 4 / 5 else {
            // A rejected estimate has not appended the request to native history.
            throw LocalEngineError.promptTooLong
        }
        let args = try Self.allocate(litert_lm_conversation_optional_args_create)
        defer { litert_lm_conversation_optional_args_delete(args) }
        try Self.check(litert_lm_conversation_optional_args_set_max_output_tokens(
            args, Int32(min(requestedOutput, limit - promptTokens))
        ))
        try cancellation.check()
        var completed = false
        defer { if !completed { conversation = nil } }
        if inputTokens > 256 { options.onPrefill(0, inputTokens) }
        let stream = Stream(thinking: thinking, inputTokens: inputTokens, options: options,
                            cancellation: cancellation, onText: onText)
        try state.generate(request, args: args, stream: stream, cancellation: cancellation)
        options.onUsage(try state.tokenCount())
        let reply = stream.reply
        guard !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !reply.calls.isEmpty else {
            throw LocalEngineError.emptyReply
        }
        let assistant = try Message.assistant(text: reply.text, reasoning: reply.reasoning, calls: reply.calls)
        try cancellation.check()
        state.history.append(input)
        state.history.append(assistant)
        conversation = state
        reusedTokenCount = priorTokens
        completed = true
        return reply
    }

    private func load(
        _ file: URL, limit: Int, needsVision: Bool, cancellation: Cancellation, onLoad: () -> Void
    ) throws -> Model {
        let url = file.standardizedFileURL
        guard let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else {
            throw SuperGemError("Не удалось открыть файл модели LiteRT-LM.")
        }
        let identity = Model.Identity(url: url, size: size, modified: attributes.contentModificationDate, limit: limit)
        if let loaded, loaded.identity == identity, !needsVision || loaded.vision {
            Self.log.debug("Reusing LiteRT weights")
            return loaded
        }
        conversation = nil
        loaded = nil

        var cache: URL? = URL.cachesDirectory.appending(path: "LiteRTLM").appending(path: url.deletingPathExtension().lastPathComponent)
        do {
            if let cache { try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true) }
        } catch {
            Self.log.error("LiteRT cache directory: \(error.localizedDescription, privacy: .private)")
            cache = nil
        }
        #if targetEnvironment(simulator)
        let backends = ["cpu"]
        #else
        let backends = ["gpu", "cpu"]
        #endif
        try cancellation.check()
        onLoad()
        for backend in backends {
            try cancellation.check()
            do {
                Self.log.debug("Loading LiteRT weights (\(backend, privacy: .public), vision \(needsVision, privacy: .public), context \(limit, privacy: .public))")
                let model = try Model(identity: identity, backend: backend, vision: needsVision, cache: cache)
                loaded = model
                weightLoadCount += 1
                try cancellation.check()
                return model
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.log.error("LiteRT \(backend, privacy: .public) initialization: \(String(describing: error), privacy: .private)")
            }
        }
        throw SuperGemError("Не удалось загрузить модель LiteRT-LM. Проверьте файл модели и доступную память.")
    }

    private static func toolJSON(_ tools: [ToolSpec]) throws -> String {
        try LocalPrompt.json(tools.map { tool -> [String: Any] in
            ["type": "function", "function": ["name": tool.name, "description": tool.summary, "parameters": tool.schema]]
        })
    }

    // Swift String equality also accepts canonically equivalent Unicode spellings.
    // The native renderer and tokenizer receive the actual UTF-8 bytes.
    private static func sameBytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    private struct NativeError: Error {
        let status: LiteRtLmStatusCode
        let message: String

        var localError: Error {
            if status == kLiteRtLmStatusCancelled { return CancellationError() }
            if status == kLiteRtLmStatusResourceExhausted || message.hasPrefix("RESOURCE_EXHAUSTED:") ||
                message.contains("prefill work group size exceeds available state entries") {
                return LocalEngineError.promptTooLong
            }
            if message.localizedCaseInsensitiveContains("failed to parse tool") ||
                message.localizedCaseInsensitiveContains("failed to parse function") {
                return LocalEngineError.invalidToolCall
            }
            return LocalEngineError.generation
        }
    }

    private static func check(_ status: LiteRtLmStatusCode) throws {
        guard status == kLiteRtLmStatusOk else {
            let message = litert_lm_get_last_error_message().map { String(cString: $0) } ?? ""
            throw NativeError(status: status, message: message)
        }
    }

    private static func allocate(
        _ create: (UnsafeMutablePointer<OpaquePointer?>) -> LiteRtLmStatusCode
    ) throws -> OpaquePointer {
        var pointer: OpaquePointer?
        try check(create(&pointer))
        guard let pointer else { throw LocalEngineError.generation }
        return pointer
    }

    private final class Model {
        struct Identity: Equatable {
            let url: URL
            let size: Int
            let modified: Date?
            let limit: Int
        }

        let pointer: OpaquePointer
        let identity: Identity
        let backend: String
        let vision: Bool

        init(identity: Identity, backend: String, vision: Bool, cache: URL?) throws {
            self.identity = identity
            self.backend = backend
            self.vision = vision
            let settings = try allocate {
                litert_lm_engine_settings_create(identity.url.path, backend, vision ? backend : nil, nil, $0)
            }
            defer { litert_lm_engine_settings_delete(settings) }
            try check(litert_lm_engine_settings_set_max_num_tokens(settings, Int32(identity.limit)))
            if let cache { try check(litert_lm_engine_settings_set_cache_dir(settings, cache.path)) }
            if vision {
                try check(litert_lm_engine_settings_set_max_vision_tokens_per_image(settings, Int32(visualTokens)))
            }
            pointer = try allocate { litert_lm_engine_create(settings, $0) }
        }

        deinit { litert_lm_engine_delete(pointer) }
    }

    private final class Conversation {
        struct Config: Equatable {
            let system: String
            let tools: String
            let thinking: Bool
            let temperature: Float

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.thinking == rhs.thinking && lhs.temperature == rhs.temperature &&
                    sameBytes(lhs.system, rhs.system) && sameBytes(lhs.tools, rhs.tools)
            }
        }

        let pointer: OpaquePointer
        let model: Model
        let config: Config
        var history: [Message]

        init(model: Model, config: Config, history: [Message], latestUser: Int, hasTools: Bool) throws {
            self.model = model
            self.config = config
            self.history = history

            let native = try allocate(litert_lm_conversation_config_create)
            defer { litert_lm_conversation_config_delete(native) }
            if gemma4TemplateWeights[model.identity.url.lastPathComponent] == model.identity.size {
                guard let url = Bundle.main.url(forResource: "chat_template_e2b_e4b", withExtension: "jinja",
                                                subdirectory: "Gemma4Template") else {
                    throw SuperGemError("В приложении отсутствует шаблон диалога Gemma 4.")
                }
                let template = try String(contentsOf: url, encoding: .utf8)
                try check(litert_lm_conversation_config_set_prompt_template(native, template))
            }
            if !config.system.isEmpty {
                let content = try LocalPrompt.json([["type": "text", "text": config.system]])
                try check(litert_lm_conversation_config_set_system_message(native, content))
            }
            if hasTools {
                try check(litert_lm_conversation_config_set_tools(native, config.tools))
                try check(litert_lm_conversation_config_set_enable_constrained_decoding(native, true))
            }
            if !history.isEmpty {
                let initial = try LocalPrompt.json(history.enumerated().map {
                    $0.element.json(includeReasoning: $0.offset > latestUser)
                })
                try check(litert_lm_conversation_config_set_messages(native, initial))
            }
            let thinking = try allocate(litert_lm_thinking_config_create)
            defer { litert_lm_thinking_config_delete(thinking) }
            try check(litert_lm_thinking_config_set_enable_thinking(thinking, config.thinking))
            try check(litert_lm_conversation_config_set_thinking_config(native, thinking))
            let temperature = config.temperature
            let session = try allocate(litert_lm_session_config_create)
            defer { litert_lm_session_config_delete(session) }
            let sampler = try allocate {
                litert_lm_sampler_params_create(temperature == 0 ? kLiteRtLmSamplerTypeGreedy : kLiteRtLmSamplerTypeTopP, $0)
            }
            defer { litert_lm_sampler_params_delete(sampler) }
            if temperature > 0 {
                try check(litert_lm_sampler_params_set_top_k(sampler, 64))
                try check(litert_lm_sampler_params_set_top_p(sampler, 0.95))
                try check(litert_lm_sampler_params_set_temperature(sampler, temperature))
            }
            try check(litert_lm_session_config_set_sampler_params(session, sampler))
            // The C setter copies the session settings, including the sampler.
            try check(litert_lm_conversation_config_set_session_config(native, session))

            pointer = try allocate { litert_lm_conversation_create(model.pointer, native, $0) }
        }

        deinit { litert_lm_conversation_delete(pointer) }

        func tokenCount() throws -> Int {
            var count = 0
            try check(litert_lm_conversation_get_token_count(pointer, &count))
            return count
        }

        func inputTokenCount(_ request: String) throws -> Int {
            var rendered: UnsafePointer<CChar>?
            try check(litert_lm_conversation_render_message_to_string(pointer, request, &rendered))
            guard let rendered else { throw LocalEngineError.generation }
            let result = try allocate { litert_lm_engine_tokenize(model.pointer, rendered, $0) }
            defer { litert_lm_tokenize_result_delete(result) }
            var count = 0
            try check(litert_lm_tokenize_result_get_num_tokens(result, &count))
            return count
        }

        func generate(_ input: String, args: OpaquePointer, stream: Stream, cancellation: Cancellation) throws {
            let context = Unmanaged.passUnretained(stream).toOpaque()
            try check(litert_lm_conversation_send_message_stream(pointer, input, nil, args, { userData, chunk in
                guard let userData, let chunk else { return }
                Unmanaged<Stream>.fromOpaque(userData).takeUnretainedValue().receive(chunk)
            }, context))

            // A stream runs on a library thread. Cancel from the owner while there is no C call
            // on this handle, then wait for the final callback and drain any queued native work.
            var requestedCancellation = false
            while stream.finished.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                if cancellation.isCancelled && !requestedCancellation {
                    _ = litert_lm_conversation_cancel_process(pointer)
                    requestedCancellation = true
                }
            }
            let status = litert_lm_conversation_wait_until_done(pointer)
            withExtendedLifetime(stream) {}
            try cancellation.check()
            if let error = stream.error { throw error }
            try check(status)
        }
    }

    struct Message {
        struct Call: Equatable {
            let id: String
            let name: String
            let arguments: String

            init(_ call: ToolCall) throws {
                id = call.id
                name = call.name
                arguments = try LocalPrompt.json(call.arguments)
            }

            var json: [String: Any] {
                ["type": "function", "id": id, "function": ["name": name, "arguments": Message.jsonValue(arguments)]]
            }

            static func == (lhs: Self, rhs: Self) -> Bool {
                sameBytes(lhs.id, rhs.id) && sameBytes(lhs.name, rhs.name) && sameBytes(lhs.arguments, rhs.arguments)
            }
        }

        struct Result: Equatable {
            let id: String
            let name: String
            let text: String

            var json: [String: Any] {
                ["type": "tool_response", "id": id, "name": name, "response": LocalPrompt.escape(text)]
            }

            static func == (lhs: Self, rhs: Self) -> Bool {
                sameBytes(lhs.id, rhs.id) && sameBytes(lhs.name, rhs.name) && sameBytes(lhs.text, rhs.text)
            }
        }

        let role: String
        var text = ""
        var images: [Data] = []
        var reasoning = ""
        var calls: [Call] = []
        var results: [Result] = []

        static func matches(_ prefix: ArraySlice<Self>, cached: [Self], latestUser: Int) -> Bool {
            guard prefix.count == cached.count else { return false }
            // A previous user exchange can be persisted without its reasoning. Within
            // the active tool chain, a cold request can still render the supplied channels.
            return zip(prefix.indices, cached).allSatisfy { index, stored in
                let incoming = prefix[index]
                return incoming.role == stored.role && incoming.images == stored.images &&
                    sameBytes(incoming.text, stored.text) && incoming.calls == stored.calls &&
                    incoming.results == stored.results &&
                    (index <= latestUser || sameBytes(incoming.reasoning, stored.reasoning))
            }
        }

        static func assistant(text: String, reasoning: String, calls: [ToolCall]) throws -> Self {
            try Self(role: "assistant", text: text, reasoning: reasoning, calls: calls.map(Call.init))
        }

        static func history(from turns: [Turn], includeTimes: Bool) throws -> [Self] {
            let formatter = includeTimes ? ISO8601DateFormatter() : nil
            formatter?.timeZone = .current
            var history: [Self] = []
            var names: [String: String] = [:]
            for turn in turns {
                switch turn.role {
                case "user":
                    names.removeAll(keepingCapacity: true)
                    var text = turn.text
                    if let formatter, let date = turn.sentAt {
                        text = "[" + formatter.string(from: date) + "]\n" + text
                    }
                    history.append(Self(role: "user", text: text, images: turn.images))
                case "assistant":
                    names.removeAll(keepingCapacity: true)
                    history.append(try assistant(text: turn.text, reasoning: turn.reasoning, calls: turn.calls))
                    for call in turn.calls { names[call.id] = call.name }
                case "tool":
                    guard let id = turn.callID, let name = names.removeValue(forKey: id) else {
                        throw LocalEngineError.invalidToolCall
                    }
                    if history.last?.role != "tool" { history.append(Self(role: "tool")) }
                    history[history.count - 1].results.append(Result(id: id, name: name, text: turn.text))
                default: break
                }
            }
            return history
        }

        func json(includeReasoning: Bool) -> [String: Any] {
            var message: [String: Any] = ["role": role]
            var content = images.map { ["type": "image", "blob": $0.base64EncodedString()] }
            if !text.isEmpty || (content.isEmpty && calls.isEmpty && results.isEmpty) {
                content.append(["type": "text", "text": LocalPrompt.escape(text)])
            }
            if !content.isEmpty { message["content"] = content }
            if !calls.isEmpty { message["tool_calls"] = calls.map(\.json) }
            if !results.isEmpty { message["content"] = results.map(\.json) }
            if includeReasoning && !reasoning.isEmpty {
                message["channels"] = ["thought": LocalPrompt.escape(reasoning)]
            }
            return message
        }

        private static func jsonValue(_ value: String) -> Any {
            (try? JSONSerialization.jsonObject(with: Data(value.utf8), options: [.fragmentsAllowed])) ?? value
        }
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        var isCancelled: Bool { lock.withLock { stopped } }
        func cancel() { lock.withLock { stopped = true } }
        func check() throws {
            if isCancelled { throw CancellationError() }
        }
    }

    private final class Stream {
        let finished = DispatchSemaphore(value: 0)
        private(set) var error: Error?
        var reply: Reply { Reply(text: text, calls: calls, reasoning: reasoning) }
        private var text = ""
        private var reasoning = ""
        private var calls: [ToolCall] = []
        private var receivedOutput = false
        private let thinking: Bool
        private let inputTokens: Int
        private let options: LocalOptions
        private let cancellation: Cancellation
        private let onText: @Sendable (String) -> Void

        init(thinking: Bool, inputTokens: Int, options: LocalOptions, cancellation: Cancellation,
             onText: @escaping @Sendable (String) -> Void) {
            self.thinking = thinking
            self.inputTokens = inputTokens
            self.options = options
            self.cancellation = cancellation
            self.onText = onText
        }

        func receive(_ chunk: OpaquePointer) {
            var final = false
            _ = litert_lm_stream_chunk_is_final(chunk, &final)
            defer { if final { finished.signal() } }
            guard error == nil, !cancellation.isCancelled else { return }
            do {
                var failure: UnsafePointer<CChar>?
                try check(litert_lm_stream_chunk_get_error(chunk, &failure))
                if let failure {
                    throw NativeError(status: kLiteRtLmStatusUnknown, message: String(cString: failure))
                }
                var payload: UnsafePointer<CChar>?
                try check(litert_lm_stream_chunk_get_text(chunk, &payload))
                if let payload { try append(String(cString: payload)) }
            } catch {
                self.error = error
            }
        }

        private func append(_ payload: String) throws {
            guard let object = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
                throw LocalEngineError.generation
            }
            if !receivedOutput {
                receivedOutput = true
                if inputTokens > 256 { options.onPrefill(inputTokens, inputTokens) }
            }
            let channels = object["channels"] as? [String: String]
            if thinking, let fragment = object["reasoning_content"] as? String ?? channels?["thought"],
               !fragment.isEmpty {
                reasoning += fragment
                options.onReasoning(fragment)
            }
            if let content = object["content"] as? [[String: Any]] {
                let fragment = content.compactMap { $0["text"] as? String }.joined()
                if !fragment.isEmpty {
                    text += fragment
                    onText(fragment)
                }
            }
            if let rawCalls = object["tool_calls"] {
                guard let toolCalls = rawCalls as? [[String: Any]] else { throw LocalEngineError.invalidToolCall }
                for call in toolCalls {
                    guard let function = call["function"] as? [String: Any],
                          let name = function["name"] as? String, !name.isEmpty,
                          let args = (function["arguments"] ?? [String: Any]()) as? [String: Any] else {
                        throw LocalEngineError.invalidToolCall
                    }
                    // Gemma's parsed calls can omit an ID. The app associates each result
                    // with a fresh ID that also stays unique across parallel calls.
                    calls.append(ToolCall(name: name, arguments: args))
                }
            }
        }
    }
}
#endif
