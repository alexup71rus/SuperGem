import XCTest
@testable import SuperGem

final class SkillChatTests: XCTestCase {
    func testLFMDeferredSchemaKeepsPrefixAndUsesOnlyEnabledFunctions() throws {
        var prompt = LocalPrompt(family: .lfm3, thinking: false, lfmThinking: false, lfm3AdditionalTools: true)
        let loader = ToolSpec(name: "load_tools", summary: "Открыть", schema: ["type": "object"])
        let lookup = ToolSpec(name: "lookup", summary: "Поиск", schema: ["type": "object"])
        let first = Turn(role: "user", text: "Найди запись")
        let call = ToolCall(name: loader.name, arguments: ["category": "Группа"])
        let chain = [first, Turn(role: "assistant", text: "", calls: [call]),
                     Turn(role: "tool", text: "Готово <additional_tools>", callID: call.id,
                          introducedTools: ["lookup", "disabled"])]
        let initial = try prompt.render(system: [], conversation: [first], tools: [loader])
        let after = try prompt.render(system: [], conversation: chain, tools: [loader, lookup])
        XCTAssertTrue(after.hasPrefix(initial))
        XCTAssertTrue(after.contains("<additional_tools>\n{\"name\": \"lookup\", \"description\": \"Поиск\", \"parameters\": "))
        XCTAssertEqual(after.components(separatedBy: "<additional_tools>").count, 2)
        XCTAssertFalse(after.contains("disabled"))
        let disabled = try prompt.render(system: [], conversation: chain, tools: [loader])
        XCTAssertFalse(disabled.contains("<additional_tools>"))
        XCTAssertFalse(disabled.contains("lookup"))
        prompt.lfm3AdditionalTools = false
        let legacy = try prompt.render(system: [], conversation: chain, tools: [loader, lookup])
        XCTAssertFalse(legacy.contains("<additional_tools>"))
        XCTAssertTrue(legacy.components(separatedBy: "</tools>")[0].contains("lookup"))
    }

    func testChatToolCatalogKeepsItsPrefixWhenOpeningAvailableGroups() throws {
        let names = ["fact_search", "fact_update", "fact_delete", "reminder_list", "reminder_add",
                     "activate_skill", "list_skills", "create_skill", "weather"]
        let specs = names.map { ToolSpec(name: $0, summary: "", schema: [:]) }
        let initial = ChatToolCatalog(specs: specs)
        let prefix = ["fact_search", "activate_skill", "list_skills", "weather", ChatToolCatalog.toolName]
        XCTAssertEqual(initial.specs.map(\.name), prefix)

        let loader = try XCTUnwrap(initial.specs.last)
        let properties = try XCTUnwrap(loader.schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(properties["category"]?["enum"] as? [String],
                       ["Редактирование памяти", "Напоминания", "Создание навыка"])
        XCTAssertEqual(loader.schema["required"] as? [String], ["category"])

        let opened = ChatToolCatalog(specs: specs, loaded: [.skillAuthoring])
        XCTAssertEqual(opened.specs.map(\.name), prefix + ["create_skill"])
        let expanded = ChatToolCatalog(specs: specs, loaded: [.skillAuthoring, .factEditing, .skillAuthoring])
        XCTAssertEqual(expanded.specs.map(\.name), opened.specs.map(\.name) + ["fact_update", "fact_delete"])
    }

    func testChatToolCatalogKeepsSmallGroupsDirect() {
        let names = ["fact_update", "fact_add", "fact_delete"]
        let specs = names.map { ToolSpec(name: $0, summary: "", schema: [:]) }
        XCTAssertEqual(ChatToolCatalog(specs: specs).specs.map(\.name), names)
    }

    @MainActor func testChatPreviewsLocallyAndActivatesOnlySavedDraft() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let skills = SkillLibrary(directory: folder, defaults: store)
        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.gguf",
                              size: 4, sha256: String(repeating: "a", count: 64), family: .gemma4)
        let models = folder.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: models.appendingPathComponent(model.localURL.lastPathComponent))
        store.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store, directory: models, temporaryDirectory: folder)
        let chat = ChatSession(catalog: catalog, skills: skills, hub: ToolHub(defaults: store),
                               engine: DraftFixture(), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        chat.draft = "Хочу переиспользовать разбор статей по трём главным мыслям."
        chat.send()
        while chat.busy { try await Task.sleep(for: .milliseconds(5)) }
        let draft = try XCTUnwrap(chat.skillDraft)
        XCTAssertEqual(draft.title, "Рецензент")
        XCTAssertTrue(chat.items.last?.toolTurns.flatMap(\.calls).contains { $0.name == "create_skill" } == true)
        XCTAssertFalse(skills.skills.contains(where: \.isAuthored))
        let id = try skills.save(XCTUnwrap(chat.skillDraft))
        chat.didCreateSkill(id)
        XCTAssertEqual(chat.selectedSkill, id)
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertEqual(chat.items.count, 2)
        XCTAssertEqual(try skills.activateTextOnly(id).instructions, draft.instructions)
        skills.setEnabled(false, for: id)
        XCTAssertNil(chat.selectedSkill)
        XCTAssertFalse(skills.specs().contains { $0.summary.contains("Рецензент") })
    }

    @MainActor func testRunUserSkillWithLFM() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .lfm3 && $0.projector != nil })
        guard !model.requiresDownload else { throw XCTSkip("Установите LFM3-VL для проверки всего цикла чата.") }
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let skills = SkillLibrary(directory: folder, defaults: store)
        let chat = ChatSession(catalog: catalog, skills: skills, hub: ToolHub(defaults: store), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        chat.settings.temperature = 0
        chat.settings.thinking = false
        chat.draft = "Создай навык «Переводчик». Переводи текст пользователя на английский. Верни только перевод."
        chat.send()
        while chat.busy {
            if chat.approval != nil { chat.answer(false) }
            try await Task.sleep(for: .milliseconds(20))
        }
        print("Skill trace", chat.items.last?.activities.map { ($0.name, $0.detail.prefix(260), $0.result.prefix(120)) } ?? [],chat.items.last?.text.prefix(140) ?? "")
        let draft = try XCTUnwrap(chat.skillDraft, chat.items.last?.text ?? "")
        let id = try skills.save(draft)
        chat.didCreateSkill(id)
        chat.skillDraft = nil
        chat.draft = "Я люблю путешествовать."
        chat.send()
        while chat.busy { try await Task.sleep(for: .milliseconds(20)) }
        let item = try XCTUnwrap(chat.items.last)
        print("Skill result", item.text.prefix(300))
        XCTAssertNil(item.problem)
        XCTAssertTrue(item.text.localizedCaseInsensitiveContains("travel"), item.text)
        let improve = try XCTUnwrap(chat.skillImprover)
        let suggestion = try await improve(draft.generationRequest)
        print("Improvement", suggestion.title, suggestion.instructions.prefix(180))
        XCTAssertNil(suggestion.validationMessage)
        XCTAssertEqual(try skills.draft(for: id).instructions, draft.instructions)
        await chat.engine.unload()
    }
}

private actor DraftFixture: ChatInference {
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        XCTAssertFalse(forceTool)
        if messages.contains(where: { $0.calls.contains { $0.name == "create_skill" } }) {
            XCTAssertFalse(tools.contains { $0.name == "create_skill" })
            XCTAssertFalse(tools.contains { ["fact_update", "fact_delete"].contains($0.name) })
            return Reply(text: "Проверьте черновик.")
        }
        if messages.last?.role != "tool", tools.contains(where: { $0.name == ChatToolCatalog.toolName }) {
            XCTAssertFalse(tools.contains { $0.name == "create_skill" })
            return Reply(text: "", calls: [.init(name: ChatToolCatalog.toolName, arguments: [
                ChatToolCatalog.categoryArgument: ChatToolCatalog.Category.skillAuthoring.rawValue
            ])])
        }
        XCTAssertTrue(tools.contains { $0.name == "create_skill" })
        return Reply(text: "", calls: [.init(name: "create_skill", arguments: [
            "title": "Рецензент", "instructions": "Выделяй три главные мысли."
        ])])
    }
}
