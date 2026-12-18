import Foundation

/// Gemma 4 uses native declarations, calls and results within a model turn.
enum LocalGemma4 {
    static let thoughtPrefix = "<|channel>thought\n"
    static let emptyThought = thoughtPrefix + "<channel|>"

    static func toolCall(_ call: ToolCall) throws -> String {
        try "<|tool_call>call:" + key(call.name) + argument(call.arguments) + "<tool_call|>"
    }

    static func render(system: String, conversation: [Turn], tools: [ToolSpec], prompt configuration: LocalPrompt) throws -> String {
        let system = system.trimmingCharacters(in: .whitespacesAndNewlines)
        let thinking = configuration.thinking
        let latestUser = conversation.lastIndex(where: { $0.role == "user" }) ?? -1
        var prompt = "<bos>"
        if thinking || !system.isEmpty || !tools.isEmpty {
            prompt += "<|turn>system\n" + (thinking ? "<|think|>\n" : "") + system
            for tool in tools {
                prompt += "<|tool>declaration:\(key(tool.name)){description:\(quoted(tool.summary))"
                if !tool.schema.isEmpty {
                    prompt += try ",parameters:" + schema(tool.schema, declaration: true)
                }
                prompt += "}<tool|>"
            }
            prompt += "<turn|>\n"
        }

        var openModelTurn = false
        var index = 0
        while index < conversation.count {
            let turn = conversation[index]
            let followsLatestUser = index > latestUser
            index += 1
            let content = LocalPrompt.escape(turn.text.trimmingCharacters(in: .whitespacesAndNewlines))
            switch turn.role {
            case "assistant":
                if !openModelTurn { prompt += "<|turn>model\n" }
                if followsLatestUser && !turn.reasoning.isEmpty {
                    let reasoning = LocalPrompt.escape(turn.reasoning.trimmingCharacters(in: .whitespacesAndNewlines))
                    prompt += thoughtPrefix + reasoning + "\n<channel|>"
                }

                var pendingCallNames: [String: String] = [:]
                for call in turn.calls {
                    pendingCallNames[call.id] = call.name
                    prompt += try toolCall(call)
                }
                var hasToolResult = false
                while index < conversation.count, conversation[index].role == "tool" {
                    let result = conversation[index]
                    index += 1
                    if let id = result.callID, let name = pendingCallNames.removeValue(forKey: id) {
                        prompt += "<|tool_response>response:\(key(name)){value:\(quoted(result.text))}<tool_response|>"
                        hasToolResult = true
                    }
                }
                if hasToolResult && index == conversation.count {
                    // This assistant message's text was generated before the tool ran.
                    // Continue directly after the results so it isn't replayed as the answer.
                    return prompt + (thinking ? thoughtPrefix : "")
                }
                prompt += content
                if !turn.calls.isEmpty && !hasToolResult {
                    prompt += "<|tool_response>"
                    if index == conversation.count { return prompt }
                }
                openModelTurn = index < conversation.count && conversation[index].role == "assistant"
                if !openModelTurn { prompt += "<turn|>\n" }
            case "user":
                prompt += "<|turn>user\n" + configuration.imageMarkers(for: turn) + content + "<turn|>\n"
            default: break
            }
        }
        prompt += "<|turn>model\n"
        if !thinking && configuration.gemma4EmptyThought { prompt += emptyThought }
        return prompt + (configuration.forcedToolPrefix ?? "")
    }

    private static func schema(_ object: [String: Any], declaration: Bool = false, depth: Int = 0) throws -> String {
        guard depth < 16 else { throw LocalEngineError.context }
        var fields: [String] = []
        let type = (object["type"] as? String)?.uppercased()
        let types = (object["type"] as? [String])?.map { $0.uppercased() } ?? []
        if !declaration {
            if let description = object["description"] as? String, !description.isEmpty {
                fields.append("description:" + quoted(description))
            }
            if let enumeration = object["enum"] as? [Any], !enumeration.isEmpty {
                fields.append("enum:" + (try argument(enumeration)))
            }
            if let items = object["items"] as? [String: Any], !items.isEmpty {
                fields.append("items:" + (try schema(items, depth: depth + 1)))
            }
            if object["nullable"] as? Bool == true { fields.append("nullable:true") }
        }
        if let properties = object["properties"] as? [String: [String: Any]], !properties.isEmpty {
            let keys = try properties.sorted(by: { $0.key < $1.key }).map {
                key($0.key) + ":" + (try schema($0.value, depth: depth + 1))
            }
            fields.append("properties:{" + keys.joined(separator: ",") + "}")
        }
        if let required = object["required"] as? [String], !required.isEmpty {
            fields.append("required:" + (try argument(required)))
        }
        if let type {
            fields.append("type:" + quoted(type))
        } else if !types.isEmpty {
            fields.append("type:" + (try argument(types)))
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private static func argument(_ value: Any, depth: Int = 0) throws -> String {
        guard depth < 16 else { throw LocalEngineError.invalidToolCall }
        if let object = value as? [String: Any] {
            let fields = try object.sorted(by: { $0.key < $1.key }).map {
                key($0.key) + ":" + (try argument($0.value, depth: depth + 1))
            }
            return "{" + fields.joined(separator: ",") + "}"
        }
        if let array = value as? [Any] {
            return "[" + (try array.map { try argument($0, depth: depth + 1) }).joined(separator: ",") + "]"
        }
        if let string = value as? String { return quoted(string) }
        return try LocalPrompt.json(value)
    }

    private static func quoted(_ value: String) -> String {
        "<|\"|>" + LocalPrompt.escape(value) + "<|\"|>"
    }

    private static func key(_ value: String) -> String {
        value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
            ? value : quoted(value)
    }
}
