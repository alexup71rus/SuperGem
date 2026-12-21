import XCTest
@testable import SuperGem

@MainActor
private final class ChatLibraryFixture {
    let suite = "PhoneChats." + UUID().uuidString
    let defaults: UserDefaults
    let root: URL
    var active: URL { root.appending(path: "ChatHistory", directoryHint: .isDirectory) }

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func close() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    func load() -> PhoneChats {
        let catalog = ModelCatalog(defaults: defaults, directory: root.appending(path: "Models"),
                                   temporaryDirectory: root, cachesDirectory: root)
        let skills = SkillLibrary(directory: root.appending(path: "Skills"), bundledDirectory: nil, defaults: defaults)
        return PhoneChats(catalog: catalog, skills: skills, hub: ToolHub(defaults: defaults), directory: root,
                          defaults: defaults, adapters: root.appending(path: "Adapters"))
    }

    func seed(_ question: String, generating: Bool = false) async throws {
        let image = Attachment(name: "original.jpg", text: "Visible", jpeg: Data([1, 2, 3]))
        let call = ToolCall(id: "test", name: "fact_search", arguments: ["query": question])
        let first = ChatItem(user: true, text: question, attachments: [image])
        let last = ChatItem(user: false, text: "Ответ", toolTurns: [
            Turn(role: "assistant", text: "", calls: [call]), Turn(role: "tool", text: "Факт", callID: "test")
        ])
        let snapshot = ChatSnapshot(items: [first, last], contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(start: 2, summary: question, compressions: 1),
                                    usage: 277, generating: generating)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ChatStore(directory: active).save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
    }

    func activeText() throws -> String? {
        try ChatStore(directory: active).load()?.items.first?.text
    }
}

final class PhoneChatsTests: XCTestCase {
    @MainActor func testSwitchImmediatelyAfterInterruptedResponse() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("До закрытия", generating: true)
        let chats = files.load()
        let first = chats.activeID
        XCTAssertEqual(chats.chat.items.last?.interruption, .closed)
        await chats.newChat()
        XCTAssertNil(chats.problem)
        XCTAssertNotEqual(chats.activeID, first)
        await chats.select(first)
        XCTAssertEqual(chats.chat.items.last?.interruption, .closed)
        XCTAssertEqual(try files.activeText(), "До закрытия")
        let store = ChatStore(directory: files.active)
        _ = try store.load()
        let manifest = try Data(contentsOf: files.active.appending(path: "Index.plist"))
        let state = try PropertyListSerialization.propertyList(from: manifest, format: nil) as? [String: Any]
        XCTAssertEqual(state?["generating"] as? Bool, false)
    }

    @MainActor func testSingleHistorySurvivesNewChatSwapsAndRestarts() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Первая тема")
        let initial = files.load()
        let oldSession = initial.chat
        let first = initial.activeID
        XCTAssertEqual(initial.conversations.map(\.title), ["Первая тема"])
        initial.rename(first, to: "Важное")
        await initial.newChat()
        XCTAssertNil(initial.problem)
        XCTAssertTrue(initial.chat.items.isEmpty)
        XCTAssertTrue(initial.chat.memory.summary.isEmpty)
        XCTAssertEqual(initial.chat.usage, 0)
        XCTAssertNil(try files.activeText())

        // Simulate a relaunch with a different conversation in Studio's active directory.
        try await files.seed("Вторая тема")
        let chats = files.load()
        XCTAssertEqual(chats.conversations.count, 2)
        let second = chats.activeID
        chats.chat.draft = "Черновик"
        chats.chat.selectedGroup = .facts
        await chats.select(first)
        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.activeID, first)
        XCTAssertEqual(chats.chat.items.first?.attachments.first?.jpeg, Data([1, 2, 3]))
        XCTAssertEqual(chats.chat.items.last?.toolTurns.last?.text, "Факт")
        XCTAssertEqual(chats.chat.usage, 277)
        XCTAssertEqual(chats.chat.memory.summary, "Первая тема")
        XCTAssertTrue(chats.chat.draft.isEmpty)
        await oldSession.saveForBackground()
        XCTAssertEqual(try files.activeText(), "Первая тема")
        chats.rename(second, to: "Другая")
        await chats.select(second)
        XCTAssertEqual(chats.chat.draft, "Черновик")
        XCTAssertEqual(chats.chat.selectedGroup, .facts)
        XCTAssertEqual(try files.activeText(), "Вторая тема")
        let restored = files.load()
        XCTAssertEqual(restored.activeID, second)
        XCTAssertEqual(Set(restored.conversations.map(\.title)), ["Важное", "Другая"])
        await restored.remove(first)
        XCTAssertEqual(try files.activeText(), "Вторая тема")
        XCTAssertEqual(restored.conversations.map(\.id), [second])
        await restored.remove(second)
        XCTAssertTrue(restored.chat.items.isEmpty)
        XCTAssertTrue(files.load().conversations.isEmpty)
    }

    @MainActor func testClearAllAlsoClearsDraftsAndNeverReplaysDelayedSave() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Первая тема")
        await files.load().newChat()
        try await files.seed("Текущая тема")
        let chats = files.load()
        let source = files.root.appending(path: "original.jpg")
        try Data([8, 9]).write(to: source)
        let stale = chats.chat
        try stale.hub.saveFact(id: nil, text: "Факт вне чата")
        await chats.newChat()
        chats.chat.draft = "Ещё не отправлено"
        chats.chat.attachments = [Attachment(name: "draft", text: "Черновик")]
        let draftID = chats.activeID
        await chats.newChat()
        await chats.select(draftID)
        XCTAssertEqual(chats.chat.attachments.count, 1)
        XCTAssertEqual(chats.conversations.count, 3)
        await chats.removeAll()
        await stale.saveForBackground()
        XCTAssertNil(chats.problem)
        XCTAssertTrue(chats.conversations.isEmpty)
        XCTAssertTrue(chats.chat.items.isEmpty)
        XCTAssertTrue(chats.chat.draft.isEmpty && chats.chat.attachments.isEmpty)
        XCTAssertTrue(files.load().conversations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), Data([8, 9]))
        XCTAssertEqual(chats.chat.hub.facts.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.active.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: files.root.appending(path: "Conversations").path).isEmpty)
    }

    @MainActor func testFailedSwitchKeepsCurrentConversationWritable() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Несохранённая копия")
        let chats = files.load()
        let active = chats.activeID
        let conflict = files.root.appending(path: "Conversations")
        try Data([7]).write(to: conflict)
        await chats.newChat()
        XCTAssertNotNil(chats.problem)
        XCTAssertEqual(chats.activeID, active)
        XCTAssertEqual(try files.activeText(), "Несохранённая копия")
        try FileManager.default.removeItem(at: conflict)
        chats.problem = nil
        await chats.newChat()
        XCTAssertNil(chats.problem)
        await chats.select(active)
        XCTAssertEqual(chats.chat.items.first?.text, "Несохранённая копия")
    }
}
