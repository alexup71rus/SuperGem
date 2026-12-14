import XCTest
@testable import SuperGem

final class ToolRecoveryTests: XCTestCase {
    @MainActor func testCardCallsAcceptEmptyArgumentsButDataSourcesStillValidateInputs() async throws {
        let engine = ToolRecoveryFixture([
            .call("activate_skill", ["name": "Рецепты"]), .call("render_recipes", [:]), .text("Открыто."),
            .call("activate_skill", ["name": "Рандомайзер"]), .call("render_randomizer", [:]), .text("Открыто."),
            .call("weather", [:]), .text("Какой город?"), .call("web_search", [:]), .text("Что найти?")
        ])
        let chat = try await submit("Открой каталог рецептов.", followUps: [
            "Открой рандомайзер.", "А погода?", "А поиск?"
        ], engine: engine)
        XCTAssertEqual(chat.items[1].artifacts.count, 1)
        XCTAssertEqual(chat.items[3].artifacts.count, 1)
        XCTAssertTrue(chat.items[5].toolTurns.isEmpty)
        XCTAssertTrue(chat.items[7].toolTurns.isEmpty)
        XCTAssertEqual(chat.items[5].activities.first?.failed, true)
        XCTAssertEqual(chat.items[7].activities.first?.failed, true)
    }

    @MainActor func testUnfinishedCardSurvivesClarificationWithoutPinningOrReactivation() async throws {
        let engine = ToolRecoveryFixture([
            .call("activate_skill", ["name": "Рецепты"]), .text("Какое блюдо?"),
            .call("render_recipes", ["dish": "Борщ"]), .text("Готово."), .text("Четыре."), .text("Пять.")
        ])
        let chat = try await submit("Покажи карточку с рецептами", followUps: ["Борщ", "Дважды два?", "А плюс один?"], engine: engine)
        let requests = await engine.requests
        let followUp = try XCTUnwrap(requests.dropFirst(2).first)
        XCTAssertEqual(followUp.userMessages, ["Покажи карточку с рецептами", "Борщ"])
        XCTAssertTrue(followUp.tools.contains("render_recipes"))
        XCTAssertTrue(followUp.tools.contains("web_search"))
        XCTAssertFalse(followUp.forced)
        XCTAssertEqual(followUp.callBatches.flatMap { $0 }, followUp.resultIDs)
        XCTAssertEqual(followUp.resultIDs.count, 1)
        XCTAssertEqual(chat.items[3].artifacts.count, 1)
        XCTAssertEqual(chat.items[3].toolTurns.flatMap(\.calls).map(\.name), ["render_recipes"])
        XCTAssertFalse(requests.last?.tools.contains("render_recipes") == true)
        XCTAssertFalse(requests.last?.results.contains { $0.contains("Навык активен") } == true)
    }

    @MainActor func testUnfinishedCardExpiresOnOtherTopicOrDisable() async throws {
        for disable in [false, true] {
            let engine = ToolRecoveryFixture([
                .call("activate_skill", ["name": "Рандомайзер"]), .text("Сколько кубиков?"),
                .text("Четыре."), .text("Пять.")
            ])
            let chat = try await submit("Бросим кубики?", followUps: ["Дважды два?", "А плюс один?"],
                                        disableAfterFirst: disable ? "randomizer" : nil, engine: engine)
            let requests = await engine.requests
            XCTAssertEqual(requests.dropFirst(2).first?.tools.contains("render_randomizer"), !disable)
            XCTAssertFalse(requests.last?.tools.contains("render_randomizer") == true)
            XCTAssertFalse(requests.last?.results.contains { $0.contains("Навык активен") } == true)
            XCTAssertTrue(chat.items.flatMap(\.artifacts).isEmpty)
        }
    }

    @MainActor func testRepeatedOverflowPreservesLatestClarificationAndToolChain() async throws {
        let engine = ToolRecoveryFixture([
            .text("Один"), .text("Два"), .text("Три"), .text("Какое блюдо?"),
            .overflow(tokens: 3200, limit: 3072), .text("Первые две темы"),
            .call("activate_skill", ["name": "Рецепты"]),
            .overflow(tokens: 3300, limit: 3072),
            .call("render_recipes", ["dish": "Борщ"]), .text("Готово.")
        ])
        let chat = try await submit("Первый", followUps: ["Второй", "Третий", "Открой рецепт", "Борщ"], engine: engine)
        let requests = await engine.requests
        let summaries = requests.filter(\.summary)
        XCTAssertEqual(summaries.count, 1)
        let recapInput = try XCTUnwrap(summaries.first?.userMessages.first)
        XCTAssertTrue(recapInput.contains("Первый"))
        XCTAssertTrue(recapInput.contains("Второй"))
        XCTAssertFalse(recapInput.contains("Третий"))
        XCTAssertEqual(requests.dropFirst(6).first?.userMessages, ["Третий", "Открой рецепт", "Борщ"])
        let last = try XCTUnwrap(requests.last)
        XCTAssertEqual(chat.memory.start, 6)
        XCTAssertEqual(chat.memory.compressions, 2)
        XCTAssertEqual(last.userMessages, ["Открой рецепт", "Борщ"])
        XCTAssertTrue(last.messages.contains("Какое блюдо?"))
        XCTAssertEqual(last.resultIDs, last.callBatches.flatMap { $0 })
        XCTAssertEqual(chat.items.last?.artifacts.count, 1)
        XCTAssertNil(chat.items.last?.problem)
    }

    @MainActor func testFailedToolContinuationDoesNotCommitCompaction() async throws {
        let engine = ToolRecoveryFixture([
            .text("Один"), .text("Два"), .failure(.promptTooLong), .text("Резюме"),
            .call("activate_skill", ["name": "Рецепты"]), .failure(.generation)
        ])
        let chat = try await submit("Первый", followUps: ["Второй", "Открой рецепт"], engine: engine)
        XCTAssertNotNil(chat.items.last?.problem)
        XCTAssertEqual(chat.memory.start, 0)
        XCTAssertTrue(chat.memory.summary.isEmpty)
    }

    @MainActor func testDiscoverActivateRenderAndContinue() async throws {
        let engine = ToolRecoveryFixture([
            .call("list_skills", ["query": "кубики"]),
            .call("activate_skill", ["name": "Рандомайзер"]),
            .call("render_randomizer", ["mode": "dice", "count": 2]),
            .text("Готово."), .text("Два.")
        ])
        let chat = try await submit("Выбери кубики", followUps: ["Сколько их?"], engine: engine)
        let requests = await engine.requests
        XCTAssertTrue(requests.first?.tools.contains("list_skills") == true)
        XCTAssertFalse(requests.first?.tools.contains("render_randomizer") == true)
        XCTAssertTrue(requests.contains { $0.results.contains { $0.contains("Рандомайзер") } })
        XCTAssertTrue(requests.contains { $0.tools.contains("render_randomizer") })
        XCTAssertFalse(requests.last?.callBatches.joined().contains("list_skills") == true)
        XCTAssertEqual(chat.items[1].artifacts.first?.title, "Рандомайзер")
        XCTAssertEqual(chat.items[1].activities.map(\.failed), [false, false, false])
        XCTAssertNil(chat.items[1].problem)
    }

    @MainActor func testPinnedQRRequiresNoCatalog() async throws {
        let engine = ToolRecoveryFixture([.call("render_qr", ["kind": "scan"]), .text("Готово.")])
        let chat = try await submit("Прочитай код", skill: "qr", engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.first?.tools, ["render_qr"])
        XCTAssertEqual(chat.items.last?.artifacts.first?.qr?.kind, .scan)
    }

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
        // The notification is part of the tool result. Rewriting the system
        // turn here used to force a full LiteRT prefill after every render.
        XCTAssertFalse(renderRequest.results.contains { $0.contains("показана в чате") })
        XCTAssertTrue(lookupRequest.results.contains { $0.contains("показана в чате") })
        for request in requests.dropFirst(2) {
            XCTAssertEqual(request.messages.first, renderRequest.messages.first)
            XCTAssertEqual(request.declarations, renderRequest.declarations)
        }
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
        XCTAssertTrue(requests.last?.tools.contains("render_chart") == true)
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

    @MainActor func testStoppedCardRequestSuppliesOnlyTextAndRendererToImmediateFollowUp() async throws {
        let question = "Открой карточку расходов и раздели 2700 рублей между тремя людьми без чаевых."
        let correction = "Исправь число человек на двоих. Сумму оставь прежней."
        let engine = ToolRecoveryFixture([
            .call("activate_skill", ["name": "Расходы"]), .waitForStop,
            .call("render_expenses", ["amount": 2700, "people": 2, "mode": "split"]),
            .text("По 1350 рублей."), .text("По 1350 рублей.")
        ])
        let chat = try await submit(question, followUps: [correction, "Сколько на одного?"],
                                    stopAfterRequests: 2, engine: engine)
        let requests = await engine.requests
        let followUp = try XCTUnwrap(requests.dropFirst(2).first)
        XCTAssertEqual(chat.items[1].interruption, .stopped)
        XCTAssertTrue(chat.items[1].artifacts.isEmpty)
        XCTAssertEqual(chat.items[1].toolTurns.flatMap(\.calls).map(\.name), ["activate_skill"])
        XCTAssertEqual(followUp.userMessages, [question, correction])
        XCTAssertTrue(followUp.messages.contains("Ответ остановлен"))
        XCTAssertTrue(followUp.tools.contains("render_expenses"))
        XCTAssertTrue(followUp.callBatches.isEmpty)
        XCTAssertTrue(followUp.results.isEmpty)
        XCTAssertEqual(chat.items[3].artifacts.count, 1)
        XCTAssertEqual(requests.last?.userMessages, [correction, "Сколько на одного?"])
        XCTAssertTrue(requests.last?.messages.contains("По 1350 рублей.") == true)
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

    @MainActor func testFactSearchFallsBackToWholeWordsInOneRecord() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let facts = [
            "Запасной ключ от велозамка лежит в жестяной коробке.",
            "У велозамка второй запасной ключ в ящике.",
            "Запасной ключ от дома на полке.",
            "Велозамка пока нет.",
            "Запасной ключик от велозамка у соседа.",
            "Код шкафа — 42.",
            "Код шкафа на даче — 420.",
            "Код гаража — 42."
        ].map { PersonalFact(text: $0) }
        store.set(try JSONEncoder().encode(facts), forKey: "tools.facts")
        let archives = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let hub = ToolHub(defaults: store, kiwix: KiwixStore(directory: archives, defaults: store))

        let cases: [(query: String?, matches: [Int])] = [
            (nil, Array(facts.indices)),
            ("", Array(facts.indices)),
            (" \n ", Array(facts.indices)),
            ("ключ от велозамка", [0]),
            ("велоза", [0, 1, 3, 4]),
            ("запасной ключ велозамка", [0, 1]),
            ("ВЕЛОЗАМКА, КЛЮЧ", [0, 1]),
            ("шкафа код 42", [5]),
            ("ключ гаража", []),
            ("ключ сейфа", [])
        ]
        for (query, matches) in cases {
            let arguments = query.map { ["query": $0] } ?? [:]
            let result = try await hub.execute(ToolCall(name: "fact_search", arguments: arguments))
            let found = try JSONDecoder().decode([PersonalFact].self, from: Data(result.utf8))
            XCTAssertEqual(found.map(\.id), matches.map { facts[$0].id }, query ?? "Запрос отсутствует")
            XCTAssertEqual(found.map(\.text), matches.map { facts[$0].text }, query ?? "Запрос отсутствует")
        }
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

    @MainActor func testWebOutageOnlyChangesCurrentAutomaticSearch() async throws {
        let engine = ToolRecoveryFixture([
            .call("web_search", ["query": "фьорды"]),
            .call("kiwix_search", ["query": "Фьорд"]),
            .text("Нет сети."), .text("Можно продолжить.")
        ])
        _ = try await submit("Найди сведения о фьордах.", followUps: ["А ещё?"], search: .offline, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.map { $0.tools.contains("web_search") }, [true, false, false, true])
        XCTAssertTrue(requests.allSatisfy { $0.tools.contains("kiwix_search") && !$0.forced })
        guard requests.count == 4 else { return }
        XCTAssertTrue(requests[1].tools.contains("fact_search"))
        XCTAssertTrue(requests[2].tools.contains("fact_search"))
        XCTAssertTrue(requests[0].messages.first?.contains("только по явной просьбе") == true)
        XCTAssertTrue(requests[1].messages.first?.contains("Веб-поиск недоступен") == true)
        XCTAssertTrue(requests[1].results.first?.contains("error") == true)
    }

    @MainActor func testEmptyWebResultsAndExplicitSourceStayInScope() async throws {
        for pinned in [false, true] {
            let engine = ToolRecoveryFixture([.call("web_search", ["query": "фьорды"]), .text("Уточните регион.")])
            _ = try await submit("Проверь данные.", group: pinned ? .web : nil,
                                 search: pinned ? .offline : .empty, engine: engine)
            let requests = await engine.requests
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue(requests.allSatisfy { $0.tools.contains("web_search") })
            XCTAssertTrue(requests.allSatisfy { $0.tools.contains("kiwix_search") == !pinned })
        }
        let engine = ToolRecoveryFixture([.text("Что найти?")])
        _ = try await submit("Проверь данные.", group: .kiwix, search: .offline, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.first?.tools, ["kiwix_search"])
        XCTAssertFalse(requests.first?.messages.first?.contains("web_search") == true)
    }

    @MainActor func testWrongCategoryCanRecoverThroughSkillActivation() async throws {
        let engine = ToolRecoveryFixture([
            .call("load_tools", ["category": "Расходы"]),
            .call("activate_skill", ["name": "Расходы"]),
            .call("render_expenses", ["amount": 480, "people": 2]), .text("Готово.")
        ])
        let chat = try await submit("Подели 480 поровну на двоих в карточке.", engine: engine)
        let requests = await engine.requests
        let retry = try XCTUnwrap(requests.dropFirst().first)
        let feedback = try XCTUnwrap(retry.results.last)
        XCTAssertEqual(retry.messages.first, requests.first?.messages.first)
        XCTAssertEqual(retry.resultIDs, retry.callBatches.flatMap { $0 })
        XCTAssertTrue(feedback.contains("load_tools.category"))
        XCTAssertTrue(feedback.contains("Создание навыка"))
        XCTAssertTrue(feedback.contains("activate_skill"))
        let loader = try XCTUnwrap(retry.tools.firstIndex(of: ChatToolCatalog.toolName))
        let declaration = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(retry.declarations[loader].utf8)) as? [Any])
        let schema = try XCTUnwrap(declaration.last as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        let choices = try XCTUnwrap(properties["category"]?["enum"] as? [String])
        for category in ChatToolCatalog.Category.allCases {
            XCTAssertEqual(feedback.contains(category.rawValue), choices.contains(category.rawValue))
        }
        XCTAssertEqual(chat.items.last?.artifacts.count, 1)
        XCTAssertEqual(chat.items.last?.toolTurns.flatMap(\.calls).map(\.name), ["activate_skill", "render_expenses"])
    }

    @MainActor func testExtendedToolsExpireAndStillRequireApproval() async throws {
        let engine = ToolRecoveryFixture([
            .call("load_tools", ["category": "Редактирование памяти"]),
            .call("fact_delete", ["id": "sample"]),
            .text("Остаётся в памяти.")
        ])
        let chat = try await submit("Удали факт.", followUps: ["Что с ним?"], approve: false, engine: engine)
        let requests = await engine.requests
        guard requests.count == 3 else { return XCTFail("Unexpected request count") }
        XCTAssertEqual(requests.map { $0.tools.contains("fact_delete") }, [false, true, false])
        XCTAssertTrue(requests.allSatisfy { !$0.tools.contains("reminder_edit") })
        XCTAssertTrue(requests.last?.results.isEmpty == true)
        XCTAssertEqual(requests.last?.userMessages, ["Что с ним?"])
        XCTAssertEqual(chat.items[1].text, "Действие отменено.")
        XCTAssertEqual(chat.hub.facts.count, 2)
        XCTAssertEqual(chat.items[1].activities.map(\.name), ["Подключить инструменты", "Удалить факт"])
    }

    @MainActor func testSearchPressureKeepsClarificationAndRestoresNoDiscardedExcerpts() async throws {
        let engine = ToolRecoveryFixture([
            .call("web_search", ["query": "расписание"]),
            .call("web_search", ["query": "расписание декабрь"]),
            .text("Зал открыт."), .failure(.promptTooLong), .text("В 17 часов."), .text("В 17 часов.")
        ])
        let chat = try await submit("Уточни расписание.", followUps: ["А в декабре?", "Напомни время."],
                                    search: .museum, engine: engine)
        let requests = await engine.requests
        guard requests.count == 6 else { return XCTFail("Unexpected request count") }
        let full = try XCTUnwrap(requests[2].results.first)
        let brief = try XCTUnwrap(requests[4].results.first)
        XCTAssertLessThan(brief.utf8.count, full.utf8.count)
        XCTAssertTrue(brief.contains("в 17 часов"))
        XCTAssertTrue(brief.contains("https://example.org/hall"))
        XCTAssertEqual(requests[4].results, requests[5].results)
        XCTAssertEqual(requests[4].userMessages, ["Уточни расписание.", "А в декабре?"])
        XCTAssertTrue(requests[2].results.last?.contains("уже приведены") == true)
        XCTAssertEqual(requests[5].resultIDs, requests[5].callBatches.flatMap { $0 })
        XCTAssertEqual(chat.memory.compressions, 0)
        XCTAssertEqual(chat.memory.briefSearchBefore, 2)
        XCTAssertEqual(chat.items[1].sources.count, 3)
        XCTAssertEqual(chat.items[1].activities[0].search?.pages.count, 3)
        XCTAssertEqual(chat.items[1].toolTurns[1].text, full)
    }

    @MainActor func testNativeBindingsRenderVerifiedResultsAndRespectIndependentSwitches() async throws {
        let engine = ToolRecoveryFixture([
            .call("weather", ["city": "Тула"]), .text("Снег."),
            .call("exchange_rates", ["currency": "USD"]), .text("Курс."),
            .call("exchange_rates", ["currency": "EUR"]), .text("Курс текстом.")
        ])
        let source = try XCTUnwrap(URL(string: "https://example.org/rates"))
        weak var library: SkillLibrary?
        let chat = try await submit("Прогноз", skill: "weather", followUps: ["Курс доллара", "Курс евро"],
            makeHub: { store, archives in
                let providers = NativeSkillTools(defaults: store, weather: { args in
                    XCTAssertEqual(args["city"] as? String, "Тула")
                    return SkillToolOutput(text: "Снег", data: ["city": "Тула", "temperature_c": -3,
                        "weather_code": 71, "is_day": true, "days": []], detail: "Тула, Россия")
                }, currency: { args in
                    let code = args["currency"] as? String
                    if code == "EUR" { library?.setEnabled(false, for: "chart") }
                    let value = code == "USD" ? 82.5 : 97.1
                    return SkillToolOutput(text: String(value),
                        data: ["title": code ?? "", "points": [["label": "01.01", "value": value]]],
                        source: source)
                })
                return ToolHub(defaults: store, kiwix: archives, nativeSkills: providers)
            }, configure: { library = $0.skills }, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests[0].tools, ["weather"])
        XCTAssertTrue(requests.allSatisfy { !$0.tools.contains("render_weather") && !$0.tools.contains("render_chart") })
        XCTAssertEqual(chat.items[1].activities.first?.resolvedPlace, "Тула, Россия")
        XCTAssertEqual(chat.items[1].artifacts.first?.title, "Погода")
        XCTAssertEqual(chat.items[3].artifacts.first?.title, "График")
        XCTAssertEqual(chat.items[3].sources.first?.url, source)
        XCTAssertTrue(chat.items[5].artifacts.isEmpty)
        XCTAssertTrue(chat.items[5].activities.first?.result.contains("97.1") == true)
        XCTAssertTrue(chat.items[5].activities.first?.result.contains("недоступна") == true)
    }

    @MainActor func testSkillCombinesPrivateLookupApprovedMCPAndAutomaticCardForOneTurn() async throws {
        try await checkMeetingSkill(validData: true)
    }

    @MainActor func testFailedCardDoesNotReportAnAlreadyCompletedMCPActionAsFailed() async throws {
        try await checkMeetingSkill(validData: false)
    }

    @MainActor private func checkMeetingSkill(validData: Bool) async throws {
        let url = try XCTUnwrap(URL(string: "https://travel.example.org/mcp"))
        var calls = 0
        let engine = ToolRecoveryFixture([
            .call("activate_skill", ["name": "meeting"]),
            .call("fact_search", ["query": "Смета"]),
            .call("schedule", ["day": "суббота"]),
            .text("Встреча в 15:00."), .text("Готово.")
        ])
        let chat = try await submit("Проверь расписание", followUps: ["Спасибо"], approve: true,
            makeHub: { defaults, archives in
                ToolHub(defaults: defaults, kiwix: archives, skillMCPCall: { endpoint, _, remote, args in
                    calls += 1
                    XCTAssertEqual(endpoint, url)
                    XCTAssertEqual(remote, "lookup")
                    XCTAssertEqual(args["day"] as? String, "суббота")
                    if !validData {
                        return #"{"structuredContent":{"time":15},"content":[{"type":"text","text":"Встреча в 15:00"}]}"#
                    }
                    return #"{"structuredContent":{"time":"15:00"},"content":[{"type":"text","text":"Встреча"}]}"#
                })
            }, configure: { chat in
                let directory = chat.skills.directory.appendingPathComponent("meeting")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let manifest = """
                {"title":"Расписание","description":"Встречи","uses":["fact_search"],
                 "servers":[{"name":"calendar","url":"\(url.absoluteString)"}],
                 "tools":[{"name":"schedule","server":"calendar","tool":"lookup","description":"Встречи",
                   "schema":{"type":"object","properties":{"day":{"type":"string"}},"required":["day"]},"render":"self"}],
                 "artifact":{"tool":"render_meeting","template":"card.html","schema":{"type":"object",
                   "properties":{"time":{"type":"string"}},"required":["time"]}}}
                """
                try Data(manifest.utf8).write(to: directory.appendingPathComponent("manifest.json"))
                try Data("<b>Встреча</b>".utf8).write(to: directory.appendingPathComponent("card.html"))
                chat.skills.reload()
                let server = try XCTUnwrap(chat.hub.registeredSkillServers.first { $0.url == url })
                XCTAssertFalse(chat.isSkillAvailable("meeting"))
                chat.hub.setApproval(true, for: server)
                XCTAssertTrue(chat.isSkillAvailable("meeting"))
            }, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(requests.map { $0.tools.contains("schedule") }, [false, true, true, true, false])
        XCTAssertTrue(requests.allSatisfy { !$0.tools.contains("render_meeting") && !$0.tools.contains("mcp_call") })
        if validData {
            let card = try XCTUnwrap(chat.items[1].artifacts.first)
            let encoded = try XCTUnwrap(card.html.components(separatedBy: "application/octet-stream\">").last?.components(separatedBy: "<").first)
            let payload = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(Data(base64Encoded: encoded)))
            XCTAssertEqual(payload, ["time": "15:00"])
        } else {
            XCTAssertTrue(chat.items[1].artifacts.isEmpty)
            let result = try XCTUnwrap(chat.items[1].activities.last?.result)
            XCTAssertTrue(result.contains("Инструмент выполнен"))
            XCTAssertTrue(result.contains("Встреча в 15:00"))
        }
        XCTAssertEqual(chat.items[1].activities.map(\.failed), [false, false, false])
        do {
            _ = try await chat.hub.callSkillMCP(SkillServer(name: "calendar", url: url), tool: "lookup", arguments: [:])
            XCTFail("The connection should no longer be available.")
        } catch is SuperGemError {}
        XCTAssertEqual(calls, 1)
    }

    @MainActor func testSavedSkillCombinesSourcesAndCardWithoutExposingOtherTools() async throws {
        let engine = ToolRecoveryFixture([.call("render_expenses", ["amount": 2460, "people": 3]), .text("Готово.")])
        let chat = try await submit("Покажи", configure: { chat in
            var draft = SkillDraft(title: "Сводка", summary: "Данные", instructions: "Раздели счёт.",
                                   cardSkillID: "expenses", source: .web)
            draft.uses = ["weather", "fact_search"]
            let id = try chat.skills.save(draft)
            chat.selectedSkill = id
        }, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.first?.tools.sorted(), ["fact_search", "render_expenses", "weather", "web_search"])
        XCTAssertEqual(chat.items.last?.artifacts.first?.title, "Расходы")
    }

    @MainActor func testReminderSkillRequiresApprovalWithoutStartingEventKitOnDenial() async throws {
        let engine = ToolRecoveryFixture([.call("reminder_add", ["title": "Не записывать"])])
        let chat = try await submit("Добавь", skill: "reminders", approve: false, engine: engine)
        let requests = await engine.requests
        XCTAssertEqual(requests.first?.tools.sorted(), ["reminder_add", "reminder_edit", "reminder_list"])
        XCTAssertEqual(chat.items.last?.text, "Действие отменено.")
        XCTAssertFalse(chat.availableTools.contains { $0.name == "reminder_add" })
    }

    private enum SearchFixture { case offline, empty, museum }

    @MainActor private func submit(_ question: String, skill: String? = nil, group: ToolGroup? = nil,
                                   followUps: [String] = [], approve: Bool? = nil, factsEnabled: Bool = true,
                                   search: SearchFixture? = nil, disableAfterFirst: String? = nil,
                                   stopAfterRequests: Int? = nil,
                                   makeHub: ((UserDefaults, KiwixStore) -> ToolHub)? = nil,
                                   configure: ((ChatSession) throws -> Void)? = nil,
                                   engine: ToolRecoveryFixture) async throws -> ChatSession {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        // The catalog checks the file header before it hands the model to the injected inference actor.
        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.gguf",
                              size: 4, sha256: String(repeating: "a", count: 64), family: .gemma4)
        defer {
            store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let models = folder.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: models.appendingPathComponent(model.localURL.lastPathComponent))
        store.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        store.set(model.id, forKey: "selectedModel")
        store.set(true, forKey: "chat.tools")
        store.set(factsEnabled, forKey: "tools.facts.enabled")
        store.set(try JSONEncoder().encode([PersonalFact(text: "Смета указывает раздел ТР-2"), PersonalFact(text: "Доставка ТР-2 включает транспорт")]), forKey: "tools.facts")
        let catalog = ModelCatalog(defaults: store, directory: models, temporaryDirectory: folder)
        if search != nil {
            let archive = KiwixArchive(id: UUID(), book: nil, title: "Test", size: 1, indexed: true, enabled: true)
            store.set(try JSONEncoder().encode([archive]), forKey: "kiwix.archives")
        }
        let kiwix = KiwixStore(directory: folder.appendingPathComponent("Archives"), defaults: store)
        let hub = makeHub?(store, kiwix) ?? ToolHub(defaults: store, kiwix: kiwix, webSearch: { _, _ in
            if search == .offline { throw URLError(.notConnectedToInternet) }
            if search == .museum {
                let text = (1...9).map { "Павильон №\($0) располагается рядом с музеем." }.joined(separator: " ")
                let rows = ["hall", "entrance", "exhibition"].map { name in
                    ["title": name, "url": "https://example.org/" + name, "snippet": "Вход в зал в 17 часов. " + text]
                }
                return try toolJSON(["provider": "Test", "results": rows])
            }
            return #"{"provider":"Test","results":[]}"#
        })
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: hub, engine: engine, defaults: store)
        for _ in 0..<200 where catalog.checkingModel {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(catalog.checkingModel)
        XCTAssertEqual(catalog.current?.id, model.id)
        chat.selectedSkill = skill
        chat.selectedGroup = group
        try configure?(chat)
        for message in [question] + followUps {
            if chat.items.count == 2, let disableAfterFirst {
                chat.skills.setEnabled(false, for: disableAfterFirst)
            }
            chat.draft = message
            chat.send()
            for _ in 0..<200 where chat.busy {
                if let approve, chat.approval != nil { chat.answer(approve) }
                if chat.items.count == 2, let stopAfterRequests, await engine.requests.count >= stopAfterRequests {
                    chat.stop()
                }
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
        case overflow(tokens: Int, limit: Int)
        case waitForStop
    }

    struct Request: Sendable {
        let tools: [String]
        let declarations: [String]
        let messages: [String]
        let userMessages: [String]
        let results: [String]
        let resultIDs: [String]
        let callBatches: [[String]]
        let forced: Bool
        let summary: Bool
    }

    private let steps: [Step]
    private(set) var requests: [Request] = []

    init(_ steps: [Step]) { self.steps = steps }
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions,
                  onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        let index = requests.count
        let declarations = try tools.map { try LocalPrompt.json([$0.name, $0.summary, $0.schema] as [Any]) }
        requests.append(Request(tools: tools.map(\.name), declarations: declarations, messages: messages.map(\.text),
                                userMessages: messages.filter { $0.role == "user" }.map(\.text),
                                results: messages.filter { $0.role == "tool" }.map(\.text),
                                resultIDs: messages.filter { $0.role == "tool" }.compactMap(\.callID),
                                callBatches: messages.filter { !$0.calls.isEmpty }.map { $0.calls.map(\.id) },
                                forced: forceTool, summary: options.maxOutputTokens != nil))
        guard index < steps.count else {
            XCTFail("Unexpected generation after scripted steps")
            return Reply(text: "Лишняя попытка")
        }
        switch steps[index] {
        case .waitForStop:
            try await Task.sleep(for: .seconds(30))
            throw SuperGemError("Expected the request to be stopped.")
        case let .failure(error): throw error
        case let .overflow(tokens, limit):
            options.onContext(ContextUsage(tokens: tokens, limit: limit))
            throw LocalEngineError.promptTooLong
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
