import Foundation

enum CloudDiscovery {
    private typealias Reasoning = RemoteProfile.Reasoning
    private typealias Object = [String: Any]

    static func list(base: String, key: String?, configuration: URLSessionConfiguration = .ephemeral) async throws -> [RemoteProfile] {
        var connection = RemoteProfile()
        connection.base = base
        guard let endpoint = connection.endpoint,
              endpoint.pathComponents.suffix(2).elementsEqual(["chat", "completions"]) else {
            throw SuperGemError("Проверьте адрес сервера.")
        }
        let url = endpoint.deletingLastPathComponent().deletingLastPathComponent().appending(path: "models")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key, !key.isEmpty {
            guard key.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SuperGemError("Проверьте формат ключа API.")
            }
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        let session = URLSession(configuration: configuration, delegate: ToolNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= http.statusCode else {
            throw SuperGemError("Сервер вернул HTTP \(http.statusCode) при загрузке списка моделей.")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4_000_000 else { throw SuperGemError("Список моделей слишком большой.") }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? Object,
              let entries = object["data"] as? [Any] else {
            throw SuperGemError("Сервер вернул неверный список моделей.")
        }
        return profiles(entries, base: base)
    }

    static func isOpenAI(_ base: String) -> Bool {
        let scheme = "https://"
        guard base.hasPrefix(scheme) else { return false }
        let address = base.dropFirst(scheme.count)
        guard let path = address.firstIndex(of: "/"), address[..<path].lowercased() == "api.openai.com" else { return false }
        return ["/v1", "/v1/", "/v1/chat/completions", "/v1/chat/completions/"].contains(address[path...])
    }

    static func isChatModel(base: String, model: String) -> Bool {
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !nonChatID(model) else { return false }
        return !isOpenAI(base) || !["babbage-002", "davinci-002", "computer-use-preview"].contains(openAIAlias(model))
    }

    static func displayName(_ id: String) -> String {
        let alias = openAIAlias(id)
        if id.hasPrefix("ft:") { return id }
        if alias == "chat-latest" { return "Chat Latest" }
        guard alias.hasPrefix("gpt-") else { return id }
        let parts = alias.dropFirst(4).split(separator: "-")
        guard let version = parts.first, version.first?.isNumber == true else { return id }
        let name = (["GPT-" + version] + parts.dropFirst().map { $0.capitalized }).joined(separator: " ")
        return alias == id ? name : name + " (" + id.dropFirst(alias.count + 1) + ")"
    }

    static func inferred(base: String, model: String) -> RemoteProfile {
        var profile = RemoteProfile()
        profile.base = base
        profile.model = model
        profile.tools = false
        profile.thinkingSupport = .none
        guard isOpenAI(base) else {
            let id = model.lowercased().split(separator: "/").last.map(String.init) ?? model.lowercased()
            let alias = openAIAlias(id)
            profile.vision = openAIVision(alias) || id.contains("-vl") || id.hasPrefix("llava") ||
                id.hasPrefix("pixtral") || id.hasPrefix("gemma-4") || id.hasPrefix("llama3.2-vision")
            profile.tools = openAIChat(alias) && alias != "chatgpt-4o-latest"
            return profile
        }

        let alias = openAIAlias(model)
        profile.vision = openAIVision(alias)
        profile.tools = openAIChat(alias) && alias != "chatgpt-4o-latest"
        let efforts = openAIEfforts(alias)
        profile.responsesAPI = !efforts.isEmpty
        if !efforts.isEmpty {
            profile.thinkingSupport = .effort
            profile.supportedEfforts = efforts
            profile.temperatureSupported = efforts.contains(.none)
            // The Luna models start with reasoning off in SuperGem.
            if ["gpt-6-luna", "gpt-5.6-luna", "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-nano",
                "gpt-5.2", "gpt-5.1"].contains(alias) {
                profile.reasoning = .none
            }
        }
        return profile
    }

    private static func profiles(_ entries: [Any], base: String) -> [RemoteProfile] {
        let official = isOpenAI(base)
        let today = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        var models: [String: RemoteProfile] = [:]
        for item in entries {
            guard let entry = item as? Object, let id = entry["id"] as? String,
                  !id.isEmpty, id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                  id.rangeOfCharacter(from: .controlCharacters) == nil, isChatModel(base: base, model: id) else { continue }
            let alias = openAIAlias(id)
            let metadata = Metadata(entry)
            if official {
                guard openAIChat(alias) else { continue }
                if let shutdown = entry["shutdown_date"] as? String, shutdown.count == 10, shutdown <= today { continue }
            } else {
                guard metadata.flag("supports_chat_completions", "chat_completions", "supports_chat") != false,
                      metadata.chatEndpoint != false else { continue }
            }
            guard metadata.input?.contains("text") != false, metadata.output?.contains("text") != false,
                  metadata.flag("supports_streaming", "streaming") != false else { continue }

            var profile = inferred(base: base, model: id)
            metadata.apply(to: &profile)
            if !official, entry["owned_by"] as? String == "supergem",
               let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               (1...96).contains(name.count), name.rangeOfCharacter(from: .controlCharacters) == nil {
                profile.serverDisplayName = name
            }

            let family = alias == "gpt-5.6" ? "gpt-5.6-sol" : alias
            let group = official && !id.hasPrefix("ft:") ? family : id
            if let previous = models[group] {
                // Prefer a stable alias. Otherwise keep the latest dated snapshot.
                let oldRank = aliasRank(previous.model, family: group)
                let newRank = aliasRank(id, family: group)
                if oldRank > newRank || (oldRank == newRank && previous.model >= id) { continue }
            }
            models[group] = profile
        }
        return models.values.sorted { $0.model.localizedStandardCompare($1.model) == .orderedAscending }
    }

    private static func aliasRank(_ id: String, family: String) -> Int {
        if id == family { return 2 }
        return id == openAIAlias(id) ? 1 : 0
    }

    private static func openAIAlias(_ id: String) -> String {
        let id = id.hasPrefix("ft:") ? String(id.split(separator: ":").dropFirst().first ?? "") : id
        guard let date = id.range(of: #"-20\d{2}-\d{2}-\d{2}$"#, options: .regularExpression) else { return id }
        return String(id[..<date.lowerBound])
    }

    private static func openAIChat(_ alias: String) -> Bool {
        if !openAIEfforts(alias).isEmpty { return true }
        return [
            "chat-latest", "chatgpt-4o-latest", "gpt-4o", "gpt-4o-mini", "gpt-4.1", "gpt-4.1-mini",
            "gpt-4.1-nano", "gpt-4-turbo", "gpt-4", "gpt-3.5-turbo"
        ].contains(alias)
    }

    private static func openAIVision(_ alias: String) -> Bool {
        openAIChat(alias) && !["gpt-4", "gpt-3.5-turbo", "o3-mini"].contains(alias)
    }

    // The OpenAI model list contains IDs, while supported effort is documented per model.
    private static func openAIEfforts(_ alias: String) -> [Reasoning] {
        switch alias {
        case "gpt-6-luna", "gpt-6-sol", "gpt-6.1-terra", "gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna":
            [.none, .low, .medium, .high, .xhigh, .max]
        case "gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-astra":
            [.low, .medium, .high, .xhigh, .max]
        case "gpt-5.5", "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-nano", "gpt-5.2":
            [.none, .low, .medium, .high, .xhigh]
        case "gpt-5.3-codex", "gpt-5.2-codex":
            [.low, .medium, .high, .xhigh]
        case "gpt-5.4-pro", "gpt-5.2-pro":
            [.medium, .high, .xhigh]
        case "gpt-5-pro":
            [.high]
        case "gpt-5.1":
            [.none, .low, .medium, .high]
        case "gpt-5", "gpt-5-mini", "gpt-5-nano", "o1", "o3", "o3-mini", "o4-mini":
            [.low, .medium, .high]
        default:
            []
        }
    }

    private static func nonChatID(_ id: String) -> Bool {
        let name = id.lowercased().split(separator: "/").last.map(String.init) ?? id.lowercased()
        let parts = name.split { !$0.isLetter && !$0.isNumber }
        return parts.contains {
            ["embed", "embedding", "embeddings", "rerank", "reranker", "tts", "transcribe", "transcription",
             "whisper", "moderation", "realtime", "dalle"].contains($0)
        } || ["dall-e", "gpt-image", "stable-diffusion", "flux.", "flux-", "bge-", "e5-", "gte-", "sora-",
              "gpt-audio", "gpt-live", "gpt-4o-audio", "gpt-4o-mini-audio"].contains {
            name.hasPrefix($0)
        }
    }

    private struct Metadata {
        let entry: Object
        let capabilities: Object
        let architecture: Object
        let parameters: [String]?

        init(_ entry: Object) {
            self.entry = entry
            capabilities = entry["capabilities"] as? Object ?? [:]
            architecture = entry["architecture"] as? Object ?? [:]
            parameters = ((entry["supported_parameters"] ?? capabilities["supported_parameters"]) as? [String])?
                .map { $0.lowercased() }
        }

        var input: [String]? { modalities("input_modalities") }
        var output: [String]? { modalities("output_modalities") }
        var chatEndpoint: Bool? {
            guard let endpoints = entry["endpoints"] as? [String], endpoints.contains(where: { $0.hasPrefix("/") }) else { return nil }
            return endpoints.contains { $0.hasSuffix("/chat/completions") }
        }

        private func modalities(_ key: String) -> [String]? {
            (value(key) as? [String] ?? architecture[key] as? [String])?.map { $0.lowercased() }
        }

        private func value(_ key: String) -> Any? { entry[key] ?? capabilities[key] }

        func flag(_ keys: String...) -> Bool? {
            keys.lazy.compactMap { value($0) as? Bool }.first
        }

        func apply(to profile: inout RemoteProfile) {
            profile.vision = flag("supports_vision", "vision", "supports_images", "supports_image_input") ??
                input?.contains(where: { $0 == "image" || $0 == "image_url" }) ?? profile.vision
            profile.tools = flag("supports_tools", "tools", "supports_tool_calls", "function_calling", "supports_function_calling") ??
                parameters?.contains("tools") ?? profile.tools
            profile.temperatureSupported = flag("supports_temperature", "temperature_supported", "temperature") ??
                parameters?.contains("temperature") ?? profile.temperatureSupported

            let reasoning = value("reasoning") as? Object
            let efforts = (value("supported_reasoning_efforts") ?? value("reasoning_efforts") ?? value("supported_efforts") ??
                reasoning?["supported_efforts"] ?? reasoning?["efforts"]) as? [String]
            let mode = (value("thinking_support") as? String)?.lowercased()
            if mode == "none" || flag("supports_reasoning", "reasoning") == false {
                profile.thinkingSupport = .none
            } else if mode == "always" {
                profile.thinkingSupport = .always
            } else if mode == "toggle" || flag("supports_thinking_toggle", "supports_enable_thinking") == true ||
                        parameters?.contains("chat_template_kwargs.enable_thinking") == true {
                profile.thinkingSupport = .toggle
            } else if let efforts {
                profile.supportedEfforts = Reasoning.allCases.filter { $0 != .automatic && efforts.contains($0.rawValue) }
                profile.thinkingSupport = profile.supportedEfforts?.isEmpty == false ? .effort : .none
            } else if mode == "effort" || flag("supports_reasoning_effort") == true || parameters?.contains("reasoning_effort") == true {
                profile.thinkingSupport = .effort
                profile.supportedEfforts = profile.supportedEfforts ?? [.low, .medium, .high]
            }
            switch profile.thinkingSupport {
            case .none, .toggle, .always:
                profile.reasoning = .automatic
                profile.supportedEfforts = nil
            case .effort:
                if let level = value("default_reasoning_effort") as? String ?? reasoning?["default_effort"] as? String,
                   let selection = Reasoning(rawValue: level), profile.reasoningLevels.contains(selection) {
                    profile.reasoning = selection
                }
                if !profile.reasoningLevels.contains(profile.reasoning) { profile.reasoning = .automatic }
            }
        }
    }
}
