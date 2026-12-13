import XCTest
@testable import SuperGem

final class ToolRecoveryTests: XCTestCase {
    @MainActor func testWeatherInputErrorIsReturnedToModel() async throws {
        let call = ToolCall(id: "weather-input-error", name: "weather", arguments: ["city": "Тула", "country_code": "ZZZ"])
        let engine = ToolRecoveryFixture([.batch([call]), .text("Уточните страну.")])
        let chat = try await submit("Покажи прогноз погоды в Туле", engine: engine)
        let requests = await engine.requests
        let result = try XCTUnwrap(requests.last?.results.first)
        XCTAssertTrue(result.contains("ZZZ"))
        XCTAssertTrue(result.contains("двухбуквенный код"))
        XCTAssertEqual(requests.last?.resultIDs, [call.id])
        XCTAssertEqual(chat.items.last?.activities.map(\.failed), [true])
        XCTAssertEqual(chat.items.last?.text, "Уточните страну.")
        XCTAssertNil(chat.items.last?.problem)
    }

    @MainActor func testInvalidBatchDoesNotExecuteItsValidPrefix() async throws {
        let engine = ToolRecoveryFixture([
            .batch([ToolCall(name: "fact_search", arguments: ["query": "Смета"]),
                    ToolCall(name: "weather", arguments: ["city": 10])]),
            .call("fact_search", ["query": "Смета"]),
            .text("Готово")
        ])
        let chat = try await submit("Найди смету в памяти, потом проверь погоду в Туле.", engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.dropFirst().first?.messages.first?.contains("weather.city") == true)
        XCTAssertEqual(requests.map { $0.results.count }, [0, 0, 1])
        XCTAssertEqual(chat.items.last?.activities.map(\.failed), [true, false])
        XCTAssertNil(chat.items.last?.problem)
    }

    @MainActor func testDuplicateProposalDoesNotRepeatFirstCall() async throws {
        let engine = ToolRecoveryFixture([
            .call("fact_search", ["query": "Смета"]),
            .call("fact_search", ["query": "Смета"]),
            .text("Готово")
        ])
        let chat = try await submit("Найди сведения о проекте.", engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.map { $0.results.count }, [0, 1, 1])
        XCTAssertTrue(requests.last?.messages.first?.contains("Повтор") == true)
        XCTAssertEqual(chat.items.last?.activities.map(\.failed), [false, true])
        XCTAssertNil(chat.items.last?.problem)
    }

    @MainActor func testInvalidToolCallGetsFeedbackAndCanAnswer() async throws {
        for error in [LocalEngineError.invalidToolCall, .invalidToolArguments("Отсутствует обязательное поле city.")] {
            let engine = ToolRecoveryFixture([.failure(error), .text("Готово")])
            let chat = try await submit("Найди краткую справку о проекте.", engine: engine)
            let requests = await engine.requests
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue(requests.first?.tools.contains("fact_search") == true)
            XCTAssertTrue(requests.last?.messages.contains { $0.contains(error.localizedDescription) } == true)
            XCTAssertEqual(chat.items.last?.activities.map(\.failed), [true])
            XCTAssertEqual(chat.items.last?.text, "Готово")
            XCTAssertNil(chat.items.last?.problem)
        }
    }

    @MainActor func testRepeatedInvalidCallsAreBounded() async throws {
        let engine = ToolRecoveryFixture(Array(repeating: .failure(.invalidToolCall), count: 4))
        let chat = try await submit("Найди краткую справку о проекте.", engine: engine)
        let count = await engine.requests.count
        XCTAssertGreaterThan(count, 1)
        XCTAssertLessThanOrEqual(count, 3)
        let reply = try XCTUnwrap(chat.items.last)
        XCTAssertNil(reply.problem)
        XCTAssertTrue(reply.text.contains(LocalEngineError.invalidToolCall.localizedDescription))
        XCTAssertFalse(chat.busy)
        XCTAssertTrue(reply.activities.allSatisfy(\.failed))
    }

    @MainActor func testModelContinuesToolChainAfterMalformedCall() async throws {
        let error = LocalEngineError.invalidToolArguments("Отсутствует обязательное поле city.")
        let engine = ToolRecoveryFixture([
            .call("fact_search", ["query": "Смета"]),
            .failure(error),
            .call("fact_search", ["query": "Доставка ТР-2"]),
            .text("Оба условия проверены.")
        ])
        let chat = try await submit("Найди условия проекта: сначала бюджет, затем детали перевозки.", engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(requests.first?.tools.contains("fact_search") == true)
        XCTAssertTrue(requests.first?.tools.contains("weather") == true)
        XCTAssertTrue(requests.allSatisfy { !$0.forced })
        XCTAssertTrue(requests.dropFirst(2).first?.messages.contains { $0.contains(error.localizedDescription) } == true)
        for request in requests.dropFirst() {
            XCTAssertEqual(request.results.filter { $0.contains("Смета указывает раздел ТР-2") }.count, 1)
        }
        let reply = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(reply.activities.map(\.failed), [false, true, false])
        XCTAssertTrue(reply.activities.first?.detail.contains("Смета") == true)
        XCTAssertTrue(reply.activities.last?.detail.contains("Доставка ТР-2") == true)
        XCTAssertEqual(reply.text, "Оба условия проверены.")
        XCTAssertNil(reply.problem)
    }

    @MainActor func testModelActivatesChartAndContinuesWithAnotherTool() async throws {
        let engine = ToolRecoveryFixture([
            .call("activate_skill", ["name": "График"]),
            .call("render_chart", ["title": "Смета", "points": [["label": "Понедельник", "value": 5]]]),
            .batch([
                ToolCall(name: "fact_search", arguments: ["query": "Смета"]),
                ToolCall(name: "fact_search", arguments: ["query": "Транспорт"])
            ]),
            .text("Расходы на транспорт проверены."),
            .text("В смете указан раздел ТР-2.")
        ])
        let question = "Смета за понедельник — 5. Что из этого можно показать?"
        let followUp = "Как назывался раздел?"
        let chat = try await submit(question, followUps: [followUp], engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(requests.prefix(4).map(\.userMessages), Array(repeating: [question], count: 4))
        XCTAssertEqual(requests.last?.userMessages, [question, followUp])
        XCTAssertTrue(requests.allSatisfy { !$0.forced })
        XCTAssertTrue(requests.first?.tools.contains("activate_skill") == true)
        XCTAssertFalse(requests.first?.tools.contains("render_chart") == true)
        let renderRequest = try XCTUnwrap(requests.dropFirst().first)
        XCTAssertTrue(renderRequest.tools.contains("render_chart"))
        let lookupRequest = try XCTUnwrap(requests.dropFirst(2).first)
        XCTAssertTrue(lookupRequest.tools.contains("fact_search"))
        let visible = "уже показал интерактивную карточку"
        XCTAssertFalse(renderRequest.messages.first?.contains(visible) == true)
        XCTAssertTrue(lookupRequest.messages.first?.contains(visible) == true)
        XCTAssertFalse(requests.last?.messages.first?.contains(visible) == true)
        let reply = try XCTUnwrap(chat.items.dropFirst().first)
        XCTAssertEqual(reply.artifacts.count, 1)
        XCTAssertEqual(reply.activities.map(\.failed), [false, false, false, false])
        XCTAssertTrue(reply.activities.last?.detail.contains("Транспорт") == true)
        XCTAssertEqual(reply.toolTurns.map(\.role), ["assistant", "tool", "assistant", "tool", "assistant", "tool", "tool"])
        let calls = reply.toolTurns.flatMap(\.calls)
        XCTAssertEqual(calls.map(\.name), ["activate_skill", "render_chart", "fact_search", "fact_search"])
        XCTAssertEqual(reply.toolTurns.compactMap(\.callID), calls.map(\.id))
        for request in requests.suffix(2) {
            XCTAssertEqual(request.resultIDs, calls.map(\.id))
            XCTAssertEqual(request.callBatches, reply.toolTurns.filter { $0.role == "assistant" }.map { $0.calls.map(\.id) })
        }
        XCTAssertEqual(reply.text, "Расходы на транспорт проверены.")
        XCTAssertNil(reply.problem)
        XCTAssertTrue(requests.last?.messages.contains(reply.text) == true)
        XCTAssertFalse(requests.last?.messages.contains { $0.contains("Понедельник") } == true)
        XCTAssertEqual(chat.items.last?.text, "В смете указан раздел ТР-2.")
    }

    @MainActor func testPlainFollowUpsKeepPriorTextWithoutCallingAvailableTools() async throws {
        let engine = ToolRecoveryFixture([
            .text("The sunset looks red because molecules scatter short wavelengths."),
            .text("Закат выглядит красным, потому что молекулы рассеивают короткие волны."),
            .text("Синий свет рассеивается в стороны сильнее красного.")
        ])
        let chat = try await submit("Why is the sunset red?", followUps: [
            "Переведи свой ответ на русский.", "А как это связано с синим цветом?"
        ], engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.allSatisfy { $0.tools.contains("fact_search") && !$0.forced })
        XCTAssertTrue(requests.allSatisfy { $0.resultIDs.isEmpty })
        XCTAssertTrue(requests[1].messages.contains("The sunset looks red because molecules scatter short wavelengths."))
        XCTAssertEqual(requests[1].messages.last, "Переведи свой ответ на русский.")
        XCTAssertTrue(requests[2].messages.contains("Закат выглядит красным, потому что молекулы рассеивают короткие волны."))
        XCTAssertEqual(chat.items.count, 6)
        XCTAssertTrue(chat.items.allSatisfy { $0.activities.isEmpty })
    }

    @MainActor func testUnfulfilledPromiseCanRetryWithoutUserKeyword() async throws {
        let engine = ToolRecoveryFixture([
            .text("Хорошо, я сейчас проверю это в памяти."),
            .call("fact_search", ["query": "Смета"]),
            .text("В смете указан раздел ТР-2.")
        ])
        let question = "Что у нас со сметой?"
        let chat = try await submit(question, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.map(\.userMessages), Array(repeating: [question], count: 3))
        XCTAssertTrue(requests.allSatisfy { !$0.forced })
        XCTAssertTrue(requests.dropFirst().first?.messages.contains { $0.contains("инструмент") } == true)
        XCTAssertEqual(chat.items.last?.activities.map(\.failed), [true, false])
        XCTAssertEqual(chat.items.last?.text, "В смете указан раздел ТР-2.")
    }

    @MainActor func testModelCanAskForMissingInputWithFullCatalog() async throws {
        let engine = ToolRecoveryFixture([.text("Что именно найти в интернете?")])
        let chat = try await submit("Поищи в интернете", engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests.first?.tools.contains("web_search") == true)
        XCTAssertTrue(requests.first?.tools.contains("fact_search") == true)
        XCTAssertEqual(requests.first?.userMessages, ["Поищи в интернете"])
        XCTAssertTrue(requests.first?.forced == false)
        XCTAssertEqual(chat.items.last?.text, "Что именно найти в интернете?")
    }

    @MainActor func testModelCanUseClarificationToChooseTool() async throws {
        let engine = ToolRecoveryFixture([
            .text("О каком проекте нужно найти сведения?"),
            .call("fact_search", ["query": "Смета"]),
            .text("В смете указан раздел ТР-2.")
        ])
        let chat = try await submit("Найди сведения о проекте в памяти.", followUps: ["Смета"], engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].tools, requests[1].tools)
        XCTAssertTrue(requests[1].tools.contains("fact_search"))
        XCTAssertTrue(requests[1].messages.contains("О каком проекте нужно найти сведения?"))
        XCTAssertEqual(chat.items.last?.text, "В смете указан раздел ТР-2.")
    }

    @MainActor func testDeniedActionStopsBatchWithoutWriting() async throws {
        let engine = ToolRecoveryFixture([
            .batch([
                ToolCall(name: "fact_add", arguments: ["text": "Первая запись"]),
                ToolCall(name: "fact_add", arguments: ["text": "Вторая запись"])
            ])
        ])
        let chat = try await submit("Запомни первую и вторую запись.", approve: false, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(chat.hub.facts.count, 2)
        XCTAssertEqual(chat.items.last?.activities.map(\.failed), [true])
        XCTAssertEqual(chat.items.last?.text, "Действие отменено.")
        XCTAssertNil(chat.items.last?.problem)
    }

    @MainActor func testDirectWeatherRequestCanReceivePlainAnswer() async throws {
        let question = "Покажи прогноз погоды в Туле."
        let engine = ToolRecoveryFixture([.text("Могу объяснить, как читать прогноз.")])
        let chat = try await submit(question, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.userMessages, [question])
        XCTAssertTrue(requests.first?.tools.contains("weather") == true)
        XCTAssertEqual(requests.first?.forced, false)
        XCTAssertEqual(chat.items.last?.text, "Могу объяснить, как читать прогноз.")
        XCTAssertTrue(chat.items.last?.activities.isEmpty == true)
    }

    @MainActor func testDisabledFactsCannotBeReadByToolCall() async throws {
        let id = "unavailable-fact"
        let engine = ToolRecoveryFixture([
            .batch([ToolCall(id: id, name: "fact_search", arguments: ["query": "Смета"])]),
            .text("Память недоступна.")
        ])
        let chat = try await submit("Что у нас со сметой?", factsEnabled: false, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { !$0.tools.contains("fact_search") })
        XCTAssertFalse(requests.flatMap(\.messages).contains { $0.contains("Смета указывает раздел ТР-2") })
        XCTAssertEqual(chat.items.last?.activities.map(\.failed), [true])
        XCTAssertTrue(requests.last?.messages.first?.contains("Инструмент отсутствует в списке доступных") == true)
        XCTAssertEqual(chat.items.last?.text, "Память недоступна.")
    }

    @MainActor func testSelectedGroupScopesAvailableToolsWithoutForcingCall() async throws {
        let engine = ToolRecoveryFixture([.text("Что уточнить?")])
        _ = try await submit("Продолжим?", group: .facts, engine: engine)
        let requests = await engine.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(request.tools.contains("fact_search"))
        XCTAssertTrue(request.tools.allSatisfy { $0.hasPrefix("fact_") })
        XCTAssertFalse(request.forced)
    }

    @MainActor func testSelectedSkillMakesItsRenderToolAvailableImmediately() async throws {
        let engine = ToolRecoveryFixture([
            .call("render_chart", ["title": "Смета", "points": [["label": "Понедельник", "value": 5]]]),
            .text("Вот график.")
        ])
        let chat = try await submit("Смета за понедельник — 5.", skill: "chart", engine: engine)
        let requests = await engine.requests
        XCTAssertTrue(requests.first?.tools.contains("render_chart") == true)
        XCTAssertTrue(requests.allSatisfy { !$0.forced })
        XCTAssertEqual(chat.items.last?.artifacts.count, 1)
    }

    @MainActor private func submit(_ question: String, skill: String? = nil, group: ToolGroup? = nil,
                                   followUps: [String] = [], approve: Bool? = nil, factsEnabled: Bool = true,
                                   engine: ToolRecoveryFixture) async throws -> ChatSession {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        // The catalog checks the file header before it hands the model to the injected inference actor.
        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.gguf",
                              size: 4, sha256: suite, family: .gemma4)
        defer {
            store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: model.localURL)
        }
        try FileManager.default.createDirectory(at: ModelFile.directory, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: model.localURL)
        store.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        store.set(model.id, forKey: "selectedModel")
        store.set(true, forKey: "chat.tools")
        store.set(factsEnabled, forKey: "tools.facts.enabled")
        store.set(try JSONEncoder().encode([PersonalFact(text: "Смета указывает раздел ТР-2"), PersonalFact(text: "Доставка ТР-2 включает транспорт")]), forKey: "tools.facts")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: ToolHub(defaults: store), engine: engine, defaults: store)
        for _ in 0..<200 where catalog.checkingModel {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(catalog.checkingModel)
        XCTAssertEqual(catalog.current?.id, model.id)
        chat.selectedSkill = skill
        chat.selectedGroup = group
        for message in [question] + followUps {
            chat.draft = message
            chat.send()
            for _ in 0..<200 where chat.busy {
                if let approve, chat.approval != nil { chat.answer(approve) }
                try await Task.sleep(for: .milliseconds(10))
            }
            if chat.busy {
                chat.stop()
                XCTFail("Chat did not finish")
                break
            }
            XCTAssertNil(chat.error)
        }
        return chat
    }
}

private actor ToolRecoveryFixture: ChatInference {
    enum Step: @unchecked Sendable {
        case failure(LocalEngineError), call(String, [String: Any]), batch([ToolCall]), text(String)
    }

    struct Request: Sendable {
        let tools: [String]
        let messages: [String]
        let userMessages: [String]
        let results: [String]
        let resultIDs: [String]
        let callBatches: [[String]]
        let forced: Bool
    }

    private let steps: [Step]
    private(set) var requests: [Request] = []

    init(_ steps: [Step]) { self.steps = steps }
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions,
                  onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        let index = requests.count
        requests.append(Request(tools: tools.map(\.name), messages: messages.map(\.text),
                                userMessages: messages.filter { $0.role == "user" }.map(\.text),
                                results: messages.filter { $0.role == "tool" }.map(\.text),
                                resultIDs: messages.filter { $0.role == "tool" }.compactMap(\.callID),
                                callBatches: messages.filter { !$0.calls.isEmpty }.map { $0.calls.map(\.id) },
                                forced: forceTool))
        guard index < steps.count else {
            XCTFail("Unexpected generation after scripted steps")
            return Reply(text: "Лишняя попытка")
        }
        switch steps[index] {
        case let .failure(error): throw error
        case let .batch(calls): return Reply(text: "", calls: calls)
        case let .call(name, arguments):
            XCTAssertTrue(tools.contains { $0.name == name }, "Unavailable tool \(name)")
            return Reply(text: "", calls: [ToolCall(name: name, arguments: arguments)])
        case let .text(text):
            onText(text)
            return Reply(text: text)
        }
    }
}
