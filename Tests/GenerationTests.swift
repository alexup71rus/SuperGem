import XCTest
import UIKit
@testable import SuperGem

final class GenerationTests: XCTestCase {
    func testFeaturedMobileVariantsAndVisionPairs() throws {
        let priority = ModelFile.featured.filter(\.isPriority)
        XCTAssertEqual(priority.map(\.title), ["Gemma 4 Mobile · E2B", "Gemma 4 Mobile · E4B", "LFM 3 VL · 2B", "Gemma 4 · E2B"])
        let mobile = ModelFile.featured.filter(\.isMobileQAT)
        XCTAssertTrue(mobile.allSatisfy { $0.file.contains("UD-Q2_K_XL") && $0.projector?.file == "mmproj-F16.gguf" })
        let ids = ModelFile.featured.map(\.sha256) + ModelFile.featured.compactMap { $0.projector?.sha256 }
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
    }

    func testPerModelSettingsAndLegacyProfiles() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let one = GenerationSettings.key(fileID: "one", remote: nil)
        let two = GenerationSettings.key(fileID: "two", remote: nil)
        var settings = GenerationSettings.load(one, remote: nil, defaults: store)
        XCTAssertEqual(settings.contextLimit, 8192)
        XCTAssertTrue(settings.autoCompact)
        XCTAssertNil(settings.temperature)
        XCTAssertEqual(GenerationSettings.windows.first, 4096)
        XCTAssertEqual(GenerationSettings.windows.last, 16384)
        settings.temperature = 0
        settings.contextLimit = 16384
        settings.thinking = true
        settings.save(one, defaults: store)
        XCTAssertEqual(GenerationSettings.load(one, remote: nil, defaults: store), settings)
        XCTAssertEqual(GenerationSettings.load(two, remote: nil, defaults: store), GenerationSettings())
        XCTAssertEqual(settings.effectiveLimit(.init(maxContext: 6144)), 6144)
        let old = #"{"base":"https://example.net/v1","model":"small","vision":true,"tools":true,"reasoning":"low"}"#
        var remote = try JSONDecoder().decode(RemoteProfile.self, from: Data(old.utf8))
        XCTAssertEqual(remote.thinkingSupport, .effort)
        let first = GenerationSettings.key(fileID: "external", remote: remote)
        remote.model = "large"
        XCTAssertNotEqual(first, GenerationSettings.key(fileID: "external", remote: remote))
    }

    func testReasoningModesAndTemperature() throws {
        var profile = RemoteProfile()
        profile.model = "fixture"
        profile.reasoning = .none
        func body(_ profile: RemoteProfile, temperature: Float? = nil) throws -> [String: Any] {
            let request = try RemoteEngine.request(profile: profile, key: nil, messages: [], tools: [],
                                                   options: .init(temperature: temperature))
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        }
        profile.thinkingSupport = .none
        XCTAssertNil(try body(profile)["reasoning_effort"])
        XCTAssertNil(try body(profile)["temperature"])
        profile.thinkingSupport = .toggle
        let off = try body(profile, temperature: 0)
        XCTAssertEqual((off["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        XCTAssertEqual(off["temperature"] as? Int, 0)
        profile.reasoning = .medium
        XCTAssertEqual((try body(profile)["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], true)
        profile.thinkingSupport = .effort
        XCTAssertEqual(try body(profile)["reasoning_effort"] as? String, "medium")
    }

    func testServerReasoningAndFragmentedTags() throws {
        for (pieces, expected) in [
            ([["reasoning_content": "План"], ["content": "Ответ"]], "План"),
            ([["reasoning": "План"], ["content": "Ответ"]], "План"),
            ([["content": " \n<th"], ["content": "ink>1<"], ["content": "/thi"], ["content": "nk>Ответ"]], "1")
        ] {
            var stream = RemoteStream()
            var answer = ""
            for delta in pieces {
                let frame = try JSONSerialization.data(withJSONObject: ["choices": [["delta": delta]]])
                try stream.accept(frame) { answer += $0 }
            }
            XCTAssertEqual(try stream.reply().reasoning, expected)
            XCTAssertEqual(try stream.reply().text, "Ответ")
            XCTAssertEqual(answer, "Ответ")
        }
    }

    func testCompressionPreservesPairsAndDiscardsOldReasoning() async throws {
        var items: [ChatItem] = []
        for n in 1...5 {
            items += [ChatItem(user: true, text: "Q\(n)", context: "Q\(n)"), ChatItem(user: false, text: "A\(n)", reasoning: "hidden")]
        }
        let original = ContextMemory()
        let older = original.historicalTurns(items, vision: true)
        XCTAssertEqual(older.count, 8)
        let memory = try await original.compressed(history: older, limit: 4096) { turns in
            let transcript = try XCTUnwrap(turns.last?.text)
            XCTAssertTrue(transcript.contains("Q1"))
            XCTAssertTrue(transcript.contains("A1"))
            XCTAssertFalse(transcript.contains("Q2"))
            XCTAssertFalse(transcript.contains("hidden"))
            return "Важные факты"
        }
        let history = memory.historicalTurns(items, vision: false)
        let prompt = memory.prompt(system: "system", history: history, current: [Turn(role: "user", text: "Q5")])
        XCTAssertEqual(history.count, 6)
        XCTAssertTrue(prompt.first?.text.contains("Важные факты") == true)
        XCTAssertEqual(prompt.dropFirst().map(\.text), ["Q2", "A2", "Q3", "A3", "Q4", "A4", "Q5"])
        XCTAssertEqual(items.count, 10)
        XCTAssertEqual(original.start, 0)
        do {
            _ = try await memory.compressed(history: history, limit: 4096) { _ in throw CancellationError() }
            XCTFail("Compression ignored cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(memory.start, 2)
        let fallback = try await memory.compressed(history: history, limit: 4096, retainingRecent: false) { turns in
            let transcript = try XCTUnwrap(turns.last?.text)
            XCTAssertTrue(transcript.contains("Важные факты"))
            XCTAssertTrue(transcript.contains("Q4"))
            XCTAssertTrue(transcript.contains("A4"))
            return "Обновлённое резюме"
        }
        XCTAssertEqual(fallback.start, 8)
    }

    func testHistoryReplaysCompletedKiwixResultsAndCompactsTheirProvenance() async throws {
        let lookup = ToolCall(id: "baikal", name: "kiwix_search", arguments: ["query": "Байкал"])
        let incomplete = ToolCall(id: "missing", name: "kiwix_search", arguments: ["query": "Другой запрос"])
        let source = "Статья «Байкал»: озеро в России."
        var answer = ChatItem(user: false, text: "Проверю. Байкал находится в России.", context: source)
        answer.toolTurns = [
            Turn(role: "assistant", text: "Проверю.", calls: [lookup, incomplete], reasoning: "private thought"),
            Turn(role: "tool", text: source, callID: lookup.id),
            Turn(role: "tool", text: "orphan", callID: "unknown")
        ]
        let items = [
            ChatItem(user: true, text: "Где находится Байкал?", context: "Где находится Байкал?"), answer,
            ChatItem(user: true, text: "Расскажи о его глубине.", context: "Расскажи о его глубине."),
            ChatItem(user: false, text: "Максимальная глубина 1642 м."),
            ChatItem(user: true, text: "А какая площадь?"), ChatItem(user: false)
        ]
        let history = ContextMemory().historicalTurns(items, vision: false)
        XCTAssertEqual(history.map { $0.1.role }, ["user", "assistant", "tool", "assistant", "user", "assistant"])
        XCTAssertEqual(history[1].1.calls.map(\.id), [lookup.id])
        XCTAssertEqual(history[2].1.callID, lookup.id)
        XCTAssertEqual(history.map { $0.1.text }.filter { $0.contains(source) }, [source])
        XCTAssertEqual(history.map { $0.1.text }.filter { $0.contains("Проверю.") }, [answer.text])
        XCTAssertTrue(history.allSatisfy { $0.1.reasoning.isEmpty })
        for family in [ModelFamily.gemma4, .lfm3] {
            let prompt = LocalPrompt(family: family, thinking: true, lfmThinking: true)
            let rendered = try prompt.render(system: [], conversation: history.map(\.1), tools: [])
            XCTAssertTrue(rendered.contains("kiwix_search"))
            XCTAssertTrue(rendered.contains(source))
        }
        var remote = RemoteProfile()
        remote.model = "fixture"
        let request = try RemoteEngine.request(profile: remote, key: nil, messages: history.map(\.1), tools: [])
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        XCTAssertEqual((messages[1]["tool_calls"] as? [[String: Any]])?.first?["id"] as? String, lookup.id)
        XCTAssertEqual(messages[2]["tool_call_id"] as? String, lookup.id)
        XCTAssertNil(messages[1]["reasoning_content"])
        let memory = try await ContextMemory().compressed(history: history, limit: 4096) { turns in
            XCTAssertEqual(turns.map(\.role), ["system", "user"])
            XCTAssertTrue(turns.allSatisfy { $0.calls.isEmpty && $0.images.isEmpty })
            let transcript = try XCTUnwrap(turns.last?.text)
            XCTAssertTrue(transcript.contains("kiwix_search"))
            XCTAssertTrue(transcript.contains(source))
            XCTAssertFalse(transcript.contains("Другой запрос"))
            XCTAssertFalse(transcript.contains("private thought"))
            return "В Kiwix найдена статья «Байкал», подтверждающая, что озеро находится в России."
        }
        XCTAssertEqual(memory.start, 2)
        XCTAssertEqual(memory.historicalTurns(items, vision: false).map { $0.1.role }, ["user", "assistant"])
    }

    func testCompressionCanAdvancePastAnOversizedFinalExchange() async throws {
        let answer = String(repeating: "Source material. ", count: 620)
        let history: [(Int, Turn)] = [
            (0, Turn(role: "user", text: "Старый вопрос")),
            (1, Turn(role: "assistant", text: "Давний ответ")),
            (2, Turn(role: "user", text: "Напиши статью")),
            (3, Turn(role: "assistant", text: answer))
        ]
        let memory = try await ContextMemory().compressed(history: history, limit: 4096) { _ in
            "Пользователь получил статью."
        }
        XCTAssertEqual(memory.start, 4)
    }

    @MainActor func testSkillChangesInExistingChat() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let library = SkillLibrary(directory: folder, defaults: store)
        let chat = ChatSession(catalog: ModelCatalog(defaults: store), skills: library, hub: ToolHub(defaults: store), defaults: store)
        chat.draft = ChatExample.game("Береговые огни")
        XCTAssertTrue(chat.items.isEmpty)
        chat.selectedSkill = "game"
        library.setEnabled(false, for: "game")
        XCTAssertNil(chat.selectedSkill)
        XCTAssertFalse(library.specs()[0].summary.contains("Созвездия —"))
        library.setEnabled(false, for: "weather")
        XCTAssertFalse(chat.availableSkills.contains { $0.id == "weather" })
        library.setEnabled(true, for: "game")
        XCTAssertTrue(chat.availableSkills.contains { $0.id == "game" })
        XCTAssertTrue(chat.availableTools.contains { $0.name == "exchange_rates" })
        library.setEnabled(false, for: "chart")
        XCTAssertFalse(chat.availableTools.contains { $0.name == "exchange_rates" })
        XCTAssertEqual(chat.draft, ChatExample.game("Береговые огни"))
        XCTAssertTrue(chat.items.isEmpty)
    }

    @MainActor func testLFM3Vision() async throws { try await verifyVision(.lfm3) }
    @MainActor func testGemma4Vision() async throws { try await verifyVision(.gemma4) }

    @MainActor func testGemma4MobileVision() async throws { try await verifyVision(.gemma4, mobile: true) }

    @MainActor private func verifyVision(_ family: ModelFamily, mobile: Bool = false) async throws {
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == family && $0.isMobileQAT == mobile && $0.projector != nil })
        guard let projector = model.projectorURL, !model.requiresDownload else { throw XCTSkip("Установите \(model.title) с модулем зрения.") }
        let features = try ModelMetadata.capabilities(weight: model.localURL, projector: projector)
        print("Memory budget (MiB)", os_proc_available_memory() / 1048576, "RAM", ProcessInfo.processInfo.physicalMemory / 1048576)
        XCTAssertEqual(features.thinking, .toggle)
        XCTAssertTrue(features.vision)
        XCTAssertEqual(features.defaultTemperature, family == .lfm3 ? 0.1 : 1)
        let engine = LocalEngine()
        let size = CGSize(width: 336, height: 336)
        let renderer = UIGraphicsImageRenderer(size: size)
        for (color, expected) in [(UIColor.red, "red"), (.blue, "blue")] {
            let image = renderer.image { c in
                UIColor.white.setFill()
                c.fill(CGRect(origin: .zero, size: size))
                color.setFill()
                c.cgContext.fillEllipse(in: CGRect(x: 24, y: 24, width: 288, height: 288))
            }
            let attachment = try Attachment.photo(try XCTUnwrap(image.jpegData(compressionQuality: 0.9)), name: "test.jpg")
            XCTAssertTrue(attachment.recognized.isEmpty)
            let prompt = "What color is the circle? Answer in one English word."
            let request = ChatItem(user: true, text: prompt, attachments: [attachment]).turn(vision: true)
            XCTAssertEqual(request.images.count, 1)
            XCTAssertEqual(request.text, prompt)
            let answer = try await engine.generate(file: model.localURL, family: family, messages: [request], tools: [],
                thinking: false, options: .init(temperature: 0, projector: projector, maxOutputTokens: 64), onText: { _ in })
            XCTAssertTrue(answer.text.localizedCaseInsensitiveContains(expected), answer.text)
            XCTAssertTrue(answer.reasoning.isEmpty)
        }
        let math = try await engine.generate(file: model.localURL, family: family,
            messages: [Turn(role: "user", text: "What is 27 multiplied by 14? Answer with the number.")], tools: [],
            thinking: true, options: .init(temperature: 0, maxOutputTokens: 1400), onText: { _ in })
        XCTAssertFalse(math.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(math.text.contains("378"), math.text)
        XCTAssertFalse(math.text.contains("<think>") || math.text.contains("<|channel>"))
        let weather = ToolSpec(name: "weather", summary: "Get current weather for a city.", schema: [
            "type": "object", "required": ["city"], "properties": ["city": ["type": "string"]]
        ])
        let result = try await engine.generate(file: model.localURL, family: family,
            messages: [Turn(role: "user", text: "What's the current temperature in Paris?")], tools: [weather],
            thinking: false, forceTool: true, options: .init(temperature: 0, maxOutputTokens: 160), onText: { _ in })
        XCTAssertEqual(result.calls.first?.name, "weather")
        XCTAssertTrue((result.calls.first?.arguments["city"] as? String ?? "").contains("Paris"))
        await engine.unload()
    }
}

private actor ContextFixture: ChatInference {
    struct Capture: Sendable {
        let turns: [String]
        let instructions: String
        let toolNames: [String]
        let imageCount: Int
        let thinking: Bool
        let temperature: Float?
        let limit: Int
        let compact: Bool
    }
    private(set) var requests: [Capture] = []
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        requests.append(Capture(turns: messages.map(\.text), instructions: tools.map(\.summary).joined(separator: " "),
                                toolNames: tools.map(\.name),
                                imageCount: messages.flatMap(\.images).count, thinking: thinking, temperature: options.temperature,
                                limit: options.contextLimit, compact: options.autoCompact))
        if options.maxOutputTokens != nil {
            XCTAssertTrue(tools.isEmpty)
            return Reply(text: "Сжатое сообщение")
        }
        if messages.count > 2 {
            throw LocalEngineError.promptTooLong
        }
        if thinking { options.onReasoning("План") }
        options.onUsage(240)
        onText("Готово")
        return Reply(text: "Готово")
    }
}

extension GenerationTests {
    @MainActor func testAuthoredSkillRestrictsToolsAndRespectsSourceToggle() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .lfm3 && $0.projector != nil })
        guard !model.requiresDownload else { throw XCTSkip("Установите LFM3-VL для проверки всего цикла чата.") }
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let library = SkillLibrary(directory: folder, defaults: store)
        let hub = ToolHub(defaults: store)
        let engine = ContextFixture()
        let chat = ChatSession(catalog: catalog, skills: library, hub: hub, engine: engine, defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        let id = try library.save(SkillDraft.from(request: "Смета: Собери цены в таблицу."))
        func submit() async throws {
            chat.reset()
            chat.selectedSkill = id
            chat.draft = "Стоимость доставки"
            chat.send()
            while chat.busy { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await submit()
        let first = await engine.requests
        XCTAssertEqual(first.last?.toolNames, [])
        XCTAssertTrue(first.last?.turns.first?.contains("Собери цены в таблицу.") == true)
        var edit = try library.draft(for: id)
        edit.source = .files
        edit.cardSkillID = "chart"
        try library.save(edit)
        try await submit()
        let next = await engine.requests
        XCTAssertEqual(next.last?.toolNames.sorted(), ["library_list", "library_read", "library_search", "render_chart"])
        hub.libraryEnabled = false
        try await submit()
        XCTAssertTrue(chat.items.last?.problem?.contains("недоступен") == true)
        let end = await engine.requests
        XCTAssertEqual(end.count, 2)
    }

    @MainActor func testLiveSettingsImageSkillAndAutomaticSummary() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .lfm3 && $0.projector != nil })
        guard !model.requiresDownload else { throw XCTSkip("Установите LFM3-VL для проверки всего цикла чата.") }
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let library = SkillLibrary(directory: folder, defaults: store)
        let engine = ContextFixture()
        let chat = ChatSession(catalog: catalog, skills: library, hub: ToolHub(), engine: engine, defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(chat.capabilities.vision)
        chat.settings.contextLimit = 4096
        chat.settings.thinking = true
        chat.settings.temperature = 0.25
        chat.attachments = [Attachment(name: "photo", text: "Запрещённая подсказка OCR", jpeg: Data([1, 2, 3]))]
        chat.draft = "Первое"
        chat.send()
        chat.settings.thinking = false
        chat.settings.temperature = 0
        while chat.busy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(chat.items.last?.reasoning, "План")
        XCTAssertEqual(chat.items.last?.text, "Готово")
        XCTAssertNil(chat.items.last?.problem)
        library.setEnabled(false, for: "beacons")
        chat.draft = "Второе"
        chat.send()
        while chat.busy { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(chat.usage, 240)
        XCTAssertEqual(chat.memory.summary, "Сжатое сообщение")
        XCTAssertEqual(chat.items.last?.reasoning, "")
        XCTAssertEqual(chat.items.count, 4)
        XCTAssertNil(chat.items.last?.problem)
        let calls = await engine.requests
        guard calls.count == 4 else { return XCTFail("Expected initial, over-limit, summary and retry. Got \(calls.count)") }
        XCTAssertTrue(calls[0].thinking)
        XCTAssertEqual(calls[0].temperature, 0.25)
        XCTAssertEqual(calls[0].limit, 4096)
        XCTAssertEqual(calls[0].imageCount, 1)
        XCTAssertTrue(calls[0].toolNames.contains(SkillLibrary.activationName))
        XCTAssertTrue(calls[0].instructions.contains("Береговые огни"))
        XCTAssertTrue(calls[1].compact)
        XCTAssertTrue(calls[1].toolNames.contains(SkillLibrary.activationName))
        XCTAssertFalse(calls[1].instructions.contains("Береговые огни"))
        XCTAssertTrue(calls[2].instructions.isEmpty)
        XCTAssertFalse(calls[3].thinking)
        XCTAssertEqual(calls[3].temperature, 0)
        XCTAssertEqual(calls[3].imageCount, 0)
        XCTAssertEqual(calls[3].turns.count, 2)
        XCTAssertTrue(calls[3].turns.first?.contains("Сжатое сообщение") == true)
        XCTAssertEqual(calls[3].turns.last, "Второе")
        XCTAssertFalse(calls.flatMap(\.turns).contains { $0.contains("подсказка OCR") || $0.contains("План") })
        library.setEnabled(true, for: "beacons")
        chat.settings.autoCompact = false
        chat.draft = "Третье"
        chat.send()
        while chat.busy { try await Task.sleep(for: .milliseconds(5)) }
        let final = await engine.requests
        XCTAssertEqual(final.count, 5)
        XCTAssertTrue(final.last?.toolNames.contains(SkillLibrary.activationName) == true)
        XCTAssertTrue(final.last?.instructions.contains("Береговые огни") == true)
        XCTAssertTrue(chat.items.last?.problem?.contains("автосжатие") == true)
        chat.reset()
        XCTAssertTrue(chat.memory.summary.isEmpty)
        XCTAssertTrue(chat.items.isEmpty)
    }
}

extension GenerationTests {
    @MainActor func testLFM3ChartInChat() async throws { try await verifyChartInChat(.lfm3) }
    @MainActor func testGemma4ChartInChat() async throws { try await verifyChartInChat(.gemma4) }

    @MainActor func testGemma4MobileChartInChat() async throws { try await verifyChartInChat(.gemma4, mobile: true) }

    @MainActor private func verifyChartInChat(_ family: ModelFamily, mobile: Bool = false) async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == family && $0.isMobileQAT == mobile && $0.projector != nil })
        guard !model.requiresDownload else { throw XCTSkip("Установите \(model.title) с модулем зрения.") }
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: ToolHub(), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        chat.draft = "Построй график продаж. Понедельник — 5, вторник — 8, среда — 6."
        chat.send()
        while chat.busy {
            if chat.approval != nil { chat.answer(false) }
            try await Task.sleep(for: .milliseconds(10))
        }
        await chat.engine.unload()
        let reply = try XCTUnwrap(chat.items.last)
        XCTAssertNil(reply.problem)
        print("Chart trace", reply.activities.map { ($0.name, $0.detail.prefix(220), $0.result.prefix(160)) }, reply.text.prefix(250))
        XCTAssertEqual(reply.artifacts.first?.title, "График")
        XCTAssertFalse(reply.activities.isEmpty)
        let detail = try XCTUnwrap(reply.activities.last { !$0.failed && $0.name == "График" }?.detail)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(detail.utf8)) as? [String: Any])
        let points = try XCTUnwrap(payload["points"] as? [[String: Any]], detail)
        XCTAssertEqual(points.compactMap { $0["value"] as? Int }, [5, 8, 6])
        XCTAssertGreaterThan(chat.usage, 0)
    }
}

extension GenerationTests {
    @MainActor func testLFM3AutomaticSummaryOnDevice() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Длинный запрос проверяется на устройстве с Metal.")
        #else
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .lfm3 && $0.projector != nil })
        guard !model.requiresDownload else { throw XCTSkip("Установите LFM3-VL для проверки сжатия.") }
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: ToolHub(), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        chat.toolsEnabled = false
        chat.settings.contextLimit = 4096
        chat.settings.temperature = 0
        chat.draft = "Меня зовут Антон. Мой любимый цвет — синий. Скажи только «Привет, Антон»."
        chat.send()
        while chat.busy {
            if chat.approval != nil { chat.answer(false) }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(chat.items.last?.problem)
        let padding = String(repeating: " blue", count: 3280)
        chat.draft = "Тест длинного текста. Данные для пропуска:\n" + padding + "\nКонец данных. Как меня зовут? Ответь одним словом."
        chat.send()
        while chat.busy {
            if chat.approval != nil { chat.answer(false) }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(chat.items.last?.problem)
        XCTAssertEqual(chat.items.count, 4)
        XCTAssertEqual(chat.memory.compressions, 1)
        XCTAssertTrue(chat.memory.summary.localizedCaseInsensitiveContains("Антон"), chat.memory.summary)
        XCTAssertTrue(chat.items.last?.text.localizedCaseInsensitiveContains("Антон") == true, chat.items.last?.text ?? "")
        XCTAssertGreaterThan(chat.usage, 3200)
        XCTAssertLessThanOrEqual(chat.usage, 4096)
        await chat.engine.unload()
        #endif
    }
}

extension GenerationTests {
    func testGemmaMobileAlternateCallNeedsCompletedTurn() throws {
        let prompt = LocalPrompt(family: .gemma4, thinking: true, lfmThinking: false)
        let spec = ToolSpec(name: "weather", summary: "Weather", schema: [
            "properties": ["city": ["type": "string"]], "required": ["city"]
        ])
        func parse(_ body: String, terminated: Bool) throws -> Reply {
            var output = LocalOutput(prompt: prompt, tools: [spec])
            for byte in ("<|tool_call>call:" + body).utf8 { try output.append([byte]) { _ in } }
            if terminated { try output.endGemmaTurn() }
            return try output.finish { _ in }
        }
        let call = #"weather(city="Moscow")"#
        XCTAssertThrowsError(try parse(call, terminated: false))
        XCTAssertThrowsError(try parse(String(call.dropLast()), terminated: true))
        XCTAssertThrowsError(try parse(call + "junk", terminated: true))
        XCTAssertThrowsError(try parse(#"other(city="Moscow")"#, terminated: true))
        let accepted = try parse(call, terminated: true)
        XCTAssertEqual(accepted.calls.count, 1)
        XCTAssertEqual(accepted.calls.first?.arguments["city"] as? String, "Moscow")
    }
}

extension GenerationTests {
    func testCompactKeepsLastLongAnswerForTranslation() async throws {
        let answer = String(repeating: "Source material. ", count: 340)
        let history: [(Int, Turn)] = [
            (0, Turn(role: "user", text: "Старый вопрос")),
            (1, Turn(role: "assistant", text: "Давний ответ")),
            (2, Turn(role: "user", text: "Напиши статью")),
            (3, Turn(role: "assistant", text: answer))
        ]
        let memory = try await ContextMemory().compressed(history: history, limit: 4096) { turns in
            XCTAssertFalse(turns.last!.text.contains("Source material"))
            return "Пользователь получил ответ на первый вопрос."
        }
        XCTAssertEqual(memory.start, 2)
        let next = Turn(role: "user", text: "Переведи свой ответ на русский")
        let prompt = memory.prompt(system: "", history: history.filter { $0.0 >= memory.start }, current: [next])
        XCTAssertEqual(prompt.suffix(2).map(\.text), [answer, next.text])
        XCTAssertEqual(prompt.filter { $0.role == "user" }.map(\.text), ["Напиши статью", next.text])
    }

    @MainActor func testGemmaE2BChainedKiwix() async throws {
        let model = try XCTUnwrap(ModelFile.featured.first(where: \.isGemmaE2BQuality))
        guard !model.requiresDownload, KiwixStore.shared.archives.contains(where: { $0.enabled && $0.size == 231556461 }) else {
            throw XCTSkip("Нужны Gemma 4 E2B Q4 и wikipedia_ru_top_mini_2026-10.")
        }
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: ToolHub(defaults: store), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        chat.draft = "Сначала найди в Kiwix статью «Байкал», затем найди в Kiwix статью «Эйфелева башня». В какой стране находится каждый объект?"
        chat.send()
        while chat.busy {
            if chat.approval != nil { chat.answer(false) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let item = try XCTUnwrap(chat.items.last)
        XCTAssertNil(item.problem)
        print("Chain trace", item.activities.map { ($0.name, $0.detail) },item.text.prefix(180))
        XCTAssertEqual(item.activities.filter { !$0.failed }.count, 2)
        XCTAssertTrue(item.references.contains { $0.title == "Байкал" })
        XCTAssertTrue(item.references.contains { $0.title == "Эйфелева башня" })
        XCTAssertTrue(item.text.contains("Росс") && item.text.contains("Франц"), item.text)
        await chat.engine.unload()
    }
}

extension GenerationTests {
    @MainActor func testGemmaQualityConversation() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = try XCTUnwrap(ModelFile.featured.first(where: \.isGemmaE2BQuality))
        guard !model.requiresDownload else { throw XCTSkip("Установите Gemma 4 E2B Q4.") }
        store.set(model.id, forKey: "selectedModel")
        store.set(false, forKey: "tools.library.enabled")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: ToolHub(defaults: store), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        func ask(_ question: String) async throws -> ChatItem {
            chat.draft = question
            chat.send()
            while chat.busy {
                if chat.approval != nil { chat.answer(false) }
                try await Task.sleep(for: .milliseconds(20))
            }
            let item = try XCTUnwrap(chat.items.last)
            print("Chat check", chat.usage, item.activities.map(\.name), item.text.prefix(160), chat.memory.compressions)
            XCTAssertNil(item.problem)
            XCTAssertTrue(item.activities.isEmpty)
            return item
        }
        _ = try await ask("Напиши по-русски одну короткую фразу про рыжего кота по имени Персик, который спит на окне.")
        let translation = try await ask("Переведи свой ответ на английский.")
        XCTAssertTrue(translation.text.localizedCaseInsensitiveContains("cat"), translation.text)
        let name = try await ask("Как звали кота?")
        XCTAssertTrue(name.text.localizedCaseInsensitiveContains("Персик"), name.text)
        chat.settings.contextLimit = 4096
        _ = try await ask("Пропусти данные в скобках (" + String(repeating: " blue", count: 2400) + "). Как звали кота? Одно слово.")
        XCTAssertGreaterThan(chat.memory.compressions, 0)
        XCTAssertTrue(chat.memory.summary.localizedCaseInsensitiveContains("Персик"), chat.memory.summary)
        let after = try await ask("Назови имя кота из нашей переписки по-русски.")
        print("Chat recap", chat.memory.summary.prefix(500))
        XCTAssertTrue(after.text.localizedCaseInsensitiveContains("Персик"), after.text)
        await chat.engine.unload()
    }
}

extension GenerationTests {
    @MainActor func testGemmaExamples() async throws {
        try await checkExamples(model: XCTUnwrap(ModelFile.featured.first(where: \.isGemmaE2BQuality)))
    }

    @MainActor func testLFMExamples() async throws {
        try await checkExamples(model: XCTUnwrap(ModelFile.featured.first { $0.family == .lfm3 && $0.projector != nil }))
    }

    @MainActor private func checkExamples(model: ModelFile) async throws {
        guard !model.requiresDownload else { throw XCTSkip("Установите \(model.title).") }
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        store.set(model.id, forKey: "selectedModel")
        store.set(false, forKey: "tools.library.enabled")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: ToolHub(defaults: store), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        func ask(_ prompt: String) async throws -> ChatItem {
            chat.reset()
            chat.draft = prompt
            XCTAssertTrue(chat.items.isEmpty)
            XCTAssertNil(chat.selectedGroup)
            XCTAssertNil(chat.selectedSkill)
            chat.send()
            while chat.busy {
                if chat.approval != nil { chat.answer(false) }
                try await Task.sleep(for: .milliseconds(20))
            }
            let answer = try XCTUnwrap(chat.items.last)
            print("Example", model.title, prompt, answer.activities.map { ($0.name, $0.detail.prefix(85), $0.result.prefix(80)) }, answer.text.prefix(140))
            XCTAssertEqual(chat.items.first?.text, prompt)
            XCTAssertNil(answer.problem)
            XCTAssertEqual(answer.artifacts.count, 1, prompt)
            return answer
        }
        let currency = try await ask(ChatExample.currency)
        XCTAssertEqual(currency.toolTurns.first?.calls.first?.name, "exchange_rates")
        XCTAssertEqual(currency.toolTurns.first?.calls.first?.arguments["currency"] as? String, "USD")
        XCTAssertEqual(currency.sources.first?.url.host, "www.cbr.ru")
        let games = chat.availableSkills.filter(\.instant)
        XCTAssertGreaterThanOrEqual(games.count, 3)
        for skill in games {
            let item = try await ask(ChatExample.game(skill.title))
            XCTAssertEqual(item.toolTurns.first?.calls.first?.name, SkillLibrary.activationName)
            XCTAssertEqual(item.toolTurns.first?.calls.first?.arguments["name"] as? String, skill.title)
            XCTAssertEqual(item.artifacts.first?.title, skill.title)
        }
        let weather = try await ask(ChatExample.weather)
        XCTAssertEqual(weather.toolTurns.first?.calls.first?.name, "weather")
        XCTAssertTrue(weather.activities.first?.resolvedPlace?.contains("Тула") == true)
        await chat.engine.unload()
    }
}
