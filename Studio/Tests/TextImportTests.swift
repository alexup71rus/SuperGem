import Foundation

enum TextImportTests {
    static func run() throws {
        try manualForms()
        let token = UUID().uuidString
        let next = UUID().uuidString
        let tool = StudioTool(name: UUID().uuidString, summary: "", parameters: #"{"type":"object"}"#)
        let other = StudioTool(name: UUID().uuidString, summary: "", parameters: #"{"type":"object"}"#)
        try expect(TextImport.parse(TextImport.template(focus: nil)).isEmpty, "empty text template")
        try expect(TextImport.parse(TextImport.template(focus: tool), focus: tool).isEmpty, "empty tool template")

        let source = """
        Система: \(token)
        Запрос: \(token)
        Время: 1970-01-01T00:00:00.125Z
        Аргументы:
        ```json
        {"0":1}
        ```
        Результат: 0
        Function: \(other.name)
        Arguments: {"0":2}
        Tool result: 1
        Answer:
        ```text
        ---
        User: \(token)
        ```
        Request: \(next)
        Reply: \(token)
        ---
        ---
        Запрос: \(next)
        Аргументы: {}
        Результат:
        Ответ:
        """
        let rows = TextImport.parse(source, defaults: [other], focus: tool, origin: "0.txt")
        try expect(rows.count == 2 && rows.allSatisfy(\.suitable), "mixed labels, call-only target and separators")
        guard let dialogue = rows.first, let callOnly = rows.last else { return }
        try expect(dialogue.origin == "0.txt" && dialogue.tools == [other, tool], "origin and registered tools")
        try expect(dialogue.messages.map(\.role) == [.system, .user, .assistant, .tool, .assistant, .tool, .assistant, .user, .assistant],
                   "multi-turn roles")
        try expect(dialogue.messages[1].sentAt == Date(timeIntervalSince1970: 0.125), "fractional timestamp")
        try expect(dialogue.messages[2].calls.first?.name == tool.name && dialogue.messages[4].calls.first?.name == other.name,
                   "inferred and explicit function")
        try expect(dialogue.messages[2].calls.first?.arguments == #"{"0":1}"#, "fenced arguments")
        try expect(dialogue.messages[3].resultFor == dialogue.messages[2].calls.first?.id &&
                   dialogue.messages[5].resultFor == dialogue.messages[4].calls.first?.id, "sequential results link to distinct calls")
        try expect(dialogue.messages[6].text == "```text\n---\nUser: \(token)\n```", "verbatim code block")
        try expect(callOnly.messages.last?.calls.first?.name == tool.name, "expected function call")
        _ = try WireFormat.jsonl(rows)
        let native = TextImport.parse("Запрос: \(token)\nФункция: \(tool.name)", catalog: [tool.name: tool, other.name: other])
        try expect(native.count == 1 && native.first?.suitable == true && native.first?.tools == [tool],
                   "TXT calls resolve referenced catalog tools")

        let broken = "Запрос: \(token)\nАргументы: [0]"
        var parsed = TextImport.parse("\(broken)\n---\nRequest: \(next)\nAnswer: \(token)", focus: tool)
        try expect(parsed.count == 2 && parsed.first?.rawDraft == nil && parsed.first?.included == false &&
                   parsed.first?.issue != nil && parsed.last?.suitable == true, "malformed arguments preserve adjacent records")
        try expect(parsed[0].messages.last?.calls.first?.arguments == "[0]", "malformed arguments stay editable")
        parsed[0].messages[1].calls[0].arguments = "{}"
        try parsed[0].check()
        let missing = "User: \(token)\nResult: 0\nAnswer: \(next)"
        try expect(TextImport.parse(missing).first?.rawDraft == missing, "unlinked tool result")

        let tsv = "\u{feff}Ответ\tPrompt\r\n\(token)\t\(next)\r\n0\r\n\(next)\t\(token)"
        let table = TextImport.parse(tsv)
        try expect(table.count == 3 && table.first?.title == next && table.first?.detail == token &&
                   table[1].rawDraft == "0" && table.last?.suitable == true, "header order, BOM, CRLF and malformed TSV")
        let headerless = TextImport.parse("\(next)\t\(token)")
        try expect(headerless.first?.title == next && headerless.first?.detail == token, "headerless TSV")

        let wire = try StudioJSON.encode(["prompt": token, "completion": next])
        let json = TextImport.parse("```jsonl\n\(wire)\n0\n\(wire)\n```", focus: tool)
        try expect(json.count == 3 && json.first?.title == token && json.first?.tools == [tool] &&
                   json[1].rawDraft == "0" && json.last?.suitable == true, "fenced JSONL delegates to the exchange parser")
    }

    private static func manualForms() throws {
        let catalog = StudioToolCatalog.groups.flatMap(\.tools)
        let empty = try ManualTemplate(count: 2, tools: catalog).document()
        try expect(empty.components(separatedBy: "\n---\n").count == catalog.count * 2, "forms per tool")
        try expect(StudioExchange.imported(empty, catalog: catalog).isEmpty, "skip unfilled forms")
        let plain = try ManualTemplate(count: 3, tools: []).document()
        try expect(StudioExchange.imported(plain, catalog: []).isEmpty, "empty direct dialogues")
        let key = UUID().uuidString
        let stub = StudioTool(name: key, summary: key, parameters: """
        {"type":"object","additionalProperties":false,"properties":{
        "Tag":{"type":"string"},"i":{"type":"integer"},"b":{"type":"boolean"},
        "d":{"type":"number"},"p":{"type":"array","items":{"type":"integer"}},
        "m":{"type":"object"},"o":{"type":"string"}},"required":["Tag","i","b","d","p","m"]}
        """)
        let blank = try ManualTemplate(tools: [stub]).document()
        var complete = blank
        for (label, value) in [("Запрос", key), ("Аргумент Tag", "003"), ("Аргумент i", "1"), ("Аргумент b", "нет"),
                               ("Аргумент d", "1,5"), ("Аргумент p", "[1,2]"), ("Аргумент m", "{}"),
                               ("Результат", "1"), ("Ответ", key)] {
            complete = complete.replacingOccurrences(of: label + ":", with: label + ": " + value)
        }
        let rows = StudioExchange.imported(blank + "---\n" + complete + "---\n" + blank, catalog: [stub])
        guard rows.count == 1, rows[0].suitable, rows[0].messages.count == 4,
              let parsed = try rows[0].messages[1].calls.first?.toolCall(), rows[0].messages[2].resultFor == parsed.id,
              parsed.arguments["Tag"] as? String == "003", parsed.arguments["i"] as? Int == 1,
              parsed.arguments["d"] as? Double == 1.5, parsed.arguments["b"] as? Bool == false,
              parsed.arguments["m"] is StudioJSON.Object, parsed.arguments["p"] as? [Int] == [1, 2],
              parsed.arguments["o"] == nil else { throw SuperGemError("Manual typed fields failed") }
        let invalid = complete.replacingOccurrences(of: "Аргумент b: нет", with: "Аргумент b: x")
        let repaired = StudioExchange.imported(invalid + "---\n" + complete, catalog: [stub])
        try expect(repaired.count == 2 && !repaired[0].suitable && repaired[1].suitable, "partial form repair")
        let noReply = try ManualTemplate(full: false, tools: [stub]).document()
        try expect(!noReply.contains("Ответ:") && !noReply.contains("Результат:"), "call only form")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ subject: String) throws {
        if !condition() { throw SuperGemError("Text import failed: \(subject)") }
    }
}
