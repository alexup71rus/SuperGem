import XCTest
@testable import SuperGem

final class SkillChatTests: XCTestCase {
    @MainActor func testChatPreviewsLocallyAndActivatesOnlySavedDraft() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let skills = SkillLibrary(directory: folder, defaults: store)
        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.gguf",
                              size: 4, sha256: suite, family: .gemma4)
        defer { try? FileManager.default.removeItem(at: model.localURL) }
        try FileManager.default.createDirectory(at: ModelFile.directory, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: model.localURL)
        store.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: skills, hub: ToolHub(defaults: store),
                               engine: DraftFixture(), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        chat.draft = "Хочу переиспользовать разбор статей по трём главным мыслям."
        chat.send()
        while chat.busy { try await Task.sleep(for: .milliseconds(5)) }
        let draft = try XCTUnwrap(chat.skillDraft)
        XCTAssertEqual(draft.title, "Рецензент")
        XCTAssertEqual(chat.items.last?.toolTurns.first?.calls.first?.name, "create_skill")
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
        if messages.last?.role == "tool" {
            XCTAssertFalse(tools.contains { $0.name == "create_skill" })
            return Reply(text: "Проверьте черновик.")
        }
        XCTAssertTrue(tools.contains { $0.name == "create_skill" })
        return Reply(text: "", calls: [.init(name: "create_skill", arguments: [
            "title": "Рецензент", "instructions": "Выделяй три главные мысли."
        ])])
    }
}
