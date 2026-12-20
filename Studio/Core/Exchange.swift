import Foundation

/// A UTF-8 form that can be filled in with a text editor and read back by TextImport.
struct ManualTemplate {
    var count = 1
    var full = true
    var tools: [StudioTool]

    var limit: Int { max(1, 10_000 / max(1, tools.count)) }
    var total: Int { min(max(0, count), limit) * max(1, tools.count) }

    func document() throws -> String {
        guard (1...limit).contains(count) else {
            throw SuperGemError("Для выбранных функций укажите количество от 1 до \(limit).")
        }
        let forms = tools.isEmpty ? [TextImport.template(focus: nil)] : try tools.map { try form(for: $0) }
        let bytes = forms.reduce(0) { $0 + $1.utf8.count + 5 }
        guard bytes <= 64 * 1_048_576 / count else {
            throw SuperGemError("Шаблон больше 64 МБ. Уменьшите количество примеров или функций.")
        }
        return forms.flatMap { Array(repeating: $0, count: count) }.joined(separator: "\n---\n")
    }

    private func form(for tool: StudioTool) throws -> String {
        func line(_ text: String) -> String { text.split(whereSeparator: \.isNewline).joined(separator: " ") }
        let schema = try tool.spec().schema
        let properties = schema["properties"] as? [String: StudioJSON.Object] ?? [:]
        let required = schema["required"] as? [String] ?? []
        let keys = required + properties.keys.filter { !required.contains($0) }.sorted()
        var lines = [String]()
        if !tool.summary.clean.isEmpty { lines.append("# " + line(tool.summary)) }
        if tool.needsTime { lines.append("# Время запроса — ISO 8601 с часовым поясом.") }
        for name in keys {
            let field = properties[name] ?? [:]
            let kind: String
            switch field["type"] as? String {
            case "string": kind = "текст"
            case "boolean": kind = "да или нет"
            case "integer": kind = "целое число"
            case "number": kind = "число"
            case "array": kind = "массив JSON"
            case "object": kind = "объект JSON"
            default: kind = "JSON"
            }
            var hints = [kind, required.contains(name) ? "обязательно" : "необязательно"]
            if let variants = field["enum"] as? [String] { hints.append(line(variants.joined(separator: " / "))) }
            if let description = field["description"] as? String { hints.append(line(description)) }
            lines.append("# " + name + " — " + hints.joined(separator: ", "))
        }
        lines.append("Запрос:")
        if tool.needsTime { lines.append("Время:") }
        lines.append("Функция: " + tool.name)
        if keys.isEmpty && schema["additionalProperties"] as? Bool != false { lines.append("Аргументы:") }
        lines += keys.map { "Аргумент " + $0 + ":" }
        if full { lines += ["Результат:", "Ответ:"] }
        return lines.joined(separator: "\n") + "\n"
    }
}

struct ExportTemplate {
    var task = ""
    var count = 10
    var perTool = false
    var tools: [StudioTool]

    // A description of the exchange format, with no sample data or prefilled task.
    func document() throws -> String {
        guard (1...10_000).contains(count) else { throw SuperGemError("Укажите количество от 1 до 10 000.") }
        let quantity = perTool && !tools.isEmpty ? "по \(count) на каждый инструмент, всего \(count * tools.count)" : "\(count) всего"
        var parts = [
            "SuperGem Studio · Шаблон набора данных",
            "Задание\n" + task.clean,
            "Количество примеров — " + quantity + ".",
            """
            Формат ответа — JSONL без Markdown и пояснений вокруг данных. Каждый пример занимает одну строку и представляет собой отдельный объект JSON с полем messages. Это массив сообщений по порядку. Новые строки внутри строк экранируются как \\n.

            В каждом сообщении укажи role и content. Первое сообщение может иметь роль system. Запрос имеет роль user, ответ модели — assistant. В content передавай текст. Последнее сообщение всегда assistant.
            """
        ]
        if !tools.isEmpty {
            parts.append("""
            Вызов функции оформляется сообщением assistant с полем tool_calls. Его значение — массив объектов с уникальным в диалоге строковым id, полем type со значением function и объектом function. В одном сообщении допускается до \(LocalOutput.maximumCalls) вызовов. Внутри function укажи name из списка ниже и arguments как объект JSON по схеме parameters. Для вызова без сопроводительного текста content — пустая строка.

            Если нужен только вызов, на нём можно закончить пример. Если нужен результат, за вызовом следует сообщение с role равной tool, полем tool_call_id с тем же id и текстом результата в content. После результатов всех вызовов следует assistant с ответом или следующим вызовом. Для ответа без вызова достаточно role и content. Для запроса, зависящего от времени, поле sent_at у user содержит дату и время ISO 8601 с часовым поясом.

            На один запрос user допускается до \(ToolSpec.maximumCallsPerRequest) вызовов за \(ToolSpec.maximumRounds) раундов. Не повторяй вызов с теми же аргументами до следующего запроса. Обязательные текстовые поля должны содержать непустую строку.

            Описания функций повторять в каждой строке не нужно. Studio подставит их по имени. Для выбора между несколькими функциями или ответа без вызова можно добавить на уровне примера массив available_tools с именами доступных функций. Если новые функции открываются после результата, перечисли их имена в массиве introduced_tools у соответствующего сообщения tool. Функции служат только для описания диалогов и не выполняются.
            """)
            let routes = try StudioToolCatalog.routes(for: tools)
            if !routes.isEmpty { parts.append(routes) }
            parts.append("Доступные инструменты\n" + (try StudioJSON.encode(tools.map(WireFormat.function))))
        }
        return parts.joined(separator: "\n\n") + "\n"
    }
}

extension StudioRecord {
    // When importing a file without repeated schemas, only add the definitions of
    // functions the example references. A file's explicit definitions always win.
    mutating func resolveTools(available: [String: StudioTool]) {
        guard rawDraft == nil else { return }
        var names = Set(tools.map(\.name))
        for message in messages {
            for name in (message.availableTools ?? []) + message.introduced + message.calls.map(\.name) {
                if let spec = available[name], names.insert(name).inserted { tools.append(spec) }
            }
        }
        for i in tools.indices where available[tools[i].name]?.needsTime == true { tools[i].needsTime = true }
        let correcting = issue != nil
        refreshIssue()
        if issue != nil { included = false }
        else if correcting { included = true }
    }

    static func scenario(_ tool: StudioTool, full: Bool) -> Self {
        let call = StudioCall(name: tool.name)
        var row = StudioRecord(messages: [.init(role: .user), .init(role: .assistant, calls: [call])], tools: [tool])
        if full {
            row.messages += [.init(role: .tool, resultFor: call.id), .init(role: .assistant)]
        }
        row.refreshIssue()
        row.included = false
        return row
    }

    // A separate identity for every copy also lets us import the same source twice safely.
    func copy() -> Self {
        var row = self
        row.id = UUID()
        row.created = Date()
        row.phone = nil
        if let attempt = row.attempt {
            row.included = row.included && attempt.review.acceptsResponse
            row.attempt = nil
        }
        return row
    }

    /// The prompt used for comparison stops immediately before the selected answer.
    func trial(before index: Int, adapter: URL, scale: Float) throws -> Trial {
        guard messages.indices.contains(index), isTarget(index) else {
            throw SuperGemError("Выберите ответ, перед которым нужно остановить диалог.")
        }
        let byName = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let specs = visibleTools(before: index, from: try checkedTools())
        let visible = try specs.compactMap { spec -> StudioTool? in
            guard var tool = byName[spec.name] else { return nil }
            if messages[index].generation != nil {
                tool.summary = spec.summary
                tool.parameters = try StudioJSON.encode(spec.schema, pretty: true)
            }
            return tool
        }
        let prefix = promptMessages(before: index, visible: specs)
        return Trial(messages: prefix, tools: visible, adapter: adapter, scale: scale)
    }
}

enum StudioExchange {
    static func imported(_ text: String, catalog: [StudioTool], focus: StudioTool? = nil, origin: String? = nil) -> [StudioRecord] {
        let known = Dictionary(catalog.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var rows = TextImport.parse(text, focus: focus, origin: origin, catalog: known)
        for i in rows.indices { rows[i].resolveTools(available: known) }
        return rows
    }

    static func load(_ file: URL) throws -> String {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard file.isFileURL, info.isRegularFile == true, let count = info.fileSize, count <= 64 * 1_048_576 else {
            throw SuperGemError("Выберите текстовый файл до 64 МБ. Большой набор можно добавить частями.")
        }
        let bytes = try Data(contentsOf: file)
        if let source = String(data: bytes, encoding: .utf8), !source.contains("\0") { return source }
        if bytes.starts(with: [255, 254]) || bytes.starts(with: [254, 255]),
           let source = String(data: bytes, encoding: .utf16), !source.contains("\0") { return source }
        throw SuperGemError("Сохраните текст в UTF-8 или UTF-16 с меткой порядка байтов.")
    }
}
