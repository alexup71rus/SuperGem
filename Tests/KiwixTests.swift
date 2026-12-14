import XCTest
@testable import SuperGem

final class KiwixTests: XCTestCase {
    func testTitleMatchKeepsInflectedPhrasesTogether() {
        func matches(_ title: String, _ query: String) -> Bool {
            KiwixStore.matchesTitle(title, terms: query.lowercased().split { !$0.isLetter && !$0.isNumber })
        }
        XCTAssertTrue(matches("Эйфелева башня", "Эйфелеву башня"))
        XCTAssertTrue(matches("Эйфелева башня", "высота Эйфелевой башни"))
        XCTAssertTrue(matches("Байкал", "Байкал озеро глубина"))
        XCTAssertFalse(matches("Эйфелева башня", "Эйфелева выставка"))
        XCTAssertFalse(matches("Байкал (автодорога)", "Байкал"))
        XCTAssertFalse(matches("Всемирная выставка (1889)", "Эйфелеву башня"))
    }

    @MainActor func testRussianSearchInChat() async throws { try await checkRussianSource(.lfm3) }
    @MainActor func testRussianSearchWithGemmaE4B() async throws { try await checkRussianSource(.gemma4, variant: "E4B") }

    @MainActor func testGemmaQualitySearchAndFollowUp() async throws {
        try await checkRussianSource(.gemma4, variant: "E2B")
    }

    @MainActor private func checkRussianSource(_ family: ModelFamily, variant: String? = nil) async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let model = try XCTUnwrap(ModelFile.featured.first { model in
            model.family == family && !model.isLiteRT && model.projector != nil && (variant.map { model.file.contains($0) } ?? true)
        })
        guard !model.requiresDownload else { throw XCTSkip("Установите модель с модулем зрения.") }
        let hub = ToolHub(defaults: store)
        guard hub.kiwix.archives.contains(where: { $0.enabled && $0.size == 231556461 }) else {
            throw XCTSkip("Требуется выпуск wikipedia_ru_top_mini_2026-10.")
        }
        let wiki = try await hub.kiwix.search("Какая глубина Байкала?")
        let hit = try XCTUnwrap(wiki.results.first { $0.title == "Байкал" })
        XCTAssertTrue(hit.text.contains("1642"), hit.text)
        XCTAssertTrue(hit.text.contains("Сибири"), hit.text)
        XCTAssertFalse(hit.text.contains("Скрытые категории"))
        let eiffel = try await hub.kiwix.search("Эйфелева башня")
        XCTAssertTrue(eiffel.results.first?.text.contains("Париж") == true)
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: folder, defaults: store),
                               hub: hub, defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(chat.settings.temperature)
        chat.settings.thinking = false
        chat.draft = "Найди в Kiwix статью «Байкал». Где расположено озеро и какова его максимальная глубина в метрах? Ответь кратко."
        chat.send()
        while chat.busy {
            if chat.approval != nil { chat.answer(false) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let item = try XCTUnwrap(chat.items.last)
        print("Offline response", item.activities.map { $0.name + " " + $0.detail }, item.references.map(\.title), item.text.prefix(500))
        XCTAssertNil(item.problem)
        XCTAssertEqual(item.activities.first?.name, "Поиск в Kiwix")
        XCTAssertTrue(item.references.contains { $0.title.localizedCaseInsensitiveContains("Байкал") })
        XCTAssertTrue(item.text.filter { $0.isNumber }.contains("1642"), item.text)
        XCTAssertTrue(item.text.localizedCaseInsensitiveContains("Сибир"), item.text)
        let lookup = try XCTUnwrap(item.toolTurns.first?.calls.first)
        XCTAssertEqual(lookup.name, "kiwix_search")
        XCTAssertTrue(item.toolTurns.contains { $0.role == "tool" && $0.callID == lookup.id && $0.text.contains("1642") })
        if model.isGemmaE2BQuality {
            chat.draft = "Каким инструментом ты только что воспользовался? Назови его, без повторного поиска."
            chat.send()
            while chat.busy {
                if chat.approval != nil { chat.answer(false) }
                try await Task.sleep(for: .milliseconds(20))
            }
            let followUp = try XCTUnwrap(chat.items.last)
            print("Offline followup", followUp.activities.map(\.detail), followUp.text.prefix(250))
            XCTAssertNil(followUp.problem)
            XCTAssertTrue(followUp.activities.isEmpty)
            XCTAssertTrue(followUp.text.localizedCaseInsensitiveContains("kiwix"), followUp.text)
        }
        chat.reset()
        chat.selectedGroup = .kiwix
        chat.draft = "В каком городе и в каком году построили Эйфелеву башню?"
        chat.send()
        while chat.busy {
            if chat.approval != nil { chat.answer(false) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let dates = try XCTUnwrap(chat.items.last)
        print("Offline dates", dates.activities.map(\.detail), dates.references.map(\.title), dates.text.prefix(500))
        XCTAssertNil(dates.problem)
        XCTAssertEqual(dates.activities.first?.name, "Поиск в Kiwix")
        XCTAssertEqual(dates.references.first?.title, "Эйфелева башня")
        XCTAssertTrue(dates.text.localizedCaseInsensitiveContains("Париж"), dates.text)
        XCTAssertTrue(dates.text.contains("1887") && dates.text.contains("1889"), dates.text)
        XCTAssertNil(chat.settings.temperature)
        await chat.engine.unload()
    }
}

extension KiwixTests {
    private func sampleEntry() throws -> KiwixBook {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><totalResults>4</totalResults><startIndex>1</startIndex>
        <entry><title>Пример</title><name>wikipedia_ru_top</name><author><name>Автор</name></author>
        <summary>Тест &amp; данные</summary><language>rus</language><flavour>mini</flavour>
        <updated>2026-10-07T00:00:00Z</updated><tags>_category:wikipedia;_ftindex:yes</tags>
        <link type="application/x-zim" length="1024" href="https://lb.download.kiwix.org/zim/example.zim.meta4"/></entry>
        <entry><title>Другой</title><name>bad</name><link type="application/x-zim" length="1024" href="https://invalid.example/test.zim.meta4"/></entry>
        </feed>
        """
        let page = try KiwixCatalog.parse(Data(xml.utf8))
        XCTAssertEqual(page.next, 3)
        XCTAssertEqual(page.total, 4)
        XCTAssertEqual(page.books.count, 1)
        let book = try XCTUnwrap(page.books.first)
        XCTAssertEqual(book.series, "wikipedia_ru_top|mini")
        XCTAssertEqual(book.summary, "Тест & данные")
        XCTAssertTrue(book.indexed)
        XCTAssertEqual(book.issue, "10.2026")
        return book
    }

    func testCatalogUsesMetalinkDigestAndExactLength() throws {
        let entry = try sampleEntry()
        let xml = """
        <metalink><file name="example.zim"><size>3</size>
        <hash type="sha-256">ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad</hash>
        <pieces><hash>wrong</hash></pieces><url>http://example.org/example.zim</url>
        <url>https://example.org/example.zim</url><url>https://example.org/unrelated.zim</url></file></metalink>
        """
        let download = try KiwixCatalog.parseMetalink(Data(xml.utf8), book: entry)
        XCTAssertEqual(download.mirrors.map(\.absoluteString), ["https://example.org/example.zim", "https://lb.download.kiwix.org/zim/example.zim"])
        XCTAssertEqual(download.size, 3)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        try KiwixStore.checkFile(url, against: download)
        try Data("def".utf8).write(to: url)
        XCTAssertThrowsError(try KiwixStore.checkFile(url, against: download))
        XCTAssertThrowsError(try KiwixCatalog.parseMetalink(Data(xml.replacingOccurrences(of: "example.zim", with: "x.zim").utf8), book: entry))
    }

    @MainActor func testPausedDownloadRestoresOpaqueTokenAndProgress() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let book = try sampleEntry()
        let token = Data([0, 1, 2, 255])
        let pending = PendingKiwixTransfer(id: UUID(), download: sampleDownload(book),
                                           phase: "paused", resumeData: token, received: 384)
        try defaults.set(JSONEncoder().encode(pending), forKey: "kiwix.transfer")

        let store = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertTrue(store.canContinue)
        XCTAssertTrue(store.canResume)
        XCTAssertTrue(store.canCancel)
        XCTAssertFalse(store.canPause)
        XCTAssertEqual(store.currentTitle, book.label)
        XCTAssertEqual(store.progress, 0.375)
        XCTAssertNil(store.transferNote)
        let encoded = try XCTUnwrap(defaults.data(forKey: "kiwix.transfer"))
        XCTAssertEqual(try JSONDecoder().decode(PendingKiwixTransfer.self, from: encoded).resumeData, token)
    }

    @MainActor func testInterruptedDownloadCanBeDiscardedAfterLaunch() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Установлен", size: 3, indexed: false, enabled: true)
        let installed = folder.appendingPathComponent(archive.id.uuidString + ".zim")
        let abandoned = folder.appendingPathComponent(UUID().uuidString + ".part")
        let otherFile = folder.appendingPathComponent("source.part")
        for file in [installed, abandoned, otherFile] { try Data([1, 2, 3]).write(to: file) }
        try defaults.set(JSONEncoder().encode([archive]), forKey: "kiwix.archives")
        let pending = PendingKiwixTransfer(id: UUID(), download: sampleDownload(try sampleEntry()))
        try defaults.set(JSONEncoder().encode(pending), forKey: "kiwix.transfer")

        let store = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertTrue(store.canContinue)
        XCTAssertFalse(store.canResume)
        XCTAssertEqual(store.transferNote, "Докачка недоступна. Архив загрузится заново.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        store.cancel(ifCurrent: UUID())
        XCTAssertTrue(store.canContinue)
        store.cancel(ifCurrent: pending.id)
        XCTAssertFalse(store.busy)
        XCTAssertNil(defaults.data(forKey: "kiwix.transfer"))
        XCTAssertEqual(KiwixStore(directory: folder, defaults: defaults).archives.map(\.id), [archive.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherFile.path))
    }

    @MainActor func testRecoveredStagedDownloadIsVerifiedBeforeUse() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pending = PendingKiwixTransfer(id: UUID(), download: sampleDownload(try sampleEntry()), phase: "paused")
        try defaults.set(JSONEncoder().encode(pending), forKey: "kiwix.transfer")
        let stage = folder.appendingPathComponent(pending.id.uuidString + ".part")
        try Data(repeating: 0, count: 1024).write(to: stage)

        let store = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertTrue(store.busy)
        XCTAssertFalse(store.canContinue)
        XCTAssertEqual(store.status, "Проверяю SHA-256…")
        for _ in 0..<100 where store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.error, "Контрольная сумма ZIM не совпала. Обновите каталог и повторите загрузку.")
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    @MainActor func testCancelImportLeavesSourceAndNoPartialCopy() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("source.zim")
        let payload = Data(repeating: 10, count: 2 * 1024 * 1024)
        try payload.write(to: source)

        let store = KiwixStore(directory: folder, defaults: defaults)
        store.importArchive(source)
        store.cancel()
        for _ in 0..<100 where store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.error)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["source.zim"])
        XCTAssertEqual(try Data(contentsOf: source), payload)
    }

    private struct PendingKiwixTransfer: Codable {
        let id: UUID
        let download: KiwixDownload
        var mirror = 0
        var phase: String?
        var resumeData: Data?
        var received: Int64?
    }

    private func sampleDownload(_ book: KiwixBook) -> KiwixDownload {
        KiwixDownload(book: book, size: 1024, digest: String(repeating: "a", count: 64),
                      mirrors: [book.metalink.deletingPathExtension()])
    }

    @MainActor func testImportSearchDisableAndRemoveCopy() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let store = KiwixStore(directory: folder, defaults: defaults)
        let hub = ToolHub(defaults: defaults, kiwix: store)
        XCTAssertFalse(hub.specs().contains(where: ToolGroup.kiwix.includes))
        let invalid = folder.appendingPathComponent("broken.zim")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: invalid)
        store.importArchive(invalid)
        while store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(store.error)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: invalid.path))
        guard let known = KiwixStore.shared.archives.first(where: { $0.enabled && $0.book?.name == "wikipedia_ru_top" }) else {
            throw XCTSkip("Установите подборку Википедии для проверки ручного импорта.")
        }
        let source = URL.applicationSupportDirectory.appending(path: "Kiwix/\(known.id.uuidString).zim")
        store.error = nil
        store.importArchive(source)
        while store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(store.error)
        let copy = try XCTUnwrap(store.archives.first)
        XCTAssertTrue(hub.specs().contains(where: ToolGroup.kiwix.includes))
        let reply = try await hub.execute(.init(name: "kiwix_search", arguments: ["query": "Байкал"]))
        XCTAssertTrue(reply.contains("Байкал"))
        for query in ["озе Байкаль", "lake Байкял"] {
            let corrected = try await store.search(query)
            XCTAssertEqual(corrected.results.map(\.title), ["Байкал"])
            XCTAssertTrue(corrected.results.first?.text.contains("1642") == true)
            XCTAssertTrue(corrected.results.first?.text.contains("Восточной Сибири") == true)
        }
        let recovered = try await store.search("озе Байк", question: "Где находится озеро Байкал?")
        XCTAssertEqual(recovered.results.map(\.title), ["Байкал"])
        let unrelated = try await store.search("нннзыыы", question: "Где находится озеро Байкал?")
        XCTAssertTrue(unrelated.results.isEmpty)
        let translatedReply = try await hub.execute(
            .init(name: "kiwix_search", arguments: ["query": "Eiffel Tower built city year"]),
            kiwixQuestion: "В каком городе и в каком году построили Эйфелеву башню?"
        )
        let translated = try JSONDecoder().decode(KiwixResults.self, from: Data(translatedReply.utf8))
        XCTAssertEqual(translated.results.map(\.title), ["Эйфелева башня"])
        XCTAssertTrue(translated.results.first?.text.contains("в центре Парижа") == true)
        XCTAssertTrue(translated.results.first?.text.contains("1887 — 1889") == true)
        let explicit = try await store.search("Eiffel", question: "Что такое язык программирования Eiffel?")
        XCTAssertEqual(explicit.results.first?.title, "Eiffel")
        store.setEnabled(false, for: copy.id)
        XCTAssertFalse(hub.specs().contains(where: ToolGroup.kiwix.includes))
        let reopened = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertEqual(reopened.enabledCount, 0)
        reopened.remove(copy)
        XCTAssertTrue(reopened.archives.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}
