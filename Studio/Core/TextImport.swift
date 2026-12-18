import Foundation

enum TextImport {
    private enum Field: Equatable {
        case system, user, time, function, arguments, result, answer
        case parameter(String)

        init?(label: String) {
            let parts = label.clean.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2, ["аргумент", "argument"].contains(parts[0].lowercased()) {
                let key = String(parts[1]).clean
                guard StudioJSON.validName(key) else { return nil }
                self = .parameter(key)
                return
            }
            switch label.clean.lowercased() {
            case "система", "инструкция", "system": self = .system
            case "запрос", "пользователь", "request", "user", "prompt", "input", "question": self = .user
            case "время", "time", "timestamp", "sent_at": self = .time
            case "функция", "инструмент", "function", "tool": self = .function
            case "аргументы", "arguments", "args": self = .arguments
            case "результат", "результат функции", "result", "tool result", "tool_result": self = .result
            case "ответ", "answer", "assistant", "reply", "completion", "output", "response": self = .answer
            default: return nil
            }
        }

        static func header(_ line: String) -> (Field, String)? {
            guard line.first?.isWhitespace == false, let colon = line.firstIndex(of: ":"),
                  let field = Field(label: String(line[..<colon])) else { return nil }
            return (field, String(line[line.index(after: colon)...]))
        }
    }

    private struct Block {
        var lines: [String] = []
        var fields: [(name: Field, lines: [String])] = []
        var preamble: [String] = []
    }

    static func template(focus: StudioTool?) -> String {
        guard let focus else { return "Запрос:\nОтвет:\n" }
        return "Запрос:\n" + (focus.needsTime ? "Время:\n" : "") +
            "Функция: \(focus.name)\nАргументы:\nРезультат:\nОтвет:\n"
    }

    static func parse(_ raw: String, defaults: [StudioTool] = [], focus: StudioTool? = nil,
                      origin: String? = nil, catalog: [String: StudioTool] = [:]) -> [StudioRecord] {
        var tools = defaults
        if let focus {
            tools.removeAll { $0.name == focus.name }
            tools.append(focus)
        }
        let context = StudioRecord(messages: [], tools: tools, origin: origin)
        var source = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if source.hasPrefix("\u{feff}") { source.removeFirst() }
        source = unfenced(source, languages: ["", "txt", "text", "tsv", "json", "jsonl", "ndjson"])
        let visible = source.clean
        guard !visible.isEmpty else { return [] }
        let lines = source.components(separatedBy: "\n")
        let format = origin.map { ($0 as NSString).pathExtension.lowercased() }
        if format == "tsv" { return tsv(lines, context: context) }
        if ["json", "jsonl", "ndjson"].contains(format ?? "") || visible.hasPrefix("{") || visible.hasPrefix("[") {
            return WireFormat.parse(source, defaults: tools, origin: origin, catalog: catalog)
        }
        if let first = lines.first(where: { !$0.clean.isEmpty }),
           first.contains("\t"), Field.header(first) == nil {
            return tsv(lines, context: context)
        }
        return blocks(lines).compactMap { block in
            let raw = block.lines.joined(separator: "\n")
            guard !raw.clean.isEmpty else { return nil }
            var row = context
            row.id = UUID()
            if block.preamble.contains(where: { !$0.clean.isEmpty && !$0.hasPrefix("# ") }) {
                return draft(row, raw: raw, issue: "Начните пример с поля «Запрос» или «Система».")
            }
            let fields = block.fields.compactMap { name, lines -> (Field, String)? in
                let value = lines.joined(separator: "\n").clean
                return value.isEmpty ? nil : (name, value)
            }
            guard !fields.isEmpty else { return nil }
            if fields.count == 1, fields[0].0 == .function,
               (fields[0].1 == focus?.name || catalog[fields[0].1] != nil),
               block.fields.contains(where: { $0.name == .user }) { return nil }
            do {
                try read(fields, focus: focus, catalog: catalog, into: &row)
                return checked(row)
            } catch {
                return draft(row, raw: raw, issue: error.localizedDescription)
            }
        }
    }

    private static func blocks(_ lines: [String]) -> [Block] {
        var records = [Block()]
        var fence: String?
        for line in lines {
            if fence == nil, line.clean == "---" {
                records.append(Block())
                continue
            }
            let index = records.count - 1
            records[index].lines.append(line)
            if fence == nil, let (name, value) = Field.header(line) {
                records[index].fields.append((name, [value]))
                fence = openingFence(value)
            } else {
                if let field = records[index].fields.indices.last {
                    records[index].fields[field].lines.append(line)
                } else {
                    records[index].preamble.append(line)
                }
                if let open = fence {
                    if line.clean == open { fence = nil }
                } else {
                    fence = openingFence(line)
                }
            }
        }
        return records
    }

    private static func read(_ fields: [(Field, String)], focus: StudioTool?, catalog: [String: StudioTool],
                             into row: inout StudioRecord) throws {
        var calls: [StudioCall] = []
        var hasArguments = false
        var named = StudioJSON.Object()
        var awaitingResults: ArraySlice<StudioCall> = []
        var userTime: Date?
        var toolNames = Set(row.tools.map(\.name))

        for (field, value) in fields {
            if field == .function {
                if let tool = catalog[value], toolNames.insert(value).inserted { row.tools.append(tool) }
                calls.append(StudioCall(name: value))
                hasArguments = false
                named.removeAll()
                continue
            }
            if case .parameter(let key) = field {
                if calls.isEmpty, let focus { calls.append(StudioCall(name: focus.name)) }
                guard let call = calls.indices.last,
                      let tool = row.tools.first(where: { $0.name == calls[call].name }) else {
                    throw SuperGemError("Укажите функцию из каталога перед полем \(key).")
                }
                guard !hasArguments, named[key] == nil else {
                    throw SuperGemError("Задайте \(key) один раз. Для вызова можно использовать отдельные поля или один объект JSON.")
                }
                named[key] = try parameter(value, key: key, tool: tool)
                calls[call].arguments = try StudioJSON.encode(named)
                continue
            }
            if field == .arguments {
                if calls.isEmpty, let focus { calls.append(StudioCall(name: focus.name)) }
                guard let call = calls.indices.last else {
                    throw SuperGemError("Укажите «Функция» перед аргументами или выберите функцию в Studio.")
                }
                guard !hasArguments, named.isEmpty else { throw SuperGemError("Укажите имя следующей функции перед её аргументами.") }
                calls[call].arguments = unfenced(value, languages: ["", "json"])
                hasArguments = true
                continue
            }
            if !calls.isEmpty {
                row.messages.append(StudioMessage(role: .assistant, calls: calls))
                awaitingResults = calls[...]
                calls = []
                hasArguments = false
                named.removeAll()
            }
            if userTime != nil, field != .user {
                throw SuperGemError("Укажите «Время» рядом с запросом.")
            }
            switch field {
            case .system:
                row.messages.append(StudioMessage(role: .system, text: value))
            case .user:
                row.messages.append(StudioMessage(role: .user, text: value, sentAt: userTime))
                userTime = nil
            case .time:
                let clock = ISO8601DateFormatter()
                let date = clock.date(from: value)
                clock.formatOptions.insert(.withFractionalSeconds)
                guard let timestamp = date ?? clock.date(from: value) else {
                    throw SuperGemError("Укажите «Время» в формате ISO 8601.")
                }
                if let index = row.messages.indices.last, row.messages[index].role == .user {
                    guard row.messages[index].sentAt == nil else {
                        throw SuperGemError("Для запроса можно указать одно время.")
                    }
                    row.messages[index].sentAt = timestamp
                } else {
                    userTime = timestamp
                }
            case .result:
                guard let call = awaitingResults.popFirst() else {
                    throw SuperGemError("Укажите вызов функции перед его результатом.")
                }
                row.messages.append(StudioMessage(role: .tool, text: value, resultFor: call.id))
            case .answer:
                row.messages.append(StudioMessage(role: .assistant, text: value))
            case .function, .arguments, .parameter:
                break
            }
        }
        if userTime != nil { throw SuperGemError("После «Время» добавьте запрос.") }
        if !calls.isEmpty { row.messages.append(StudioMessage(role: .assistant, calls: calls)) }
    }

    private static func parameter(_ value: String, key: String, tool: StudioTool) throws -> Any {
        let schema = try tool.spec().schema
        let properties = schema["properties"] as? [String: StudioJSON.Object] ?? [:]
        guard let rule = properties[key] else { throw SuperGemError("У \(tool.name) нет параметра \(key).") }
        if rule["type"] as? String == "string" { return value == "\"\"" ? "" : value }
        if rule["type"] as? String == "boolean" {
            if ["да", "true"].contains(value.lowercased()) { return true }
            if ["нет", "false"].contains(value.lowercased()) { return false }
        }
        let raw = rule["type"] as? String == "number" ? value.replacingOccurrences(of: ",", with: ".") : value
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed) else {
            throw SuperGemError("Проверьте значение поля \(key) у \(tool.name).")
        }
        return parsed
    }

    private static func tsv(_ lines: [String], context: StudioRecord) -> [StudioRecord] {
        let rows = lines.filter { !$0.clean.isEmpty }
        let header = rows.first?.components(separatedBy: "\t") ?? []
        let fields = header.map(Field.init(label:))
        let hasHeader = fields == [.user, .answer] || fields == [.answer, .user]
        let questionColumn = fields == [.answer, .user] ? 1 : 0
        return rows.dropFirst(hasHeader ? 1 : 0).map { raw in
            let columns = raw.components(separatedBy: "\t")
            var row = context
            row.id = UUID()
            guard columns.count == 2 else {
                return draft(row, raw: raw, issue: "В строке TSV нужны две колонки, разделённые табуляцией.")
            }
            row.messages = [
                StudioMessage(role: .user, text: columns[questionColumn]),
                StudioMessage(role: .assistant, text: columns[1 - questionColumn])
            ]
            return checked(row)
        }
    }

    private static func checked(_ input: StudioRecord) -> StudioRecord {
        var row = input
        row.refreshIssue()
        row.included = row.issue == nil
        return row
    }

    private static func draft(_ input: StudioRecord, raw: String, issue: String) -> StudioRecord {
        var row = input
        row.rawDraft = raw
        row.issue = issue
        row.included = false
        return row
    }

    private static func openingFence(_ line: String) -> String? {
        let text = line.clean
        guard let marker = text.first, marker == "`" || marker == "~" else { return nil }
        let prefix = text.prefix { $0 == marker }
        return prefix.count >= 3 ? String(prefix) : nil
    }

    private static func unfenced(_ source: String, languages: Set<String>) -> String {
        let text = source.clean
        guard let newline = text.firstIndex(of: "\n"), let last = text.lastIndex(of: "\n"), last != newline else { return source }
        let first = String(text[..<newline])
        guard let fence = openingFence(first), languages.contains(String(first.dropFirst(fence.count)).clean.lowercased()),
              String(text[text.index(after: last)...]).clean == fence else { return source }
        return String(text[text.index(after: newline)..<last])
    }
}
