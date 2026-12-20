import Foundation

/// Studio stores edit identities separately. Exchange files use ordinary messages / tools JSONL.
enum WireFormat {
    typealias Object = StudioJSON.Object

    static func function(_ tool: StudioTool) throws -> Object {
        try definition(tool, parameters: tool.spec().schema)
    }

    private static func definition(_ tool: StudioTool, parameters: Object) -> Object {
        return ["type": "function", "function": [
            "name": tool.name, "description": tool.summary, "parameters": parameters
        ] as Object]
    }

    static func schema(_ tools: [StudioTool]) throws -> String {
        try StudioJSON.encode(tools.map(function), pretty: true)
    }

    static func tools(from array: [Object]) throws -> [StudioTool] {
        try array.map {
            let item = $0["function"] as? Object ?? $0
            guard let name = item["name"] as? String else { throw SuperGemError("У функции отсутствует имя.") }
            let parameters: Object
            if let raw = item["parameters"] ?? item["schema"] {
                guard let object = raw as? Object else { throw SuperGemError("Проверьте схему функции \(name).") }
                parameters = object
            } else { parameters = ["type": "object", "properties": Object()] }
            return try StudioTool(name: name, summary: item["description"] as? String ?? "",
                                  parameters: StudioJSON.encode(parameters, pretty: true),
                                  needsTime: ($0["needs_message_times"] as? Bool) ?? false)
        }
    }

    static func readTools(_ text: String) throws -> [StudioTool] {
        if text.clean.isEmpty { return [] }
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8))
        let rows: [Object]
        if let list = value as? [Object] ?? (value as? Object)?["tools"] as? [Object] { rows = list }
        else if let one = value as? Object { rows = [one] }
        else { throw SuperGemError("Нужно описание функции или массив описаний.") }
        let result = try tools(from: rows)
        _ = try StudioRecord.blank(tools: result).checkedTools()
        return result
    }

    // Only the repair editor may open an incomplete record. Export always requires
    // a valid conversation, including a schema match for every invocation.
    static func wire(_ row: StudioRecord, forRepair: Bool = false) throws -> Object {
        if !forRepair { try row.check() }
        let messages: [Object] = try row.messages.map { m in
            var object: Object = ["role": m.role.rawValue, "content": m.text]
            if let date = m.sentAt { object["sent_at"] = ISO8601DateFormatter().string(from: date) }
            if let offset = m.utcOffset { object["utc_offset_seconds"] = offset }
            if let card = m.cardFallback { object["supergem_card_fallback"] = card.rawValue }
            if let generation = m.generation {
                object["supergem_generation"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(generation))
            }
            if let guidance = m.guidance {
                object["supergem_guidance"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(guidance))
            }
            if !m.calls.isEmpty {
                object["tool_calls"] = m.calls.map { call -> Object in
                    let args: Any = (try? StudioJSON.object(call.arguments, field: "Аргументы")) ?? (call.arguments as Any)
                    return ["id": call.id, "type": "function", "function": ["name": call.name, "arguments": args] as Object]
                }
            }
            if let ref = m.resultFor { object["tool_call_id"] = ref }
            if let names = m.availableTools { object["available_tools"] = names }
            if !m.introduced.isEmpty { object["introduced_tools"] = m.introduced }
            return object
        }
        var result: Object = ["messages": messages]
        if !row.tools.isEmpty {
            result["tools"] = try row.tools.map { tool -> Object in
                let schema = try StudioJSON.object(tool.parameters, field: "Параметры")
                var item = definition(tool, parameters: schema)
                if tool.needsTime { item["needs_message_times"] = true }
                return item
            }
        }
        return result
    }

    static func jsonl(_ rows: [StudioRecord]) throws -> Data {
        var data = Data()
        for row in rows {
            let record = try wire(row)
            data.append(try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]))
            data.append(10)
        }
        return data
    }

    static func decode(_ value: Object, defaults: [StudioTool], origin: String?, catalog: [String: StudioTool] = [:]) throws -> StudioRecord {
        var schemas = defaults
        if let defined = value["tools"] {
            guard let items = defined as? [Object] else { throw SuperGemError("Поле tools должно содержать массив функций.") }
            schemas = try tools(from: items)
        }
        if let raw = value["available_tools"] {
            guard let names = raw as? [String] else { throw SuperGemError("В available_tools нужен массив имён функций.") }
            var included = Set(schemas.map(\.name))
            for name in names where included.insert(name).inserted {
                guard let tool = catalog[name] else { throw SuperGemError("В каталоге нет функции \(name).") }
                schemas.append(tool)
            }
        }
        let data: [Object]
        if let messages = value["messages"] as? [Object] {
            data = messages
        } else if let p = (value["user"] ?? value["prompt"] ?? value["input"] ?? value["question"]) as? String,
                  let a = (value["assistant"] ?? value["completion"] ?? value["output"] ?? value["answer"] ?? value["response"]) as? String {
            data = [["role": "user", "content": p], ["role": "assistant", "content": a]]
        } else {
            throw SuperGemError("Нужно поле messages или пара prompt и completion.")
        }
        var pending: [String] = []
        var row = StudioRecord(messages: [], tools: schemas, origin: origin)
        for msg in data {
            guard let role = (msg["role"] as? String).flatMap(MessageRole.init) else {
                throw SuperGemError("Допустимые роли — system, user, assistant и tool.")
            }
            let content = msg["content"] ?? msg["text"]
            var text = ""
            if let s = content as? String { text = s }
            else if let content, !(content is NSNull) {
                guard role == .tool else { throw SuperGemError("Для текста нужно строковое поле content.") }
                text = try StudioJSON.encode(content)
            }
            var message = StudioMessage(role: role, text: text)
            if let raw = msg["supergem_card_fallback"] as? String, role == .tool {
                message.cardFallback = StudioMessage.CardFallback(rawValue: raw)
            }
            if let raw = msg["supergem_generation"] {
                guard role == .assistant, let obj = raw as? Object else { throw SuperGemError("Проверьте параметры шага SuperGem.") }
                message.generation = try JSONDecoder().decode(ChatGeneration.self, from: JSONSerialization.data(withJSONObject: obj))
                message.generation?.fingerprint = nil
            }
            if let raw = msg["supergem_guidance"] {
                guard role == .assistant, let obj = raw as? Object else { throw SuperGemError("Проверьте контекст ответа SuperGem.") }
                message.guidance = try JSONDecoder().decode(ChatGuidance.self, from: JSONSerialization.data(withJSONObject: obj))
            }
            if let raw = msg["utc_offset_seconds"] {
                guard role == .user, let offset = raw as? Int, (-64800...64800).contains(offset) else {
                    throw SuperGemError("Проверьте часовой пояс запроса.")
                }
                message.utcOffset = offset
            }
            if let raw = msg["available_tools"] {
                guard role == .assistant, let names = raw as? [String] else {
                    throw SuperGemError("В available_tools ответа нужен массив имён функций.")
                }
                message.availableTools = names
            }
            if let raw = msg["sent_at"] as? String {
                let clock = ISO8601DateFormatter()
                let seconds = clock.date(from: raw)
                clock.formatOptions.insert(.withFractionalSeconds)
                guard let date = seconds ?? clock.date(from: raw) else { throw SuperGemError("Проверьте sent_at в формате ISO 8601.") }
                message.sentAt = date
            }
            if let calls = msg["tool_calls"], !(calls is NSNull) {
                guard let list = calls as? [Object] else { throw SuperGemError("В tool_calls нужен массив вызовов.") }
                message.calls = try list.map {
                    let fn = $0["function"] as? Object ?? $0
                    guard let name = fn["name"] as? String else { throw SuperGemError("У вызова нет имени.") }
                    let raw = fn["arguments"] ?? Object()
                    let args = try (raw as? String) ?? StudioJSON.encode(raw, pretty: true)
                    let call = StudioCall(id: ($0["id"] as? String) ?? UUID().uuidString, name: name, arguments: args)
                    pending.append(call.id)
                    return call
                }
            }
            if role == .tool {
                // For an unlabelled parallel result the order may differ from call order.
                // Keep it editable instead of assigning it to the wrong function.
                message.resultFor = msg["tool_call_id"] as? String ?? (pending.count == 1 ? pending[0] : nil)
                if let id = message.resultFor { pending.removeAll { $0 == id } }
                if let raw = msg["introduced_tools"] {
                    guard let names = raw as? [String] else { throw SuperGemError("В introduced_tools нужен массив имён функций.") }
                    message.introduced = names
                }
            }
            row.messages.append(message)
        }
        row.refreshIssue()
        if row.issue != nil { row.included = false }
        return row
    }

    // One invalid line cannot make the adjacent, complete records disappear.
    static func parse(_ raw: String, defaults: [StudioTool] = [], origin: String? = nil,
                      catalog: [String: StudioTool] = [:]) -> [StudioRecord] {
        func draft(_ text: String, _ reason: String) -> StudioRecord {
            StudioRecord(messages: [], tools: defaults, included: false, origin: origin, rawDraft: text, issue: reason)
        }
        func single(_ obj: Any) -> StudioRecord {
            do {
                guard let row = obj as? Object else { throw SuperGemError("Пример должен быть объектом JSON.") }
                return try decode(row, defaults: defaults, origin: origin, catalog: catalog)
            } catch {
                return draft((try? StudioJSON.encode(obj, pretty: true)) ?? raw, error.localizedDescription)
            }
        }
        var text = raw.clean
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        if text.hasPrefix("\u{60}\u{60}\u{60}"), text.hasSuffix("\u{60}\u{60}\u{60}"), let first = text.firstIndex(of: "\n") {
            text = String(text[first...].dropLast(3)).clean
        }
        guard !text.isEmpty else { return [] }
        if let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            if let sequence = obj as? [Object], !sequence.isEmpty, sequence.allSatisfy({ $0["role"] != nil }) {
                return [single(["messages": sequence])]
            }
            if let list = obj as? [Any] ?? (obj as? Object)?["examples"] as? [Any] { return list.map(single) }
            return [single(obj)]
        }
        let lines = text.split(whereSeparator: \.isNewline).map { String($0).clean }.filter { !$0.isEmpty }
        let problem = "Не удалось разобрать JSON. Откройте черновик и исправьте текст."
        if lines.count > 1, lines.contains(where: { $0.hasPrefix("{") && $0.hasSuffix("}") }) {
            return lines.map { line in
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { return draft(line, problem) }
                return single(obj)
            }
        }
        return [draft(raw, problem)]
    }
}
