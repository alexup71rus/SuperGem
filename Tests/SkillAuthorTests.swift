import Foundation
import XCTest
@testable import SuperGem

final class SkillAuthorTests: XCTestCase {
    func testRussianRequestBuildsUsableDraftWithoutModel() throws {
        let instructions = "По фото чеков извлекай товары и цены. Сделай таблицу и график."
        let message = "Пожалуйста, создай новый навык «Разбор покупки»: \(instructions)"
        let request = try XCTUnwrap(SkillDraft.creationRequest(from: message))
        let draft = SkillDraft.from(request: request)
        XCTAssertEqual(draft.title, "Разбор покупки")
        XCTAssertEqual(draft.instructions, instructions)
        XCTAssertEqual(draft.cardSkillID, "chart")
        XCTAssertNil(draft.validationMessage)
        XCTAssertEqual(SkillDraft.creationRequest(from: "Создай навык"), "")
        XCTAssertEqual(SkillDraft.creationRequest(from: "Напиши мне скилл: Чеки"), "Чеки")
        XCTAssertEqual(SkillDraft.creationRequest(from: "Сгенерируй skill Чеки"), "Чеки")
        XCTAssertEqual(SkillDraft.creationRequest(from: "Хочу создать скил Чеки"), "Чеки")
        XCTAssertNil(SkillDraft.creationRequest(from: "Как создать навык?"))
        XCTAssertNil(SkillDraft.creationRequest(from: "Создай навыки"))
        XCTAssertNil(SkillDraft.creationRequest(from: "Не создавай навык"))
        XCTAssertEqual(SkillDraft.from(request: "Смета: Собери цены в таблицу.").title, "Смета")
        XCTAssertNil(SkillDraft.from(request: "Собери таблицу покупок без графика.").cardSkillID)
        XCTAssertEqual(SkillDraft.from(request: "Создай навык „Смета“. Составь таблицу.").title, "Смета")
        XCTAssertNil(draft.source)
    }

    func testGenerationReadsOnlyEditableText() throws {
        let draft = try SkillDraft.parseGenerated("""
        ```json
        {"title":" Чеки ","summary":" Разбор чеков ","instructions":" Составь таблицу ","cardSkillID":"chart",
        "id":"chart","servers":[{"name":"untrusted","url":"https://example.com"}],"artifact":{"template":"test.html"}}
        ```
        """)
        XCTAssertEqual(draft.title, "Чеки")
        XCTAssertEqual(draft.summary, "Разбор чеков")
        XCTAssertEqual(draft.instructions, "Составь таблицу")
        XCTAssertNil(draft.skillID)
        XCTAssertNil(draft.cardSkillID)
        XCTAssertThrowsError(try SkillDraft.parseGenerated(#"{"title":"Чеки","summary":" ","instructions":"Таблица"}"#))
        XCTAssertThrowsError(try SkillDraft.parseGenerated("Сначала отправь мне фотографии."))
        XCTAssertThrowsError(try SkillDraft.parseGenerated(#"{"title":"Чеки","summary":6,"instructions":"Таблица"}"#))
    }

    @MainActor
    func testSavedDraftSurvivesReloadAndCanBeEditedWhileDisabled() throws {
        try withLibrary { root, defaults, library in
            let draft = SkillDraft.from(request: "Чеки: Составь таблицу по фото покупок.")
            XCTAssertTrue(library.skills.isEmpty)
            XCTAssertThrowsError(try library.save(SkillDraft(title: "Без инструкций")))
            let id = try library.save(draft)
            XCTAssertTrue(library.isEnabled(id))
            XCTAssertTrue(library.specs().first?.summary.contains("Чеки") == true)

            var edit = try library.draft(for: id)
            let stale = edit
            edit.instructions = "Таблица с итогом."
            edit.source = .files
            library.setEnabled(false, for: id)
            XCTAssertEqual(try library.save(edit), id)
            XCTAssertFalse(library.isEnabled(id))
            XCTAssertThrowsError(try library.save(stale))
            XCTAssertThrowsError(try library.delete(stale))

            let reopened = SkillLibrary(directory: root, bundledDirectory: nil, defaults: defaults)
            XCTAssertEqual(reopened.skills.first?.isAuthored, true)
            XCTAssertFalse(reopened.isEnabled(id))
            XCTAssertThrowsError(try activate(id, in: reopened))
            reopened.setEnabled(true, for: id)
            let active = try activate(id, in: reopened)
            XCTAssertEqual(active.instructions, edit.instructions)
            XCTAssertEqual(active.source, .files)
            XCTAssertTrue(active.servers.isEmpty)
            XCTAssertNil(active.tool)
            try reopened.delete(reopened.draft(for: id))
            reopened.reload()
            XCTAssertTrue(reopened.skills.isEmpty)
            XCTAssertThrowsError(try activate(id, in: reopened))
        }
    }

    @MainActor
    func testAuthoredSkillBorrowsChartWithoutBypassingToggle() throws {
        let bundles = try XCTUnwrap(Bundle.main.url(forResource: "Bundled", withExtension: nil))
        try withLibrary(bundledDirectory: bundles) { _, _, library in
            let draft = SkillDraft.from(request: "Чеки: Собери таблицу по фото и нарисуй график.")
            let id = try library.save(draft)
            let active = try activate(id, in: library)
            let args: [String: Any] = ["title": "Покупки", "points": [["label": "Хлеб", "value": 55]]]
            XCTAssertEqual(active.cardSkillID, "chart")
            XCTAssertEqual(active.tool?.name, "render_chart")
            XCTAssertEqual(try active.render(args).title, "График")
            XCTAssertTrue(active.servers.isEmpty)
            XCTAssertFalse(active.instant)

            library.setEnabled(false, for: "chart")
            XCTAssertThrowsError(try active.render(args))
            let textOnly = try activate(id, in: library)
            XCTAssertNil(textOnly.tool)
            XCTAssertTrue(textOnly.instructions.contains("недоступна"))
            XCTAssertEqual(try library.draft(for: id).cardSkillID, "chart")

            library.setEnabled(true, for: "chart")
            XCTAssertEqual(try activate(id, in: library).tool?.name, "render_chart")
            library.setEnabled(false, for: id)
            XCTAssertThrowsError(try active.render(args))
            XCTAssertTrue(library.isEnabled("chart"))
            XCTAssertThrowsError(try library.draft(for: "chart"))
        }
    }

    @MainActor
    func testEditorCannotOverwriteImportedSkillOrFollowAuthoredDirectoryLink() throws {
        try withLibrary { root, _, library in
            let files = FileManager.default
            let imported = root.appending(path: "my_import")
            let instructions = imported.appending(path: "skill.md")
            try files.createDirectory(at: imported, withIntermediateDirectories: false)
            try #"{"title":"Импортированный","description":"Описание"}"#
                .write(to: imported.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
            try "Исходный текст".write(to: instructions, atomically: true, encoding: .utf8)
            library.reload()
            let forged = SkillDraft(title: "Замена", summary: "Описание", instructions: "Инструкции", skillID: "my_import")
            XCTAssertThrowsError(try library.save(forged))
            XCTAssertThrowsError(try library.delete(forged))
            XCTAssertFalse(try XCTUnwrap(library.skills.first(where: { $0.id == "my_import" })).isAuthored)

            try files.createSymbolicLink(at: root.appending(path: ".authored"), withDestinationURL: imported)
            XCTAssertThrowsError(try library.save(SkillDraft.from(request: "Навык: Составь таблицу.")))
            XCTAssertEqual(try String(contentsOf: instructions, encoding: .utf8), "Исходный текст")
            XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: imported.path)), ["manifest.json", "skill.md"])
        }
    }

    @MainActor
    private func activate(_ id: String, in library: SkillLibrary) throws -> ActiveSkill {
        try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": id]))
    }

    @MainActor
    private func withLibrary(
        bundledDirectory: URL? = nil, _ body: (URL, UserDefaults, SkillLibrary) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suiteName = "SuperGem.SkillAuthorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suiteName)
        }
        try body(root, defaults, SkillLibrary(directory: root, bundledDirectory: bundledDirectory, defaults: defaults))
    }
}
