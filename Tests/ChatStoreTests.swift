import XCTest
@testable import SuperGem

final class ChatStoreTests: XCTestCase {
    func testRestoresTranscriptAndMetadataWithoutRewritingOlderRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        let image = Attachment(name: "original.jpg", text: "OCR", jpeg: Data([1, 2, 3]), usedOCR: true)
        let question = ChatItem(user: true, text: "Источники", attachments: [image])
        let call = ToolCall(id: "web-1", name: "web_search",
                            arguments: ["query": "проверка", "nested": ["flag": true, "words": ["история"]]])
        let source = SearchPage(title: "Справка", url: try XCTUnwrap(URL(string: "https://example.com")),
                                snippet: "Отрывок", published: "2026-12-01")
        let article = KiwixResult(archive: "Wiki", title: "Тема", text: "Статья")
        let activity = ToolActivity(name: "Веб-поиск", detail: "проверка", privateRead: false,
                                    search: SearchEvidence(provider: "LangSearch", pages: [source]), result: "Отрывок")
        let card = Artifact(title: "График", height: 240, html: "<html></html>")
        let answer = ChatItem(user: false, text: "Ответ", activities: [activity], artifacts: [card], sources: [source],
                              references: [article], toolTurns: [
                                Turn(role: "assistant", text: "", calls: [call]),
                                Turn(role: "tool", text: "данные", callID: call.id)
                              ])
        var snapshot = ChatSnapshot(items: [question, answer], contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(start: 2, summary: "Краткая история", compressions: 1),
                                    usage: 361, generating: false)
        try await save(snapshot, to: store)
        let entries = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        snapshot.items += [ChatItem(user: true, text: "Уточнение", attachments: [image]),
                           ChatItem(user: false, text: "Продолжение")]
        try await save(snapshot, to: store, from: 2)
        let updatedEntries = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertTrue(entries.isSubset(of: updatedEntries))
        XCTAssertEqual(updatedEntries.count, 6)
        XCTAssertEqual(updatedEntries.filter { $0.hasSuffix(".jpeg") }.count, 1)

        let orphan = directory.appending(path: UUID().uuidString + ".plist")
        let orphanPhoto = directory.appending(path: UUID().uuidString + ".jpeg")
        try Data([0]).write(to: orphan)
        try Data([0]).write(to: orphanPhoto)
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanPhoto.path))
        XCTAssertEqual(restored.items.map(\.id), snapshot.items.map(\.id))
        XCTAssertEqual(restored.items[0].createdAt, question.createdAt)
        XCTAssertEqual(restored.items[0].attachments.first?.id, image.id)
        XCTAssertEqual(restored.items[0].attachments.first?.jpeg, image.jpeg)
        XCTAssertEqual(restored.items[2].attachments.first?.jpeg, image.jpeg)
        XCTAssertEqual(restored.items[0].attachments.first?.text, "OCR")
        XCTAssertEqual(restored.items[1].activities.first?.id, activity.id)
        XCTAssertEqual(restored.items[1].activities.first?.search?.pages.first?.snippet, "Отрывок")
        XCTAssertEqual(restored.items[1].artifacts.first?.id, card.id)
        XCTAssertEqual(restored.items[1].artifacts.first?.html, card.html)
        XCTAssertEqual(restored.items[1].sources.first?.url, source.url)
        XCTAssertEqual(restored.items[1].references.first?.text, "Статья")
        XCTAssertEqual(restored.items[1].toolTurns.last?.callID, call.id)
        let arguments = restored.items[1].toolTurns.first?.calls.first?.arguments
        XCTAssertEqual((arguments?["nested"] as? [String: Any])?["flag"] as? Bool, true)
        XCTAssertEqual(restored.memory.start, 2)
        XCTAssertEqual(restored.memory.summary, "Краткая история")
        XCTAssertEqual(restored.usage, 361)
        XCTAssertEqual(restored.currentScope, "local")
    }

    func testInterruptedAnswerAndClearingSurviveRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        var answer = ChatItem(user: false, text: "Начало ответа", status: "Генерирую…")
        answer.isReasoning = true
        answer.activities = [ToolActivity(name: "Погода", detail: "", privateRead: false)]
        let call = ToolCall(name: "library_read", arguments: ["path": "личное.txt"])
        answer.toolTurns = [Turn(role: "assistant", text: "", calls: [call]),
                            Turn(role: "tool", text: "Личный результат", callID: call.id)]
        let photo = Attachment(name: "private.jpg", text: "Личный текст с фото", jpeg: Data([1, 2, 3]))
        let snapshot = ChatSnapshot(items: [ChatItem(user: true, text: "Запрос", attachments: [photo]), answer],
                                    contextStart: 0, currentScope: "https://example.com/v1|model",
                                    memory: ContextMemory(), usage: 60, generating: true)
        try await save(snapshot, to: store)

        let reopened = ChatStore(directory: directory)
        let restored = try XCTUnwrap(reopened.load())
        XCTAssertFalse(restored.generating)
        XCTAssertEqual(restored.items.last?.text, "Начало ответа")
        XCTAssertEqual(restored.items.last?.problem, "Ответ прерван при закрытии приложения.")
        XCTAssertEqual(restored.items.last?.interruption, .closed)
        XCTAssertNil(restored.items.last?.status)
        XCTAssertEqual(restored.items.last?.isReasoning, false)
        XCTAssertEqual(restored.items.last?.activities.first?.failed, true)

        let current = [ChatItem(user: true, text: "Уточнение", context: "Уточнение"), ChatItem(user: false)]
        for vision in [true, false] {
            let history = restored.memory.historicalTurns(restored.items + current, vision: vision).map(\.1)
            XCTAssertEqual(history.map(\.role), ["user", "assistant"])
            XCTAssertEqual(history.map(\.text), ["Запрос", "Ответ прерван при закрытии приложения."])
            XCTAssertTrue(history.allSatisfy { $0.calls.isEmpty && $0.images.isEmpty })
        }

        var resumed = restored
        resumed.items += current
        try await save(resumed, to: reopened, from: restored.items.count)
        let reopenedAgain = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(reopenedAgain.items[1].interruption, .closed)
        XCTAssertEqual(reopenedAgain.items[1].activities.first?.failed, true)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            reopened.clear { continuation.resume(with: $0) }
        }
        XCTAssertNil(try ChatStore(directory: directory).load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testClosingWhileApprovalIsOpenDoesNotCarryTheRequestIntoContext() {
        var snapshot = ChatSnapshot(items: [
            ChatItem(user: true, text: "Запомни запись.", context: "Запомни запись."),
            ChatItem(user: false, interruption: .approvalNotGranted)
        ], contextStart: 0, currentScope: "local", memory: ContextMemory(), usage: 0, generating: true)
        snapshot.markInterrupted()

        XCTAssertEqual(snapshot.items.last?.interruption, .approvalNotGranted)
        XCTAssertEqual(snapshot.items.last?.problem, "Ответ прерван при закрытии приложения.")
        let current = [ChatItem(user: true, text: "Уточнение"), ChatItem(user: false)]
        XCTAssertTrue(snapshot.memory.historicalTurns(snapshot.items + current, vision: false).isEmpty)
    }

    @MainActor
    func testRestoredSessionKeepsLocalHistoryOutOfRemoteContext() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let directory = folder.appending(path: "history")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let store = ChatStore(directory: directory)
        let snapshot = ChatSnapshot(items: [ChatItem(user: true, text: "Личный запрос", context: "Личный запрос"),
                                            ChatItem(user: false, text: "Личный ответ")],
                                    contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(summary: "Личное резюме"), usage: 50, generating: false)
        try await save(snapshot, to: store)
        let chat = ChatSession(catalog: ModelCatalog(defaults: defaults),
                               skills: SkillLibrary(directory: folder.appending(path: "skills"), defaults: defaults),
                               hub: ToolHub(defaults: defaults), defaults: defaults,
                               store: ChatStore(directory: directory))
        XCTAssertEqual(chat.items.count, 2)
        XCTAssertEqual(chat.memory.summary, "Личное резюме")
        let current = [ChatItem(user: true, text: "Запрос к серверу"), ChatItem(user: false)]
        XCTAssertEqual(chat.memory.historicalTurns(chat.items + current, vision: true).first?.1.text, "Личный запрос")
        var remote = RemoteProfile()
        remote.base = "https://example.com/v1"
        remote.model = "same-model"
        chat.prepareContext(for: remote)
        let history = chat.memory.historicalTurns(chat.items + current, vision: true)
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(chat.memory.summary.isEmpty)
        XCTAssertEqual(chat.memory.start, 2)
        XCTAssertEqual(chat.items.first?.text, "Личный запрос")
    }

    @MainActor
    func testUnreadableHistoryCanBeClearedWithoutOverwritingIt() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let directory = folder.appending(path: "history")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = directory.appending(path: "Index.plist")
        let invalid = Data([1, 2, 3])
        try invalid.write(to: index)
        let chat = ChatSession(catalog: ModelCatalog(defaults: defaults),
                               skills: SkillLibrary(directory: folder.appending(path: "skills"), defaults: defaults),
                               hub: ToolHub(defaults: defaults), defaults: defaults,
                               store: ChatStore(directory: directory))
        XCTAssertTrue(chat.hasUnavailableHistory)
        XCTAssertTrue(chat.items.isEmpty)
        chat.draft = "Сохранённые данные ещё нужны"
        chat.send()
        XCTAssertEqual(try Data(contentsOf: index), invalid)
        chat.reset()
        await chat.saveForBackground()
        XCTAssertFalse(chat.hasUnavailableHistory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    private func save(_ snapshot: ChatSnapshot, to store: ChatStore, from row: Int = 0) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: row) { continuation.resume(with: $0) }
        }
    }
}

extension ChatStoreTests {
    @MainActor func testSwitchCloudModelsWithoutReenteringKeyAndRestoreSelection() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let legacy = #"{"base":"https://api.openai.com/v1","model":"gpt-6-luna","vision":true,"tools":true,"declaredThinking":"effort","reasoning":"none"}"#
        defaults.set(Data(legacy.utf8), forKey: "remoteProfile")
        var keys = [ProviderCredential.legacyAccount: "fixture"]
        var writes = 0
        let credential = ProviderCredential(read: { keys[$0] }, write: { value, account in
            writes += 1
            keys[account] = value
        })
        func makeCatalog() -> ModelCatalog {
            ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, credential: credential)
        }
        let catalog = makeCatalog()
        let migrationWrites = writes
        let luna = catalog.remoteProfile
        XCTAssertTrue(luna.usesResponses)
        XCTAssertTrue(luna.vision && luna.tools)
        XCTAssertEqual(luna.reasoningLevels, [.automatic, .none, .low, .medium, .high, .xhigh, .max])
        XCTAssertFalse(catalog.isRemote)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: directory, defaults: defaults),
                               hub: ToolHub(defaults: defaults), defaults: defaults)
        try catalog.selectRemote(luna)
        chat.syncModel()
        let active = catalog.selectionID
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(chat.capabilities.thinking, .effort)
        XCTAssertEqual(chat.settings.effort, .none)
        chat.settings.effort = .high
        XCTAssertFalse(chat.supportsTemperature)
        let other = CloudDiscovery.inferred(base: luna.base, model: "gpt-5.6-luna")
        try catalog.selectRemote(other)
        chat.syncModel()
        XCTAssertNotEqual(active, catalog.selectionID)
        XCTAssertEqual(chat.settings.effort, .none)
        let restored = makeCatalog()
        XCTAssertTrue(restored.isRemote)
        XCTAssertEqual(restored.remoteProfile.model, other.model)
        try catalog.selectRemote(luna)
        chat.syncModel()
        XCTAssertEqual(chat.settings.effort, .high)
        catalog.selection = "local"
        chat.syncModel()
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.remoteProfile.model, luna.model)
        let local = makeCatalog()
        XCTAssertFalse(local.isRemote)
        try local.selectRemote(local.remoteProfile)
        XCTAssertEqual(local.selectionID, active)
        XCTAssertEqual(writes, migrationWrites)
    }

    @MainActor func testProviderChangeInvalidatesPreviousCatalogAndKey() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        var keys = [ProviderCredential.legacyAccount: "fixture"]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let first = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: "gpt-6-luna")
        func makeCatalog() -> ModelCatalog {
            ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, credential: credential)
        }
        defaults.set(try JSONEncoder().encode(first), forKey: "remoteProfile")
        defaults.set(try JSONEncoder().encode([first]), forKey: "cloudModels")
        let catalog = makeCatalog()
        try catalog.saveProvider(first, newKey: nil)
        XCTAssertTrue(catalog.hasProviderKey)
        XCTAssertEqual(catalog.cloudModels.map(\.model), [first.model])
        try catalog.selectRemote(first)
        var wrong = first
        wrong.model = "text-embedding-3-small"
        XCTAssertThrowsError(try catalog.selectRemote(wrong))
        let second = CloudDiscovery.inferred(base: "https://example.net/v1", model: "custom")
        try catalog.saveProvider(second, newKey: nil)
        XCTAssertTrue(keys.isEmpty)
        XCTAssertFalse(catalog.hasProviderKey)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertTrue(catalog.cloudModels.isEmpty)
        XCTAssertThrowsError(try catalog.selectRemote(first))
        XCTAssertEqual(makeCatalog().remoteProfile.model, second.model)
    }
}

extension ChatStoreTests {
    @MainActor func testRefreshedCatalogRetiresOldSelectionAndKeepsManualIDs() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        let base = "https://fixture.example/v1"
        let connection = CloudDiscovery.inferred(base: base, model: "")
        let id = try catalog.saveProvider(connection, newKey: "fixture-first", name: "Desktop", editing: nil)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        let original = try XCTUnwrap(catalog.cloudModels.first)
        try catalog.selectRemote(original, providerID: id)
        let snapshot = catalog.remoteProfile
        XCTAssertTrue(catalog.isRemote)
        configuration.protocolClasses = [SwitchedModelFixture.self]
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.cloudModels.map(\.model), ["new-local-id"])
        XCTAssertEqual(catalog.cloudModels.first?.displayName, "Локальная модель")
        XCTAssertThrowsError(try catalog.selectRemote(original, providerID: id))
        XCTAssertThrowsError(try SavedProviderState.key(for: snapshot, defaults: defaults, credential: credential))

        let manual = CloudDiscovery.inferred(base: base, model: "custom-unlisted")
        try catalog.saveProvider(manual, newKey: nil, name: "Desktop", editing: id)
        try catalog.selectRemote(manual, providerID: id)
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(catalog.remoteProfile.model, manual.model)
    }

    @MainActor func testSameEndpointSeparatesKeysModelsAndStaleSnapshots() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        var profile = RemoteProfile()
        profile.base = "https://fixture.example/v1"

        let first = try catalog.saveProvider(profile, newKey: "fixture-first", name: "First", editing: nil)
        let second = try catalog.saveProvider(profile, newKey: "fixture-second", name: "Second", editing: nil)
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertFalse(catalog.isRemote)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
        try await catalog.refreshCloudModels(for: first, configuration: configuration)
        try await catalog.refreshCloudModels(for: second, configuration: configuration)
        let firstModel = try XCTUnwrap(catalog.providers.first { $0.id == first }?.models.first)
        let secondModel = try XCTUnwrap(catalog.providers.first { $0.id == second }?.models.first)
        XCTAssertEqual(firstModel.model, "model-for-first")
        XCTAssertEqual(secondModel.model, "model-for-second")
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertFalse(catalog.isRemote)

        try catalog.selectRemote(firstModel, providerID: first)
        let firstSnapshot = catalog.remoteProfile
        XCTAssertEqual(try SavedProviderState.key(for: firstSnapshot, defaults: defaults, credential: credential), "fixture-first")
        XCTAssertThrowsError(try catalog.selectRemote(firstModel, providerID: second))
        try catalog.selectRemote(secondModel, providerID: second)
        let secondSnapshot = catalog.remoteProfile
        XCTAssertEqual(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential), "fixture-second")
        XCTAssertThrowsError(try SavedProviderState.key(for: firstSnapshot, defaults: defaults, credential: credential))

        var movedProfile = profile
        movedProfile.base = "https://other.example/v1"
        try catalog.saveProvider(movedProfile, newKey: nil, name: "First moved", editing: first)
        XCTAssertFalse(catalog.hasKey(for: first))
        XCTAssertEqual(catalog.activeProviderID, second)
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential), "fixture-second")
        try catalog.removeProvider(second)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertTrue(keys.isEmpty)
        XCTAssertThrowsError(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential))
    }

    @MainActor func testMigratesLegacyProfileKeyAndModelSettings() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: "gpt-4o")
        defaults.set(try JSONEncoder().encode(profile), forKey: "remoteProfile")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "cloudModels")
        defaults.set(ModelCatalog.remote, forKey: "selectedModel")
        var keys = [ProviderCredential.legacyAccount: "fixture-legacy"]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        let id = try XCTUnwrap(catalog.activeProviderID)

        XCTAssertEqual(catalog.providers.map(\.name), ["OpenAI"])
        XCTAssertTrue(catalog.hasKey(for: id))
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(catalog.selectionID, GenerationSettings.key(fileID: ModelCatalog.remote, remote: profile))
        XCTAssertEqual(catalog.cloudModels.map(\.model), [profile.model])
        XCTAssertNil(keys[ProviderCredential.legacyAccount])
        XCTAssertEqual(try SavedProviderState.key(for: catalog.remoteProfile, defaults: defaults, credential: credential), "fixture-legacy")
        let reopened = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        XCTAssertEqual(reopened.activeProviderID, id)
        XCTAssertEqual(reopened.cloudModels, catalog.cloudModels)
        XCTAssertTrue(reopened.isRemote)
    }
}

private final class SwitchedModelFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"data":[{"id":"new-local-id","owned_by":"supergem","name":"Локальная модель"}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SavedProviderFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let model: String?
        switch (url.absoluteString, request.value(forHTTPHeaderField: "Authorization")) {
        case ("https://fixture.example/v1/models", "Bearer fixture-first"): model = "model-for-first"
        case ("https://fixture.example/v1/models", "Bearer fixture-second"): model = "model-for-second"
        default: model = nil
        }
        let response = HTTPURLResponse(url: url, statusCode: model == nil ? 403 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let model { client?.urlProtocol(self, didLoad: Data("{\"data\":[{\"id\":\"\(model)\"}]}".utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
