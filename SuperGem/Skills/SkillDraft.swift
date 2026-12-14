import Foundation

struct SkillDraft: Identifiable, Equatable {
    static let chartID = "chart"

    let id = UUID()
    let skillID: String?
    let revision: UUID?
    var title: String
    var summary: String
    var instructions: String
    var cardSkillID: String?
    var source: ToolGroup?
    var uses: [String] = []

    init(
        title: String = "", summary: String = "", instructions: String = "",
        cardSkillID: String? = nil, source: ToolGroup? = nil, skillID: String? = nil, revision: UUID? = nil
    ) {
        self.title = title
        self.summary = summary
        self.instructions = instructions
        self.cardSkillID = cardSkillID
        self.source = source
        self.skillID = skillID
        self.revision = revision
    }

    var validationMessage: String? {
        switch (Self.clean(title).count, Self.clean(summary).count, Self.clean(instructions).utf8.count) {
        case (0, _, _): return "Введите название навыка."
        case (101..., _, _): return "Название должно быть не длиннее 100 символов."
        case (_, 0, _): return "Добавьте краткое описание."
        case (_, 241..., _): return "Описание должно быть не длиннее 240 символов."
        case (_, _, 0): return "Напишите, что должен делать навык."
        case (_, _, 131_073...): return "Инструкции слишком длинные. Сократите их и попробуйте снова."
        default: break
        }
        if let cardSkillID, !SkillTool.validIdentifier(cardSkillID) { return "Выберите доступную карточку." }
        return nil
    }

    static let creationTool = ToolSpec(name: "create_skill",
        summary: "Создать черновик нового многоразового навыка только по прямой просьбе создать навык.",
        schema: [
            "type": "object",
            "properties": ["title": ["type": "string"], "instructions": ["type": "string"]],
            "required": ["title", "instructions"], "additionalProperties": false
        ])

    static func proposal(_ call: ToolCall) throws -> SkillDraft {
        let title = clean(call.arguments["title"] as? String ?? "")
        let instructions = clean(call.arguments["instructions"] as? String ?? "")
        let draft = SkillDraft(title: title, summary: clipped(instructions, to: 240), instructions: instructions,
                               cardSkillID: wantsChart(instructions) ? chartID : nil)
        if let message = draft.validationMessage { throw SuperGemError(message) }
        return draft
    }

    static func creationRequest(from message: String) -> String? {
        let text = clean(message)
        let command = #"(?:создай|сделай|добавь|сохрани|напиши|сгенерируй)(?:те)?|(?:хочу|помоги)\s+(?:создать|сделать|написать|добавить|сохранить|сгенерировать)"#
        let prefix = #"(?i)^(?:пожалуйста[,\s]+)?(?:"# + command
            + #")\s+(?:мне\s+)?(?:(?:новый|свой|собственный|пользовательский|кастомный)\s+)?(?:навык|скилл?|skill)(?=$|[\s:,.!?«\"“„(—–-])[\s:,.!?—–-]*"#
        guard let range = text.range(of: prefix, options: .regularExpression) else { return nil }
        return clean(String(text[range.upperBound...]))
    }

    static func from(request: String) -> SkillDraft {
        let text = creationRequest(from: request) ?? clean(request)
        guard !text.isEmpty else { return SkillDraft() }
        let extracted = extractTitle(from: text)
        let instructions: String
        if let extracted, !extracted.instructions.isEmpty {
            instructions = extracted.instructions
        } else {
            instructions = text
        }
        let firstLine = String(instructions.prefix(while: { !$0.isNewline }))
        let sentence = String(firstLine.prefix(while: { !".!?".contains($0) }))
        let phrase = sentence.isEmpty ? firstLine : sentence
        let guessedTitle = phrase.split(whereSeparator: \.isWhitespace).prefix(5).joined(separator: " ")
        return SkillDraft(
            title: extracted.map { clipped($0.title, to: 100) } ?? clipped(guessedTitle, to: 48),
            summary: clipped(phrase, to: 150),
            instructions: instructions,
            cardSkillID: wantsChart(instructions) ? chartID : nil
        )
    }

    static let generationSystemPrompt = """
    Подготовь черновик навыка SuperGem по запросу пользователя. Навык — это текстовые инструкции для будущих запросов.
    Верни ровно один JSON-объект со строками "title", "summary", "instructions".
    "title" — короткое название до 100 символов. "summary" — когда выбирать этот навык, до 240 символов.
    "instructions" — какие входные данные использовать, что с ними делать и в каком виде дать результат.
    Сохрани явно заданное название, формат результата и требования пользователя. Используй его язык.
    При нехватке входных данных навык должен запросить их у пользователя. Не решай задачу сейчас.
    Не выводи код, HTML, параметры сервера, настройки инструментов или текст вне JSON.
    """

    static func generationPrompt(for request: String) -> String {
        "Уточни черновик по этому описанию:\n\n" + request
    }

    var generationRequest: String {
        "Название: \(title)\nОписание: \(summary)\nИнструкции:\n\(instructions)"
    }

    static func parseGenerated(_ response: String) throws -> SkillDraft {
        struct Fields: Decodable {
            let title: String
            let summary: String
            let instructions: String
        }
        var source = clean(response)
        if source.hasPrefix("```"), source.hasSuffix("```"), let firstLine = source.firstIndex(of: "\n") {
            source = String(source[source.index(after: firstLine)...].dropLast(3))
        }
        guard let fields = try? JSONDecoder().decode(Fields.self, from: Data(source.utf8)) else {
            throw SuperGemError("Модель вернула черновик в другом формате. Текущий черновик сохранён в редакторе.")
        }
        let draft = SkillDraft(title: clean(fields.title), summary: clean(fields.summary), instructions: clean(fields.instructions))
        if let message = draft.validationMessage { throw SuperGemError(message) }
        return draft
    }

    private static func extractTitle(from text: String) -> (title: String, instructions: String)? {
        let pattern = #"(?i)^(?:(?:под\s+названием|с\s+названием)\s+)?[«\"“„]([^»\"”“\n]+)[»\"”“]\s*[:.,;—–-]?\s*"#
        if let match = text.range(of: pattern, options: .regularExpression),
           let opener = text[match].firstIndex(where: { "«\"“„".contains($0) }),
           let closer = text[text.index(after: opener)...].firstIndex(where: { "»\"”“".contains($0) }) {
            let title = clean(String(text[text.index(after: opener)..<closer]))
            if !title.isEmpty { return (title, clean(String(text[match.upperBound...]))) }
        }
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let title = clean(String(text[..<colon]))
        guard !title.isEmpty, title.count <= 60, title.split(whereSeparator: \.isWhitespace).count <= 7,
              !title.contains(where: { $0.isNewline || ".!?".contains($0) }) else { return nil }
        return (title, clean(String(text[text.index(after: colon)...])))
    }

    private static func wantsChart(_ text: String) -> Bool {
        let chart = #"(?:график\w*|диаграмм\w*|chart)"#
        let negated = #"(?i)\b(?:без\s+|не\s+(?:строй\w*|показывай\w*|добавляй\w*)\s+)"# + chart + #"\b"#
        let requested = #"(?i)\b"# + chart + #"\b(?!\s+(?:работ\w*|смен\w*))"#
        return text.range(of: requested, options: .regularExpression) != nil
            && text.range(of: negated, options: .regularExpression) == nil
    }

    private static func clipped(_ value: String, to limit: Int) -> String {
        let value = clean(value)
        guard value.count > limit else { return value }
        return clean(String(value.prefix(limit - 1))) + "…"
    }

    static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
