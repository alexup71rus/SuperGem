import WebKit
import XCTest
@testable import SuperGem

final class ArtifactTests: XCTestCase {
    @MainActor func testOpenCardsWithoutModelOrArgumentsLeavesChatUntouched() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let hub = ToolHub(defaults: store)
        hub.kiwixEnabled = false
        let chat = ChatSession(catalog: ModelCatalog(defaults: store), skills: library, hub: hub, defaults: store)
        chat.toolsEnabled = false
        chat.draft = "Сохранить черновик"
        let local = ["astronomy", "beacons", "chart", "converter", "diagram", "expenses", "game",
                     "loom", "qr", "quiz", "randomizer", "recipes", "trip"]
        for id in local {
            XCTAssertTrue(library.canOpenCard(id), id)
            let card = try await chat.openCard(id)
            XCTAssertTrue(card.qr != nil || !card.html.isEmpty, id)
        }
        XCTAssertFalse(library.canOpenCard("weather"))
        library.setEnabled(false, for: "recipes")
        XCTAssertFalse(library.canOpenCard("recipes"))
        do {
            _ = try await chat.openCard("recipes")
            XCTFail("Disabled skill was opened")
        } catch is SuperGemError {}
        XCTAssertEqual(chat.draft, "Сохранить черновик")
        XCTAssertFalse(chat.toolsEnabled)
        XCTAssertTrue(chat.items.isEmpty)
        XCTAssertNil(chat.selectedSkill)
        XCTAssertFalse(chat.busy)
    }

    @MainActor func testDiscoveryAndRendering() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        XCTAssertEqual(library.errors, [])
        XCTAssertEqual(library.specs().map(\.name), ["activate_skill", "list_skills"])
        let first = library.catalog([:])
        XCTAssertFalse(first.contains("page=2"))
        for info in library.enabledSkills {
            XCTAssertTrue(first.contains(info.title), info.title)
        }
        let query = ["query": "кубики"]
        let result = library.catalog(query)
        XCTAssertTrue(result.contains("Рандомайзер"))
        XCTAssertFalse(result.contains("Астрономия"))
        for id in ["astronomy", "converter", "diagram", "expenses", "qr", "quiz", "randomizer", "recipes", "trip"] {
            let skill = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": id]))
            XCTAssertFalse(skill.instant)
            XCTAssertEqual(skill.tool?.name, "render_" + id)
            let artifact = try skill.render([:])
            let copy = try JSONDecoder().decode(Artifact.self, from: JSONEncoder().encode(artifact))
            if id == "qr" {
                XCTAssertTrue(copy.html.isEmpty)
                XCTAssertEqual(copy.qr?.kind, .url)
                XCTAssertThrowsError(try skill.render(["kind": "wifi", "password": "no"]))
            } else {
                XCTAssertTrue(copy.html.contains("connect-src 'none'"))
                XCTAssertNil(copy.qr)
            }
            if id == "randomizer" {
                XCTAssertNil(try skill.render(["count": 3]).initialResult)
                XCTAssertNil(try skill.render(["mode": "teams", "count": 3, "sides": 8]).initialResult)
                let dice = try skill.render(["count": 3, "sides": 8])
                let html = dice.html.components(separatedBy: "application/octet-stream\">")
                let base64 = try XCTUnwrap(html.last?.components(separatedBy: "</script>").first)
                let bytes = try XCTUnwrap(Data(base64Encoded: base64))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let roll = try XCTUnwrap(payload["initialRoll"] as? [Int])
                XCTAssertEqual(payload["mode"] as? String, "dice")
                XCTAssertEqual(roll.count, 3)
                XCTAssertTrue(roll.allSatisfy { (1...8).contains($0) })
                XCTAssertTrue(dice.initialResult?.contains("Сумма: " + String(roll.reduce(0, +))) == true)
                XCTAssertThrowsError(try skill.render(["mode": "dice", "count": 13]))
                XCTAssertThrowsError(try skill.render(["mode": "dice", "initialRoll": [6]]))
            }
            if id == "quiz" {
                XCTAssertThrowsError(try skill.render(["kiwixQuestions": []]))
            }
        }
        library.setEnabled(false, for: "randomizer")
        XCTAssertFalse(library.catalog(query).contains("Рандомайзер"))
        XCTAssertFalse(library.specs()[0].summary.contains("Рандомайзер"))
        XCTAssertThrowsError(try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "Рандомайзер"])))
    }

    @MainActor func testLargeCatalogKeepsDescriptionsOutOfInitialTools() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, bundledDirectory: nil, defaults: store)
        for index in 1...25 {
            _ = try library.save(SkillDraft(title: "Помощник номер \(index)", summary: "Раздел\(100 + index)",
                                            instructions: "Внутренние инструкции номер \(index)"))
        }
        let specs = library.specs()
        XCTAssertEqual(specs.count, 2)
        XCTAssertLessThan(specs[0].summary.count, 245)
        XCTAssertFalse(specs[0].summary.contains("Раздел"))
        XCTAssertFalse(specs[0].summary.contains("инструкции"))
        XCTAssertTrue(library.catalog([:]).contains("page=2"))
        XCTAssertFalse(library.catalog(["page": 2]).contains("page=3"))
        let match = try XCTUnwrap(library.skills.first { !specs[0].summary.contains($0.title) })
        let listing = library.catalog(["query": match.summary])
        XCTAssertTrue(listing.contains(match.title))
        XCTAssertFalse(listing.contains("Внутренние инструкции"))
        let call = ToolCall(name: "activate_skill", arguments: ["name": match.title])
        XCTAssertEqual(try library.activate(call).id, match.id)
        library.setEnabled(false, for: match.id)
        XCTAssertThrowsError(try library.activate(call))
        XCTAssertFalse(library.catalog(["query": match.summary]).contains(match.summary))
    }

    @MainActor func testDiceFacesAndTotalUseOriginalRollAcrossResizing() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let skill = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "randomizer"]))
        for sides in [6, 8, 20, 1000] {
            let card = try skill.render(["mode": "dice", "count": 12, "sides": sides])
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            web.loadHTMLString(card.html, baseURL: nil)
            for _ in 0..<150 {
                try await Task.sleep(for: .milliseconds(40))
                if !web.isLoading, try await web.evaluateJavaScript("document.querySelectorAll('.die').length") as? Int == 12 { break }
            }
            let query = sides == 6 ? "[...document.querySelectorAll('.pips')].map(e => e.childElementCount)"
                                   : "[...document.querySelectorAll('.die-number')].map(e => Number(e.textContent))"
            let faces = try await web.evaluateJavaScript(query) as? [Int]
            let values = try XCTUnwrap(faces)
            XCTAssertEqual(values.count, 12)
            XCTAssertTrue(values.allSatisfy { (1...sides).contains($0) })
            XCTAssertTrue(card.initialResult?.contains(values.map(String.init).joined(separator: ", ")) == true)
            let total = try await web.evaluateJavaScript("Number(document.querySelector('#result').textContent)") as? Int
            XCTAssertEqual(total, values.reduce(0, +))
            web.frame.size = CGSize(width: 390, height: 700)
            let resized = try await web.evaluateJavaScript(query) as? [Int]
            XCTAssertEqual(values, resized)
        }
    }

    @MainActor func testRecipeCardServingsAndPantry() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let recipes = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "recipes"]))
        XCTAssertThrowsError(try recipes.render(["servings": 13]))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 340, height: 640), configuration: config)

        func open(_ arguments: [String: Any]) async throws {
            let card = try recipes.render(arguments)
            web.loadHTMLString(card.html, baseURL: nil)
            for _ in 0..<150 {
                try await Task.sleep(for: .milliseconds(40))
                if !web.isLoading, try await web.evaluateJavaScript("document.getElementById('results')?.children.length > 0") as? Bool == true { return }
            }
            XCTFail("Recipe card failed to load")
        }

        try await open([:])
        let grouped = try await web.evaluateJavaScript("""
        (() => {
          const names = () => [...document.querySelectorAll('#results strong')].map(e => e.textContent);
          const family = [...document.querySelectorAll('#results button')].find(row => row.querySelector('strong').textContent === 'Гречка');
          const collapsed = !names().includes('Гречка с котлетами') && family.textContent.includes('5 вариантов');
          family.click();
          const options = document.querySelectorAll('#variants button').length;
          document.getElementById('back').click();
          const search = document.getElementById('ingredients');
          search.value = 'гречка с котлетой';
          search.dispatchEvent(new Event('input'));
          return [collapsed, options, names()[0]].map(String);
        })()
        """)
        XCTAssertEqual(grouped as? [String], ["true", "5", "Гречка с котлетами"])

        try await open(["dish": "как сварить гречку"])
        let state = try await web.evaluateJavaScript("""
        (() => {
          const text = id => document.getElementById(id).textContent;
          const grams = () => document.querySelector('#shopping .amount').textContent;
          const macros = text('macros');
          const start = [text('name'), text('servings'), grams()];
          document.getElementById('minus').click();
          const minimum = [text('servings'), grams(), document.getElementById('minus').disabled];
          for (let i=0; i<12; i++) document.getElementById('plus').click();
          return [...start, ...minimum, text('servings'), grams(), document.getElementById('plus').disabled,
                  text('macros') === macros, document.getElementById('detail').hidden].map(String);
        })()
        """)
        XCTAssertEqual(state as? [String], ["Гречка", "2", "140 г", "1", "70 г", "true", "12", "840 г", "true", "true", "false"])
        try await open(["ingredients": "курица, рис", "servings": 4])
        let first = try await web.evaluateJavaScript("""
        (() => {
          document.querySelector('#results .result').click();
          return ['name','servings'].map(id => document.getElementById(id).textContent);
        })()
        """)
        XCTAssertEqual(first as? [String], ["Рис с курицей и овощами", "4"])
        let variant = try await web.evaluateJavaScript("""
        (() => {
          const text = id => document.getElementById(id).textContent;
          const beforeSteps = text('steps');
          const beforeMacros = text('macros');
          const option = [...document.querySelectorAll('#variants button')].find(button => button.textContent === 'С яйцом');
          option.click();
          const pantryMatch = [...document.querySelectorAll('#shopping li')].find(entry => entry.textContent.startsWith('Рис, сухой'));
          const pantryMissing = [...document.querySelectorAll('#shopping li')].find(entry => entry.textContent.startsWith('Яйца'));
          return [text('name'), text('servings'), pantryMatch.querySelector('.amount').textContent,
                  Boolean(pantryMatch.querySelector('.availability')), Boolean(pantryMissing.querySelector('.availability')),
                  beforeSteps !== text('steps'), beforeMacros !== text('macros'),
                  option.getAttribute('aria-pressed')].map(String);
        })()
        """)
        XCTAssertEqual(variant as? [String], ["Жареный рис с яйцом и горошком", "4", "260 г", "false", "true", "true", "true", "true"])

        try await open(["dish": "гречка с котлетой", "servings": 3])
        let direct = try await web.evaluateJavaScript("""
        [document.getElementById('name').textContent, document.getElementById('servings').textContent,
         document.querySelector('#variants [aria-pressed=true]').textContent]
        """)
        XCTAssertEqual(direct as? [String], ["Гречка с котлетами", "3", "С котлетами"])
    }

    func testQRRoundTrip() throws {
        let wifi = QRCodec.wifi(name: "Cafe;2", password: "p,a:ss", open: false)
        XCTAssertEqual(wifi, #"WIFI:T:WPA;S:Cafe\;2;P:p\,a\:ss;H:false;;"#)
        XCTAssertFalse(QRCodec.wifi(name: "Guest", password: "discard", open: true).contains("discard"))
        let contact = QRCodec.contact(name: "Анна", phone: "+123456", email: "anna@example.org")
        for value in [wifi, contact, "https://example.org/", "Привет, мир!"] {
            let data = try XCTUnwrap(QRCodec.image(value)?.pngData())
            XCTAssertEqual(try QRCodec.read(data), [value])
        }
        XCTAssertNil(QRCodec.image(String(repeating: "а", count: 1001)))
    }

    func testLocalQRPhotoExcludedFromModelHistory() throws {
        let image = Attachment(name: "qr.jpg", text: "private", jpeg: Data([1]))
        let file = Attachment(name: "other.txt", text: "public")
        let item = ChatItem(user: true, attachments: [image, file], localQR: true)
        let copy = try JSONDecoder().decode(ChatItem.self, from: JSONEncoder().encode(item))
        for vision in [false, true] {
            let turn = copy.turn(vision: vision)
            XCTAssertTrue(turn.images.isEmpty)
            XCTAssertFalse(turn.text.contains("private"))
            XCTAssertTrue(turn.text.contains("public"))
        }
    }

    func testQuizQuotesAndProvenance() throws {
        let article = QuizDeck.Article(title: "Дельфин", text: "Дельфи́н — морское млекопитающее. Описание впервые напечатано в 1927 году.", archive: "Пример")
        let deck = QuizDeck.make(articles: [article, article], alternatives: ["Слон", "Олень", "Олень", "Тигр"])
        XCTAssertEqual(deck.questions.count, 2)
        for question in deck.questions {
            XCTAssertEqual(question.source, "Дельфин · Пример")
            XCTAssertEqual(Set(question.options).count, 4)
            let answer = question.options[question.correctIndex]
            XCTAssertTrue(question.explanation.localizedStandardContains(answer))
            XCTAssertFalse(question.question.localizedStandardContains(answer))
        }
        XCTAssertNotNil(QuizDeck.make(articles: []).notice)
    }

    @MainActor func testQuizFromInstalledWikipedia() async throws {
        let store = KiwixStore.shared
        guard store.archives.contains(where: { $0.enabled && $0.book?.language.hasPrefix("ru") == true }) else {
            throw XCTSkip("Требуется установленная русская энциклопедия.")
        }
        let random = try await store.quiz(topic: "")
        XCTAssertGreaterThanOrEqual(random.questions.count, 2, random.notice ?? "")
        let deck = try await store.quiz(topic: "Байкал, Ладожское озеро, Каспийское море")
        XCTAssertTrue(deck.questions.contains { $0.source.contains("Байкал") }, deck.notice ?? "")
        XCTAssertTrue(deck.questions.allSatisfy { $0.options.indices.contains($0.correctIndex) && !$0.source.isEmpty })
    }
}
