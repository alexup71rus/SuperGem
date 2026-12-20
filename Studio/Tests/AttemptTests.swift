import Foundation

enum AttemptTests {
    static func run() throws {
        try review()
        try repair()
        try history()
        try importedHistory()
    }

    private static func review() throws {
        let legacy = StudioRecord(messages: [.init(role: .user, text: "100"), .init(role: .assistant, text: "200")])
        var row = try JSONDecoder().decode(StudioRecord.self, from: JSONEncoder().encode(legacy))
        try row.review(.rejected)
        try expect(row == legacy && row.suitable, "старая запись сохраняет доступность для обучения")

        row.attempt = ChatAttempt(model: "x_01")
        try expect(!row.suitable, "ответ ожидает решения")
        try row.review(.rejected)
        try expect(row.attempt?.review == .rejected && !row.suitable && row.messages == legacy.messages,
                   "отклонённый ответ сохраняется в истории")
        try row.review(.approved)
        try expect(row.attempt?.review == .approved && row.suitable, "одобренный ответ подходит для обучения")
        row.included = false
        try expect(!row.suitable, "отдельная настройка включения учитывается после одобрения")
    }

    private static func repair() throws {
        let tool = StudioTool(name: "x_01", summary: "1", parameters: """
        {"type":"object","properties":{"x":{"type":"integer"}},"required":["x"],"additionalProperties":false}
        """)
        var row = StudioRecord(
            messages: [.init(role: .user, text: "100"),
                       .init(role: .assistant, calls: [.init(name: tool.name, arguments: #"{"x":true}"#)])],
            tools: [tool], attempt: ChatAttempt(model: "x_01")
        )
        try expect((try? row.review(.approved)) == nil && row.issue != nil && row.attempt?.review == .pending,
                   "булево значение не может заменить число в аргументе")
        try row.review(.rejected)
        try expect(row.attempt?.review == .rejected && !row.suitable, "невалидный ответ можно отклонить")

        row.attempt?.failure = "1"
        row.attempt?.originalMessages = row.messages
        try expect((try? row.review(.edited)) == nil && row.attempt?.failure == "1",
                   "неудачная правка сохраняет ошибку")
        row.messages[1].calls[0].arguments = #"{"x":2}"#
        try expect((try? row.review(.approved)) == nil && row.issue == nil && row.attempt?.review == .rejected,
                   "прошедшая проверку структура не отменяет ошибку генерации")
        try row.review(.edited)
        let reopened = try JSONDecoder().decode(StudioRecord.self, from: JSONEncoder().encode(row))
        try expect(reopened == row && reopened.suitable && reopened.attempt?.review == .edited &&
                   reopened.attempt?.failure == nil && reopened.attempt?.originalMessages?.last?.calls.first?.arguments == #"{"x":true}"#,
                   "сохраняются правка, исходный ответ и результат проверки")

        let exported = try WireFormat.jsonl([reopened])
        row.attempt = nil
        let baseline = try WireFormat.jsonl([row])
        try expect(exported == baseline, "в JSONL попадают только исправленные сообщения и схемы")
    }

    private static func history() throws {
        var chain = [StudioRecord]()
        for i in 1...3 {
            var row = StudioRecord(messages: [.init(role: .user, text: "\(i)"), .init(role: .assistant, text: "\(i)")],
                                   attempt: ChatAttempt(model: "x", previousID: chain.last?.id))
            try row.review(.approved)
            chain.append(row)
        }
        let all = TrainingSelection(chain)
        try expect(all.includedCount == 3 && all.dialogs.count == 1 && all.dialogs[0].messages == chain.flatMap(\.messages),
                   "история сохраняется одним диалогом")
        var sibling = chain[2]
        sibling.id = UUID()
        sibling.attempt?.previousID = chain[0].id
        let branches = TrainingSelection(chain + [sibling])
        try expect(branches.includedCount == 4 && branches.dialogs.map(\.id) == [chain[2].id, sibling.id] &&
                   branches.dialogs.last?.messages == chain[0].messages + sibling.messages,
                   "обе одобренные ветки старого чата сохраняются")
        try chain[1].review(.rejected)
        let split = TrainingSelection(chain)
        try expect(split.dialogs == [chain[0]] && split.disconnected == [chain[2].id] && split.includedCount == 1,
                   "исключённый ответ не попадает в историю следующего")
        var failed = chain[0]
        failed.attempt?.failure = "x"
        failed.attempt?.originalMessages = failed.messages
        failed.messages[0].text = "0"
        failed.messages[1].id = UUID()
        try expect((try? failed.review(.edited)) == nil, "правка только запроса не снимает ошибку")
    }

    private static func importedHistory() throws {
        let chat = UUID()
        let firstTool = StudioTool(name: "first", summary: "first", parameters: #"{"type":"object"}"#)
        let secondTool = StudioTool(name: "second", summary: "second", parameters: #"{"type":"object"}"#)
        let laterTool = StudioTool(name: "later", summary: "later", parameters: #"{"type":"object"}"#)
        func turn(_ question: String, tool: StudioTool, introduced: [StudioTool] = [],
                  previous: UUID? = nil, chatID: UUID? = nil) -> StudioRecord {
            let call = StudioCall(id: "reused", name: tool.name)
            return StudioRecord(
                messages: [.init(role: .user, text: question), .init(role: .assistant, calls: [call]),
                           .init(role: .tool, text: "result \(question)", resultFor: call.id, introduced: introduced.map(\.name)),
                           .init(role: .assistant, text: "answer \(question)")],
                tools: [tool] + introduced, phone: .init(chatID: chatID ?? chat, previousID: previous)
            )
        }
        let first = turn("first", tool: firstTool, introduced: [laterTool])
        let unrelated = turn("unrelated", tool: firstTool, chatID: UUID())
        var next = turn("next", tool: secondTool, introduced: [laterTool], previous: first.id)
        let selected = TrainingSelection([first, unrelated, next])
        let joined = selected.dialogs.last
        try expect(selected.includedCount == 3 && selected.dialogs.map(\.id) == [unrelated.id, next.id] &&
                   joined?.messages.map(\.id) == (first.messages + next.messages).map(\.id) &&
                   joined?.tools.map(\.name) == ["first", "later", "second"],
                   "импорт объединяет выбранную историю и сохраняет идентификаторы сообщений")
        try expect(joined?.messages[2].introduced == [laterTool.name] &&
                   joined?.messages[6].introduced == [laterTool.name] && joined?.messages[6].resultFor == joined?.messages[5].calls.first?.id &&
                   joined?.messages[6].resultFor != first.messages[2].resultFor && next.messages[2].resultFor == "reused",
                   "повторное открытие функций сохраняется в каждом запросе")

        var differentSchema = next
        differentSchema.tools[1].parameters = #"{"type":"object","additionalProperties":false}"#
        let incompatible = TrainingSelection([first, differentSchema])
        try expect(incompatible.dialogs == [first, differentSchema], "несовместимые схемы оставляют обе записи отдельно")

        var excluded = first
        excluded.included = false
        try expect(TrainingSelection([excluded, next]).dialogs == [next],
                   "невыбранный родитель не исключает выбранную реплику")
        next.included = false
        let comparison = TrainingSelection.dialogForComparison(next, in: [first, unrelated, next])
        let withoutHistory = TrainingSelection.dialogForComparison(next, in: [excluded, next])
        try expect(comparison?.messages.map(\.id) == (first.messages + next.messages).map(\.id) && withoutHistory == next,
                   "сравнение доступно для невыбранной цели с выбранной историей")

        next.included = true
        let partition = QualitySplit.partition([first, unrelated, next], percent: 35)
        let testIDs = Set(partition.test.map(\.id))
        try expect(!partition.train.isEmpty && !partition.test.isEmpty && testIDs.contains(first.id) == testIDs.contains(next.id),
                   "части одного чата не разделяются между обучением и проверкой")
    }

    private static func expect(_ condition: Bool, _ detail: String) throws {
        guard condition else { throw SuperGemError("Проверка записи чата не пройдена. " + detail) }
    }
}
