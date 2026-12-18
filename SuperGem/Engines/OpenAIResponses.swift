import Foundation

enum OpenAIResponses {
    typealias Object = [String: Any]
    static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    private static let maxResponseBytes = 8_000_000

    static func supportsAdditionalTools(_ profile: RemoteProfile) -> Bool {
        guard profile.usesResponses, profile.tools else { return false }
        let alias = profile.model.replacingOccurrences(of: #"-20\d{2}-\d{2}-\d{2}$"#, with: "",
                                                       options: .regularExpression)
        // See tool search support in the OpenAI model documentation.
        switch alias {
        case "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-pro", "gpt-5.5",
             "gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
             "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol", "gpt-6.1-terra",
             "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.3-astra":
            return true
        default:
            return false
        }
    }

    static func request(profile: RemoteProfile, key: String?, messages: [Turn], tools: [ToolSpec],
                        options: LocalOptions) throws -> URLRequest {
        guard profile.usesResponses, !profile.model.isEmpty else {
            throw SuperGemError("Проверьте адрес сервера и название модели OpenAI.")
        }
        let latestUser = messages.lastIndex { $0.role == "user" } ?? -1
        let canIntroduce = supportsAdditionalTools(profile) && !tools.isEmpty
        let introduced = canIntroduce ? toolIntroductions(in: messages) : [:]
        var initialTools: [Object] = []
        var additionalTools: [Int: [Object]] = [:]
        for spec in tools where profile.tools {
            let declaration: Object = ["type": "function", "name": spec.name, "description": spec.summary,
                                       "parameters": spec.schema, "strict": false]
            if let index = introduced[spec.name] {
                additionalTools[index, default: []].append(declaration)
            } else if canIntroduce, spec.isTemporary, latestUser >= 0 {
                // A continued card can outlive the loader in the visible history.
                // Only this exchange needs its renderer.
                additionalTools[latestUser, default: []].append(declaration)
            } else {
                initialTools.append(declaration)
            }
        }
        let input = try messages.enumerated().flatMap { index, turn in
            var items = try inputItems(for: turn, vision: profile.vision, active: index > latestUser)
            if let declarations = additionalTools[index] {
                items.append(["type": "additional_tools", "role": "developer", "tools": declarations])
            }
            return items
        }
        var body: Object = [
            "model": profile.model, "input": input, "store": false, "stream": true,
            "include": ["reasoning.encrypted_content"]
        ]
        if !initialTools.isEmpty { body["tools"] = initialTools }
        if profile.thinkingSupport == .effort, profile.reasoning != .automatic {
            body["reasoning"] = ["effort": profile.reasoning.rawValue]
        }
        if profile.supportsTemperature, let temperature = options.temperature { body["temperature"] = temperature }
        if let limit = options.maxOutputTokens { body["max_output_tokens"] = limit }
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
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return request
    }

    private static func toolIntroductions(in messages: [Turn]) -> [String: Int] {
        var introduced: [String: Int] = [:]
        var called: Set<String> = []
        var pending: Set<String> = []
        for (index, turn) in messages.enumerated() {
            // A completed call can remain in history after its loader expired.
            // Reopening that group must not move it to the start of the chat.
            if turn.role == "user" { called.removeAll(keepingCapacity: true) }
            called.formUnion(turn.calls.map(\.name))
            guard turn.role == "tool" else { continue }
            pending.formUnion(turn.introducedTools ?? [])
            // Finish the parallel call batch before adding declarations.
            if index + 1 < messages.count, messages[index + 1].role == "tool" { continue }
            // Tools already used in this exchange were available before the loader.
            for name in pending where introduced[name] == nil && !called.contains(name) {
                introduced[name] = index
            }
            pending.removeAll()
        }
        return introduced
    }

    private static func inputItems(for turn: Turn, vision: Bool, active: Bool) throws -> [Object] {
        if turn.role == "tool" {
            guard let id = turn.callID, !id.isEmpty else { throw LocalEngineError.invalidToolCall }
            return [["type": "function_call_output", "call_id": id, "output": turn.text]]
        }
        if active, turn.role == "assistant", let replay = replayItems(for: turn) { return replay }

        var items: [Object] = []
        if vision && turn.role == "user" && !turn.images.isEmpty {
            var content: [Object] = []
            if !turn.text.isEmpty { content.append(["type": "input_text", "text": turn.text]) }
            content += turn.images.map { data in
                ["type": "input_image", "detail": "auto",
                 "image_url": "data:image/jpeg;base64," + data.base64EncodedString()]
            }
            items.append(["role": "user", "content": content])
        } else if !turn.text.isEmpty || turn.calls.isEmpty {
            items.append(["role": turn.role, "content": turn.text])
        }
        for call in turn.calls {
            let arguments = try JSONSerialization.data(withJSONObject: call.arguments, options: .sortedKeys)
            items.append(["type": "function_call", "call_id": call.id, "name": call.name,
                          "arguments": String(decoding: arguments, as: UTF8.self)])
        }
        return items
    }

    private static func replayItems(for turn: Turn) -> [Object]? {
        guard !turn.calls.isEmpty, let data = turn.responseItems else { return nil }
        let items = data.compactMap(jsonObject)
        guard items.count == data.count, visibleText(in: items).utf8.elementsEqual(turn.text.utf8),
              let calls = try? functionCalls(in: items), calls.count == turn.calls.count,
              zip(calls, turn.calls).allSatisfy({ original, current in
                  original.id == current.id && original.name == current.name &&
                      NSDictionary(dictionary: original.arguments).isEqual(to: current.arguments)
              }) else { return nil }
        return items
    }

    static func send(_ request: URLRequest, configuration: URLSessionConfiguration, options: LocalOptions,
                     onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        guard request.url == endpoint else { throw URLError(.unsupportedURL) }
        let session = URLSession(configuration: configuration, delegate: ToolNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= http.statusCode else {
            if http.statusCode == 413 { throw LocalEngineError.promptTooLong }
            if [400, 422].contains(http.statusCode) {
                var data = Data()
                for try await byte in bytes.prefix(8192) { data.append(byte) }
                if let error = jsonObject(data)?["error"] as? Object, contextOverflow(error) {
                    throw LocalEngineError.promptTooLong
                }
            }
            throw SuperGemError("OpenAI вернул HTTP \(http.statusCode). Проверьте ключ, имя модели и настройки.")
        }

        if response.mimeType == "application/json" {
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxResponseBytes else { throw SuperGemError("Слишком большой ответ.") }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try complete(data, options: options, onText: onText)
        }

        var stream = Stream()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let record = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if record == "[DONE]" { break }
            guard record.utf8.count < maxResponseBytes else { throw SuperGemError("Слишком большой ответ.") }
            if let reply = try stream.accept(Data(record.utf8), options: options, onText: onText) {
                return reply
            }
        }
        try Task.checkCancellation()
        throw SuperGemError("OpenAI прервал передачу ответа.")
    }

    struct Stream {
        private var streamedText = Data()

        mutating func accept(_ data: Data, options: LocalOptions = .init(),
                             onText: (String) -> Void) throws -> Reply? {
            guard let event = jsonObject(data), let type = event["type"] as? String else {
                throw SuperGemError("OpenAI вернул некорректное событие.")
            }
            switch type {
            case "response.output_text.delta", "response.refusal.delta":
                if let delta = event["delta"] as? String, !delta.isEmpty {
                    guard streamedText.count + delta.utf8.count < maxResponseBytes else {
                        throw SuperGemError("Слишком большой ответ.")
                    }
                    streamedText.append(contentsOf: delta.utf8)
                    onText(delta)
                }
            case "response.completed", "response.incomplete", "response.failed":
                guard let response = event["response"] as? Object, let status = response["status"] as? String,
                      type == "response." + status else {
                    throw SuperGemError("OpenAI вернул некорректный ответ.")
                }
                return try decode(response, streamedText: streamedText, options: options, onText: onText)
            case "error":
                throw providerFailure(event["error"] as? Object ?? event)
            default:
                // The terminal response contains the authoritative output items,
                // including complete function arguments and encrypted reasoning.
                break
            }
            return nil
        }
    }

    static func complete(_ data: Data, options: LocalOptions = .init(), onText: (String) -> Void) throws -> Reply {
        guard let response = jsonObject(data) else { throw SuperGemError("OpenAI вернул некорректный ответ.") }
        return try decode(response, streamedText: Data(), options: options, onText: onText)
    }

    private static func decode(_ response: Object, streamedText: Data, options: LocalOptions,
                               onText: (String) -> Void) throws -> Reply {
        if let error = response["error"] as? Object { throw providerFailure(error) }
        if let usage = response["usage"] as? Object, let total = usage["total_tokens"] as? Int, total > 0 {
            options.onUsage(total)
        }
        let items = response["output"] as? [Object] ?? []
        let text = visibleText(in: items)
        if text.utf8.starts(with: streamedText), text.utf8.count > streamedText.count {
            onText(String(decoding: text.utf8.dropFirst(streamedText.count), as: UTF8.self))
        }
        if response["status"] as? String == "incomplete" {
            let reason = (response["incomplete_details"] as? Object)?["reason"] as? String
            if reason == "max_output_tokens" { throw SuperGemError("OpenAI достиг лимита токенов ответа.") }
            throw SuperGemError("OpenAI вернул неполный ответ.")
        }
        guard response["status"] as? String == "completed" else { throw providerFailure([:]) }
        let refused = contents(of: items).contains { $0["type"] as? String == "refusal" }
        let calls = refused ? [] : try functionCalls(in: items)
        guard !text.isEmpty || !calls.isEmpty else { throw LocalEngineError.emptyReply }
        let replay = calls.isEmpty ? nil : try items.compactMap { output -> Data? in
            var item = output
            item.removeValue(forKey: "created_by")
            switch item["type"] as? String {
            case "message", "function_call":
                break
            case "reasoning":
                guard let encrypted = item["encrypted_content"] as? String, !encrypted.isEmpty else { return nil }
                item.removeValue(forKey: "content")
            default: return nil
            }
            return try JSONSerialization.data(withJSONObject: item)
        }
        return Reply(text: text, calls: calls, responseItems: replay)
    }

    private static func contents(of items: [Object]) -> [Object] {
        items.flatMap { item in
            item["type"] as? String == "message" ? (item["content"] as? [Object] ?? []) : []
        }
    }

    private static func visibleText(in items: [Object]) -> String {
        contents(of: items).compactMap { part -> String? in
            switch part["type"] as? String {
            case "output_text": part["text"] as? String
            case "refusal": part["refusal"] as? String
            default: nil
            }
        }.joined()
    }

    private static func functionCalls(in items: [Object]) throws -> [ToolCall] {
        var ids = Set<String>()
        return try items.filter { $0["type"] as? String == "function_call" }.map { item in
            guard let id = item["call_id"] as? String, !id.isEmpty,
                  let name = item["name"] as? String, !name.isEmpty,
                  (item["status"] as? String).map({ $0 == "completed" }) ?? true,
                  let arguments = item["arguments"] as? String, arguments.utf8.count < 300_000,
                  let object = jsonObject(Data(arguments.utf8)), ids.count < 12,
                  ids.insert(id).inserted else { throw LocalEngineError.invalidToolCall }
            return ToolCall(id: id, name: name, arguments: object)
        }
    }

    private static func jsonObject(_ data: Data) -> Object? {
        (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    private static func contextOverflow(_ error: Object) -> Bool {
        if error["code"] as? String == "context_length_exceeded" { return true }
        let message = (error["message"] as? String)?.lowercased() ?? ""
        return ["context length", "context window", "prompt is too long"].contains(where: message.contains)
    }

    private static func providerFailure(_ error: Object) -> Error {
        if contextOverflow(error) { return LocalEngineError.promptTooLong }
        return SuperGemError("OpenAI прервал ответ с ошибкой.")
    }
}
