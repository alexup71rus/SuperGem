import Foundation

struct RemoteProfile: Codable, Equatable {
    enum Reasoning: String, Codable, CaseIterable {
        case automatic, none, low, medium, high, xhigh, max
        var title: String {
            switch self {
            case .automatic: "Как в модели"
            case .none: "Выключено"
            case .low: "Низкое"
            case .medium: "Среднее"
            case .high: "Высокое"
            case .xhigh: "Очень высокое"
            case .max: "Максимальное"
            }
        }
    }

    var providerID: UUID?
    var providerSession: UUID?
    var usesLegacyGenerationSettings: Bool?
    var serverDisplayName: String?
    var base = "https://api.openai.com/v1"
    var model = ""
    var reasoning: Reasoning = .automatic
    var vision = false
    var tools = true
    var supportedEfforts: [Reasoning]?
    var temperatureSupported: Bool?
    var responsesAPI: Bool?
    private var declaredThinking: ThinkingSupport?
    var thinkingSupport: ThinkingSupport {
        get { declaredThinking ?? (reasoning == .automatic ? .none : .effort) }
        set { declaredThinking = newValue }
    }

    var displayName: String {
        CloudDiscovery.isOpenAI(base) ? CloudDiscovery.displayName(model) : (serverDisplayName ?? model)
    }

    var usesResponses: Bool { responsesAPI == true && CloudDiscovery.isOpenAI(base) }
    var supportsTemperature: Bool {
        guard temperatureSupported != false else { return false }
        if usesResponses && thinkingSupport == .effort { return reasoning == .none }
        return true
    }

    var reasoningLevels: [Reasoning] {
        let available = supportedEfforts ?? [.none, .low, .medium, .high]
        return Reasoning.allCases.filter { $0 == .automatic || available.contains($0) }
    }

    var briefReasoning: Reasoning {
        if thinkingSupport == .toggle { return .none }
        guard thinkingSupport == .effort else { return .automatic }
        return reasoningLevels.first { $0 != .automatic } ?? .automatic
    }

    static func load(defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "remoteProfile"),
              let profile = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        if !profile.model.isEmpty, profile.responsesAPI == nil, CloudDiscovery.isOpenAI(profile.base) {
            var updated = CloudDiscovery.inferred(base: profile.base, model: profile.model)
            updated.vision = profile.vision
            updated.tools = profile.tools
            if updated.reasoningLevels.contains(profile.reasoning) { updated.reasoning = profile.reasoning }
            return updated
        }
        return profile
    }

    var endpoint: URL? {
        guard let url = URL(string: base), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        if url.scheme != "https" {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            let bytes = parts.compactMap { UInt8($0) }
            let local = host.hasSuffix(".local") || host == "localhost" || (parts.count == 4 && bytes.count == 4 && (
                bytes[0] == 10 || bytes[0] == 127 || (bytes[0] == 192 && bytes[1] == 168) ||
                (bytes[0] == 172 && (16...31).contains(bytes[1]))))
            guard url.scheme == "http", local else { return nil }
        }
        if url.path.hasSuffix("/chat/completions") { return url }
        return url.appending(path: "chat/completions")
    }

}

enum RemoteEngine {
    typealias Object = [String: Any]
    static func request(profile: RemoteProfile, key: String?, messages: [Turn], tools: [ToolSpec],
                        options: LocalOptions = .init()) throws -> URLRequest {
        guard let endpoint = profile.endpoint, !profile.model.isEmpty else {
            throw SuperGemError("Проверьте адрес сервера и название модели.")
        }
        let messages = Turn.withTimeContext(messages, preciseForLatest: tools.contains(where: \.needsMessageTimes))
        if profile.usesResponses {
            return try OpenAIResponses.request(profile: profile, key: key, messages: messages,
                                               tools: tools, options: options)
        }
        var body: Object = ["model": profile.model, "stream": true]
        body["messages"] = try messages.map { turn -> Object in
            var value: Object = ["role": turn.role, "content": turn.text]
            if profile.vision && !turn.images.isEmpty {
                var parts: [Object] = [["type": "text", "text": turn.text]]
                parts += turn.images.map { data in
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + data.base64EncodedString()]]
                }
                value["content"] = parts
            }
            if let id = turn.callID { value["tool_call_id"] = id }
            if !turn.calls.isEmpty {
                if !turn.reasoning.isEmpty { value["reasoning_content"] = turn.reasoning }
                value["tool_calls"] = try turn.calls.map { call -> Object in
                    let encoded = try JSONSerialization.data(withJSONObject: call.arguments)
                    return ["id": call.id, "type": "function",
                            "function": ["name": call.name, "arguments": String(decoding: encoded, as: UTF8.self)]]
                }
            }
            return value
        }
        if profile.tools && !tools.isEmpty {
            body["tools"] = tools.map { spec -> Object in
                ["type": "function", "function": ["name": spec.name, "description": spec.summary, "parameters": spec.schema]]
            }
        }
        switch profile.thinkingSupport {
        case .effort where profile.reasoning != .automatic:
            body["reasoning_effort"] = profile.reasoning.rawValue
        case .toggle where profile.reasoning != .automatic:
            body["chat_template_kwargs"] = ["enable_thinking": profile.reasoning != .none]
        default: break
        }
        if profile.supportsTemperature, let temperature = options.temperature { body["temperature"] = temperature }
        if let limit = options.maxOutputTokens { body["max_completion_tokens"] = limit }
        var request = URLRequest(url: endpoint, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let key, !key.isEmpty {
            guard key.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SuperGemError("Проверьте формат ключа API.")
            }
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func generate(profile: RemoteProfile, messages: [Turn], tools: [ToolSpec],
                         options: LocalOptions = .init(), onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        try Task.checkCancellation()
        let key = try SavedProviderState.key(for: profile)
        let request = try request(profile: profile, key: key, messages: messages, tools: tools, options: options)
        return try await send(request, configuration: .ephemeral, options: options, onText: onText)
    }

    static func send(_ request: URLRequest, configuration: URLSessionConfiguration, options: LocalOptions = .init(),
                     onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        if request.url == OpenAIResponses.endpoint {
            return try await OpenAIResponses.send(request, configuration: configuration, options: options, onText: onText)
        }
        let session = URLSession(configuration: configuration, delegate: ToolNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= http.statusCode else {
            if [400, 413, 422].contains(http.statusCode) {
                var data = Data()
                for try await byte in bytes.prefix(8192) { data.append(byte) }
                let detail = String(decoding: data, as: UTF8.self).lowercased()
                if http.statusCode == 413 || ["context_length_exceeded", "context length", "context window", "too many tokens", "prompt is too long"].contains(where: detail.contains) {
                    throw LocalEngineError.promptTooLong
                }
            }
            throw SuperGemError("Сервер вернул HTTP \(http.statusCode). Проверьте ключ, имя модели и поддержку включённых функций.")
        }
        var stream = RemoteStream()
        var receivedEnd = false
        if response.mimeType == "application/json" {
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4_000_000 else { throw SuperGemError("Слишком большой ответ.") }
                data.append(byte)
            }
            try stream.accept(data, options: options, onText: onText)
            receivedEnd = true
        } else {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let record = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if record == "[DONE]" { receivedEnd = true; break }
                try stream.accept(Data(record.utf8), options: options, onText: onText)
            }
        }
        try Task.checkCancellation()
        guard receivedEnd || stream.finished else { throw SuperGemError("Сервер прервал передачу ответа.") }
        stream.flush(options: options, onText: onText)
        return try stream.reply()
    }
}

struct RemoteStream {
    private struct PartialCall { var id = ""; var name = ""; var arguments = "" }
    private var calls: [Int: PartialCall] = [:]
    private var text = ""
    private(set) var finished = false
    private var limited = false
    private var reasoning = ""
    private var buffer = ""
    private var readingThought = false
    private var atStart = true

    // Only interpret a leading <think> block. Code examples in the answer are literal.
    private mutating func content(_ part: String, options: LocalOptions, onText: (String) -> Void) {
        buffer += part
        if atStart {
            let beginning = buffer.drop(while: { $0.isWhitespace })
            if beginning.count < 7, "<think>".hasPrefix(beginning) { return }
            atStart = false
            if beginning.hasPrefix("<think>") {
                buffer = String(beginning.dropFirst(7))
                readingThought = true
            }
        }
        if readingThought {
            if let close = buffer.range(of: "</think>") {
                think(String(buffer[..<close.lowerBound]), options)
                buffer = String(buffer[close.upperBound...])
                readingThought = false
            } else {
                let pending = (1...min(8, max(1, buffer.count))).reversed().first {
                    !buffer.isEmpty && "</think>".hasPrefix(buffer.suffix($0))
                } ?? 0
                think(String(buffer.dropLast(pending)), options)
                buffer = String(buffer.suffix(pending))
                return
            }
        }
        flush(options: options, onText: onText)
    }

    private mutating func think(_ part: String, _ options: LocalOptions) {
        if !part.isEmpty { reasoning += part; options.onReasoning(part) }
    }

    mutating func flush(options: LocalOptions, onText: (String) -> Void) {
        guard !buffer.isEmpty else { return }
        if readingThought { think(buffer, options) }
        else { text += buffer; onText(buffer) }
        buffer = ""
    }

    mutating func accept(_ data: Data, options: LocalOptions = .init(), onText: (String) -> Void) throws {
        typealias Object = RemoteEngine.Object
        guard let event = try JSONSerialization.jsonObject(with: data) as? Object,
              event["error"] == nil else { throw SuperGemError("Провайдер прервал ответ с ошибкой.") }
        if let usage = event["usage"] as? Object, let count = usage["total_tokens"] as? Int, count > 0 {
            options.onUsage(count)
        }
        guard let choice = (event["choices"] as? [Object])?.first else { return }
        if let reason = choice["finish_reason"] as? String {
            finished = true
            limited = reason == "length" || reason == "content_filter"
        }
        guard let delta = (choice["delta"] ?? choice["message"]) as? Object else { return }
        if let part = (delta["reasoning_content"] ?? delta["reasoning"]) as? String { think(part, options) }
        if let fragment = delta["content"] as? String, !fragment.isEmpty {
            content(fragment, options: options, onText: onText)
        }
        guard text.utf8.count + reasoning.utf8.count < 4_000_000 else { throw SuperGemError("Слишком большой ответ.") }
        for (offset, record) in ((delta["tool_calls"] as? [Object]) ?? []).enumerated() {
            let index = record["index"] as? Int ?? offset
            var call = calls[index] ?? PartialCall()
            if let id = record["id"] as? String { call.id = id }
            if let function = record["function"] as? Object {
                call.name += function["name"] as? String ?? ""
                call.arguments += function["arguments"] as? String ?? ""
            }
            guard call.arguments.utf8.count < 300_000, index >= 0, index < 12 else { throw SuperGemError("Слишком большой запрос инструмента.") }
            calls[index] = call
        }
    }

    func reply() throws -> Reply {
        if limited { throw SuperGemError("Провайдер ограничил ответ.") }
        let complete = try calls.keys.sorted().map { key -> ToolCall in
            let call = calls[key]!
            guard !call.name.isEmpty, !call.id.isEmpty,
                  let args = (try? JSONSerialization.jsonObject(with: Data((call.arguments.isEmpty ? "{}" : call.arguments).utf8))) as? [String: Any] else {
                throw LocalEngineError.invalidToolCall
            }
            return ToolCall(id: call.id, name: call.name, arguments: args)
        }
        guard !text.isEmpty || !complete.isEmpty else { throw SuperGemError("Сервер вернул пустой ответ.") }
        return Reply(text: text, calls: complete, reasoning: reasoning)
    }
}
