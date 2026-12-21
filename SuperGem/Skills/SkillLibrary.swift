import Foundation
#if !SUPERGEM_STUDIO
import Combine
import CoreFoundation
import CryptoKit
#endif

extension ToolSpec {
    static func object(_ name: String, _ summary: String, _ required: [String] = [],
                       optional: [String] = [], typed: [String: String] = [:],
                       needsMessageTimes: Bool = false) -> ToolSpec {
        let properties = Dictionary(uniqueKeysWithValues: (required + optional).map { ($0, ["type": typed[$0] ?? "string"]) })
        return ToolSpec(name: name, summary: summary, schema: [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false
        ], needsMessageTimes: needsMessageTimes)
    }
}

enum SkillCatalogSpecs {
    static let listingName = "list_skills"

    static func activation(names: [String]) -> ToolSpec {
        // Keep descriptions and arbitrary user collections out of this short index.
        var index = ""
        for name in names {
            guard index.count + name.count + 2 <= 156 else { continue }
            index += (index.isEmpty ? "" : ", ") + name
        }
        let hint = index.isEmpty ? "" : " " + index + "."
        return .object(ToolSpec.activationName,
            "Подключить навык или карточку по имени.\(hint) Все навыки через list_skills.", ["name"])
    }

    static let listing = ToolSpec(
        name: listingName,
        summary: "Список навыков с описаниями. Без query — весь каталог по страницам. Для запуска используй activate_skill.",
        schema: ["type": "object", "additionalProperties": false, "properties": [
            "query": ["type": "string", "maxLength": 120] as [String: Any],
            "page": ["type": "integer", "minimum": 1, "maximum": 100000] as [String: Any]
        ]]
    )

    static let creation = ToolSpec.object("create_skill",
        "Создать черновик нового многоразового навыка только по прямой просьбе создать навык.",
        ["title", "instructions"])

    static func card(name: String, description: String, schema: [String: Any], instant: Bool) -> ToolSpec {
        let acceptsEmpty = !instant && (try? SkillSchema.validate([String: Any](), against: schema)) != nil
        let suffix = acceptsEmpty ? ". Можно открыть без аргументов." : ""
        return ToolSpec(name: name, summary: description + suffix, schema: schema)
    }
}

#if !SUPERGEM_STUDIO
struct Artifact: Identifiable, Codable {
    private(set) var id = UUID()
    let title: String
    let height: Double
    let html: String
    var qr: QRSeed?
    var initialResult: String?
}

struct QRSeed: Codable {
    enum Kind: String, Codable, CaseIterable { case url, text, wifi, contact, scan }
    let kind: Kind
    let value: String
}

struct SkillInfo: Identifiable {
    let id: String
    let title: String
    let summary: String
    let servers: [SkillServer]
    let artifactTool: String?
    let instant: Bool
    let isAuthored: Bool
    let cardSkillID: String?
    var tools: [SkillTool] = []
    var uses: [String] = []
    var example: SkillExample? = nil
}

struct ActiveSkill {
    let id: String
    let instructions: String
    let isAuthored: Bool
    let source: ToolGroup?
    let servers: [SkillServer]
    let tool: ToolSpec?
    let instant: Bool
    let cardSkillID: String?
    var tools: [SkillTool] = []
    var uses: [String] = []
    fileprivate let checkRenderAvailability: @MainActor () throws -> Void
    fileprivate let title: String
    fileprivate let cardTitle: String?
    fileprivate let template: String?
    fileprivate let height: Double

    var renderer: ToolSpec? {
        tools.contains(where: { $0.render == "self" }) ? nil : tool
    }

    // Keep multi-tool procedures and authored workflows in the system turn.
    // For a standalone card the instructions describe just one function.
    var scopesInstructionsToRenderer: Bool {
        !isAuthored && !instant && servers.isEmpty && tools.isEmpty && uses.isEmpty && renderer != nil &&
            instructions.utf8.count <= 2048
    }

    @MainActor
    func render(_ arguments: [String: Any], quiz: QuizDeck? = nil) throws -> Artifact {
        try checkRenderAvailability()
        guard let tool else {
            throw SuperGemError("У навыка «\(title)» нет карточки.")
        }
        try SkillSchema.validate(arguments, against: tool.schema)
        let rendererID = cardSkillID ?? id
        if rendererID == "qr", tool.name == "render_qr", template == nil {
            let seed = QRSeed(kind: QRSeed.Kind(rawValue: arguments["kind"] as? String ?? "") ?? .url,
                              value: arguments["value"] as? String ?? "")
            return Artifact(title: title, height: height, html: "", qr: seed)
        }
        guard let template else { throw SuperGemError("Шаблон карточки недоступен.") }
        guard JSONSerialization.isValidJSONObject(arguments) else {
            throw SuperGemError("Данные карточки должны быть в формате JSON.")
        }
        var payload = arguments
        var initialResult: String?
        if rendererID == "randomizer", tool.name == "render_randomizer",
           arguments["mode"] as? String == "dice" || (arguments["mode"] == nil && arguments["sides"] != nil) {
            // Only dice have sides. A count alone is also valid for draws and teams.
            payload["mode"] = "dice"
            let count = arguments["count"] as? Int ?? 2
            let sides = arguments["sides"] as? Int ?? 6
            guard (1...12).contains(count), (2...1000).contains(sides) else {
                throw SuperGemError("Допустимо от 1 до 12 кубиков с числом граней от 2 до 1000.")
            }
            // The original throw is reproducible when the chat is reopened.
            // Further throws happen locally in the card.
            let roll = (0..<count).map { _ in Int.random(in: 1...sides) }
            payload["initialRoll"] = roll
            initialResult = "Первый бросок: " + roll.map(String.init).joined(separator: ", ") +
                ". Сумма: " + String(roll.reduce(0, +)) + ". Повторный бросок доступен в карточке."
        }
        if rendererID == "quiz", tool.name == "render_quiz" {
            // Only archive excerpts read on this device can supply Kiwix attribution.
            payload["kiwixQuestions"] = quiz?.questions.map(\.payload) ?? []
            payload["kiwixNotice"] = quiz?.notice
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard data.count <= 256 * 1024 else {
            throw SuperGemError("Слишком много данных для карточки.")
        }

        // Base64 keeps untrusted JSON out of HTML parsing and JavaScript syntax.
        let html = """
        <!doctype html>
        <html lang="ru"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        </head><body>
        <script id="artifact-data" type="application/octet-stream">\(data.base64EncodedString())</script>
        <script>
        Object.defineProperty(window, 'artifactData', { value: JSON.parse(
          new TextDecoder().decode(Uint8Array.from(atob(document.getElementById('artifact-data').textContent), c => c.charCodeAt(0)))
        ) });
        </script>
        \(template)
        </body></html>
        """
        return Artifact(title: cardTitle ?? title, height: height, html: html, initialResult: initialResult)
    }
}

@MainActor
final class SkillLibrary: ObservableObject {
    nonisolated static let activationName = ToolSpec.activationName
    nonisolated static let listingName = SkillCatalogSpecs.listingName
    private static let disabledKey = "supergem.skills.disabled"
    private static let migratedTogglesKey = "supergem.skills.migratedToolToggles"
    private static let reservedToolNames = Set(
        [activationName, listingName, SkillDraft.creationTool.name, ToolSpec.loaderName] + ToolGroup.allCases.flatMap(\.toolNames)
    )
    private static let authoredPrefix = "custom_"
    private static let authoredFileLimit = 1024 * 1024

    @Published private(set) var disabledSkillIDs: Set<String>
    @Published private(set) var skills: [SkillInfo] = []
    @Published private(set) var errors: [String] = []
    let directory: URL

    private let bundledDirectory: URL?
    private let defaults: UserDefaults
    private var entries: [String: Entry] = [:]
    private var titleIDs: [String: String] = [:]
    private let files = FileManager.default

    init(
        directory: URL = URL.documentsDirectory.appending(path: "Skills", directoryHint: .isDirectory),
        bundledDirectory: URL? = Bundle.main.url(forResource: "Bundled", withExtension: nil),
        defaults: UserDefaults = .standard
    ) {
        self.directory = directory
        self.bundledDirectory = bundledDirectory
        self.defaults = defaults
        self.disabledSkillIDs = Self.loadDisabledIDs(from: defaults)
        reload()
    }

    var enabledSkills: [SkillInfo] { skills.filter { !disabledSkillIDs.contains($0.id) } }

    var reusableCards: [SkillInfo] {
        skills.compactMap { reusableCard($0.id)?.info }
    }

    private func reusableCard(_ id: String) -> Entry? {
        guard let entry = entries[id], case .folder = entry.source,
              entry.tool != nil, entry.templateFile != nil, !entry.info.instant,
              entry.info.servers.isEmpty, entry.info.tools.isEmpty, entry.info.uses.isEmpty else { return nil }
        return entry
    }

    func isEnabled(_ id: String) -> Bool {
        entries[id] != nil && !disabledSkillIDs.contains(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        guard entries[id] != nil, isEnabled(id) != enabled else { return }
        var updated = disabledSkillIDs
        if enabled {
            updated.remove(id)
        } else {
            updated.insert(id)
        }
        storeDisabledIDs(updated)
    }

    private func storeDisabledIDs(_ ids: Set<String>) {
        defaults.set(ids.sorted(), forKey: Self.disabledKey)
        disabledSkillIDs = ids
    }

    private static func loadDisabledIDs(from defaults: UserDefaults) -> Set<String> {
        var ids = Set(defaults.stringArray(forKey: disabledKey) ?? [])
        guard !defaults.bool(forKey: migratedTogglesKey) else { return ids }
        for (key, id) in [("tools.weather", "weather"), ("tools.currency", "currency"),
                          ("tools.reminders.enabled", "reminders")] {
            if defaults.object(forKey: key) as? Bool == false { ids.insert(id) }
        }
        defaults.set(ids.sorted(), forKey: disabledKey)
        defaults.set(true, forKey: migratedTogglesKey)
        return ids
    }

    func draft(for id: String) throws -> SkillDraft {
        let file = try authoredFile(for: id)
        let record = try readAuthoredSkill(at: file)
        return record.draft(id: id)
    }

    @discardableResult
    func save(_ draft: SkillDraft) throws -> String {
        if let message = draft.validationMessage { throw SuperGemError(message) }
        _ = try SkillTool.parseUses(draft.uses)
        let id: String
        let file: URL
        if let existingID = draft.skillID {
            id = existingID
            file = try authoredFile(for: id)
            let existing = try readAuthoredSkill(at: file)
            guard existing.revision == draft.revision else { throw Self.staleDraft }
        } else {
            let folder = try authoredDirectory(create: true)
            var candidate: String
            repeat {
                candidate = Self.authoredPrefix + UUID().uuidString.lowercased()
            } while entries[candidate] != nil
            id = candidate
            file = folder.appending(path: id + ".json", directoryHint: .notDirectory)
        }

        let data = try JSONEncoder().encode(AuthoredSkill(
            revision: UUID(),
            title: SkillDraft.clean(draft.title), summary: SkillDraft.clean(draft.summary),
            instructions: SkillDraft.clean(draft.instructions), cardSkillID: draft.cardSkillID,
            source: draft.source?.rawValue, uses: draft.uses.isEmpty ? nil : draft.uses
        ))
        guard data.count <= Self.authoredFileLimit else { throw SuperGemError("Черновик слишком большой.") }
        if draft.skillID == nil {
            let staging = file.deletingLastPathComponent().appending(path: "." + UUID().uuidString)
            defer { try? files.removeItem(at: staging) }
            try data.write(to: staging, options: .withoutOverwriting)
            try files.moveItem(at: staging, to: file)
        } else {
            try data.write(to: file, options: .atomic)
        }
        reload()
        return id
    }

    func delete(_ draft: SkillDraft) throws {
        guard let id = draft.skillID else { throw SuperGemError("Навык ещё не сохранён.") }
        let file = try authoredFile(for: id)
        let existing = try readAuthoredSkill(at: file)
        guard existing.revision == draft.revision else { throw Self.staleDraft }
        try files.removeItem(at: file)
        reload()
        if disabledSkillIDs.contains(id) { storeDisabledIDs(disabledSkillIDs.subtracting([id])) }
    }

    func reload() {
        var next: [String: Entry] = [:]
        var problems: [String] = []
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            try seedBundledSkills(errors: &problems)
            let folders = try files.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
            var tools: Set<String> = []
            for folder in folders {
                do {
                    let attributes = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard attributes.isDirectory == true || attributes.isSymbolicLink == true else { continue }
                    guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
                        throw SuperGemError("Папка навыка должна находиться внутри Skills.")
                    }
                    let entry = try readEntry(folder)
                    // Registry ownership is checked at runtime. A folder that merely
                    // names a native tool cannot reserve it against other folders.
                    let names = entry.info.tools.filter { !$0.native }.map(\.name) + [entry.tool?.name].compactMap { $0 }
                    for name in names where tools.contains(name) {
                        throw SuperGemError("Название инструмента «\(name)» уже занято.")
                    }
                    tools.formUnion(names)
                    next[entry.info.id] = entry
                } catch {
                    problems.append("\(folder.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            loadAuthoredSkills(into: &next, errors: &problems)
        } catch {
            problems.append(error.localizedDescription)
        }
        entries = next
        let titles = Dictionary(grouping: next.values, by: { $0.info.title })
        titleIDs = titles.compactMapValues { $0.count == 1 ? $0.first?.info.id : nil }
        skills = next.values.map(\.info).sorted { $0.id < $1.id }
        errors = problems
    }

    // Expose the same names that users see. Keep IDs for collisions so a
    // custom title cannot shadow another skill or be mistaken for its ID.
    private func invocationName(_ info: SkillInfo) -> String {
        if entries[info.title] != nil || titleIDs[info.title] != info.id || info.title.count > 72 {
            return info.id
        }
        return info.title
    }

    // Only IDs shipped in the app may be used to rebuild Studio's built-in catalog.
    // User-authored titles and instructions stay on the device.
    private lazy var bundledIDs: Set<String> = {
        guard let bundledDirectory else { return [] }
        return Set((try? files.contentsOfDirectory(atPath: bundledDirectory.path)) ?? [])
    }()

    func bundledIDs(in ids: [String]) -> [String] { ids.filter(bundledIDs.contains) }

    func specs(excluding ignored: Set<String> = []) -> [ToolSpec] {
        let skills = enabledSkills.filter { !ignored.contains($0.id) }
        guard !skills.isEmpty else { return [] }
        return [SkillCatalogSpecs.activation(names: skills.map(invocationName)), SkillCatalogSpecs.listing]
    }

    func catalog(_ arguments: [String: Any], excluding ignored: Set<String> = []) -> String {
        let query = (arguments["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let page = max(1, min(100000, arguments["page"] as? Int ?? 1))
        let available = enabledSkills.filter { !ignored.contains($0.id) }
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var matches = available.filter { info in
            let text = info.title + " " + info.summary + " " + info.id
            return words.isEmpty || words.contains(where: text.localizedStandardContains)
        }
        // An inflected search word can miss a good skill. The model can still
        // select from the short page of available titles.
        if matches.isEmpty { matches = available }
        let pageSize = 16
        let entries = matches.dropFirst((page - 1) * pageSize).prefix(pageSize)
        guard !entries.isEmpty else { return "На этой странице нет навыков." }
        var lines = entries.map { info -> String in
            let name = invocationName(info)
            let label = name == info.title ? name : name + " («" + String(info.title.prefix(72)) + "»)"
            return label + " — " + String(info.summary.prefix(72))
        }
        if page * pageSize < matches.count {
            lines.append("Показана только часть каталога. Далее list_skills, page=\(page + 1).")
        }
        lines.append("Подключи нужный навык через activate_skill с его точным именем.")
        return lines.joined(separator: "\n")
    }

    func canOpenCard(_ id: String) -> Bool {
        guard let entry = entries[id], isEnabled(id), !entry.info.isAuthored,
              entry.info.servers.isEmpty, !entry.info.tools.contains(where: { $0.render == "self" }),
              let tool = entry.tool else { return false }
        return (try? SkillSchema.validate([String: Any](), against: tool.schema)) != nil
    }

    func activate(_ call: ToolCall) throws -> ActiveSkill {
        guard call.name == Self.activationName, let name = call.arguments["name"] as? String,
              let entry = entries[name] ?? titleIDs[name].flatMap({ entries[$0] }) else {
            throw SuperGemError("Неизвестный навык. Уточни имя через list_skills.")
        }
        let id = entry.info.id
        guard isEnabled(id) else { throw SuperGemError("Навык «\(entry.info.title)» выключен.") }
        switch entry.source {
        case .folder(let folder):
            // Read at invocation time so ordinary file edits take effect immediately.
            let file = folder.appending(path: "skill.md")
            var instructions = ""
            if files.fileExists(atPath: file.path) {
                instructions = try readText(file, limit: 128 * 1024)
                guard !SkillDraft.clean(instructions).isEmpty else { throw SuperGemError("Инструкции навыка пусты.") }
            } else if entry.info.servers.isEmpty, entry.info.tools.isEmpty, entry.info.uses.isEmpty, entry.tool == nil {
                throw SuperGemError("Инструкции навыка недоступны.")
            }
            let template = try entry.templateFile.map { try readText($0, limit: 512 * 1024) }
            return ActiveSkill(
                id: id, instructions: instructions, isAuthored: false, source: nil, servers: entry.info.servers, tool: entry.tool,
                instant: entry.info.instant, cardSkillID: nil, tools: entry.info.tools, uses: entry.info.uses,
                checkRenderAvailability: renderAvailability(for: entry.info),
                title: entry.info.title, cardTitle: nil, template: template, height: entry.height
            )
        case .authored:
            return try activateAuthored(entry.info)
        }
    }

    func activateTextOnly(_ id: String) throws -> ActiveSkill {
        guard isEnabled(id), let info = entries[id]?.info, info.isAuthored else {
            throw SuperGemError("Навык недоступен.")
        }
        return try activateAuthored(info, cards: false)
    }

    private func activateAuthored(_ info: SkillInfo, cards: Bool = true) throws -> ActiveSkill {
        let draft = try draft(for: info.id)
        var card: Entry?
        var template: String?
        var instructions = draft.instructions
        if let cardID = draft.cardSkillID {
            if cards, isEnabled(cardID), let entry = reusableCard(cardID), let tool = entry.tool, let file = entry.templateFile,
               let html = try? readText(file, limit: 512 * 1024) {
                card = entry
                template = html
                instructions += """


                Карточка «\(entry.info.title)» доступна через \(tool.name). Если она нужна для выполнения инструкций, вызови инструмент и передай только известные значения. После вызова дай запрошенный текстовый результат.
                """
            } else {
                let title = entries[cardID]?.info.title ?? cardID
                instructions += "\n\nКарточка «\(title)» сейчас недоступна. Покажи результат текстом, числовые данные можно оформить таблицей."
            }
        }
        return ActiveSkill(
            id: info.id, instructions: instructions, isAuthored: true, source: draft.source, servers: [], tool: card?.tool,
            instant: false, cardSkillID: card?.info.id, uses: cards ? draft.uses : [],
            checkRenderAvailability: renderAvailability(for: info, card: card?.info),
            title: draft.title, cardTitle: card?.info.title, template: template, height: card?.height ?? 340
        )
    }

    private func renderAvailability(for info: SkillInfo, card: SkillInfo? = nil) -> @MainActor () throws -> Void {
        { [weak self] in
            guard self?.isEnabled(info.id) == true else { throw SuperGemError("Навык «\(info.title)» выключен.") }
            if let card {
                guard let self, self.isEnabled(card.id), self.reusableCard(card.id)?.tool?.name == card.artifactTool else {
                    throw SuperGemError("Карточка «\(card.title)» сейчас недоступна.")
                }
            }
        }
    }

    private func seedBundledSkills(errors: inout [String]) throws {
        guard let bundledDirectory else { return }
        let samples = try files.contentsOfDirectory(
            at: bundledDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )
        for sample in samples {
            guard (try sample.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else { continue }
            let id = sample.lastPathComponent
            let target = directory.appending(path: id)
            let marker = directory.appending(path: ".seeded-\(id)")
            do {
                let seeded = files.fileExists(atPath: marker.path)
                if let attributes = try? target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                   attributes.isDirectory != true || attributes.isSymbolicLink == true { continue }
                if let originals = Self.previousBundleFiles[id], files.fileExists(atPath: target.path) {
                    try updateOriginalFiles(originals, from: sample, at: target)
                }
                if id == "recipes", files.fileExists(atPath: target.path) {
                    // Some installations have the earlier standalone layout revision.
                    try updateOriginalFiles([
                        "card.html": "b11edfdec216c5303c3273e5f20d16956e3f6460291ccdc9a3d9e463ab6e1946"
                    ], from: sample, at: target)
                    // The variants use the same tool schema. Update each
                    // unedited file even if another file was customized.
                    for (filename, priorHash) in Self.previousRecipeFiles {
                        try updateOriginalFiles([filename: priorHash], from: sample, at: target)
                    }
                }
                if !seeded, !files.fileExists(atPath: target.path) {
                    try files.copyItem(at: sample, to: target)
                }
                if id == "weather", files.fileExists(atPath: target.path) {
                    try migrateWeather(from: sample, at: target, seeded: seeded)
                }
                if !seeded { try Data().write(to: marker, options: .atomic) }
            } catch {
                errors.append("\(id) — \(error.localizedDescription)")
            }
        }
    }

    private func migrateWeather(from sample: URL, at target: URL, seeded: Bool) throws {
        let marker = directory.appending(path: ".weather-tools-v1")
        guard !files.fileExists(atPath: marker.path) else { return }
        let bundled = try Data(contentsOf: sample.appending(path: "manifest.json"))
        guard let configured = try JSONSerialization.jsonObject(with: bundled) as? [String: Any],
              let bindings = configured["tools"] as? [[String: Any]],
              bindings.contains(where: { $0["native"] as? String == "weather" }) else { return }

        let manifest = target.appending(path: "manifest.json")
        let current = try readText(manifest, limit: 128 * 1024)
        let currentData = Data(current.utf8)
        let previousHash = "bb4798a9560babe48fb83001a07f563cdf2a41f1953b2a5388fdefbb536bef95"
        let fingerprint = SHA256.hash(data: currentData).map { String(format: "%02x", $0) }.joined()
        if fingerprint == previousHash {
            try bundled.write(to: manifest, options: .atomic)
        } else if seeded,
                  let legacy = try? JSONSerialization.jsonObject(with: currentData) as? [String: Any],
                  legacy["tools"] == nil, let artifact = legacy["artifact"] as? [String: Any],
                  artifact["tool"] as? String == "render_weather",
                  let close = current.lastIndex(of: "}"),
                  let last = current[..<close].lastIndex(where: { !$0.isWhitespace }) {
            // Keep the locally edited manifest bytes and add only the binding.
            let metadata = try JSONSerialization.data(withJSONObject: bindings, options: .sortedKeys)
            let updated = String(current[...last]) + ",\n  \"tools\": " + String(decoding: metadata, as: UTF8.self)
                + current[current.index(after: last)...]
            try updated.write(to: manifest, atomically: true, encoding: .utf8)
        }
        try Data().write(to: marker, options: .atomic)
    }

    // SHA-256 of shipped files eligible for an upgrade in Documents/Skills.
    // Files in each group were shipped as a coordinated revision.
    private static let previousBundleFiles = [
        SkillDraft.chartID: [
            "card.html": "84b09ff7ea18898a0746c0c595ca2d2c333d6ee61c4ed4ee67f9a3f9738b47c6",
            "manifest.json": "dc3f4fa729b21919dd49db8ab804b584cf75543e6266ff55cee7cf8ccbe3a1d5",
            "skill.md": "82744a71f07c93a1bf3042fd3955747259daa1b4b945da907243228cecaa98bc"
        ],
        "randomizer": [
            "card.html": "1cef093385915e500884a658a8277494c3e45b4e01a08dedc418ecececaacac8"
        ],
        "recipes": [
            "card.html": "aee33bcd4077615ceff295049a67aa9259bee3d7b6ed60ff3a6bd32e0aa2381c",
            "manifest.json": "025b0453d23c243b3976f8dd6755a10e45a49608db943bc1478916e0b411023d",
            "skill.md": "33a800c73de9ab02febe76ecf285aa3c9de42f71e8945efbe531c09c26ba2804"
        ]
    ]

    private static let previousRecipeFiles = [
        "card.html": "18f13cb2d6be61db0ccaaa39fc873054320ef9d6a127544b28726236a3039e26",
        "manifest.json": "3483c68199c1e7d4801e7c49d1e636eecfd0c0b73d7f93bdc577d3ac1179e744",
        "skill.md": "3a311dbbc2e1b723ccffc1f7853d462c871d3197f9918ebae5ab36a3e160850f"
    ]

    private func updateOriginalFiles(_ originals: [String: String], from sample: URL, at target: URL) throws {
        var pending: [(URL, Data)] = []
        for (filename, priorHash) in originals {
            let copy = target.appending(path: filename)
            guard (try? checkFile(copy, limit: 512 * 1024)) != nil else { return }
            let current = try Data(contentsOf: copy)
            let bundled = try Data(contentsOf: sample.appending(path: filename))
            // A previous launch may have installed only part of the revision.
            if current == bundled { continue }
            let fingerprint = SHA256.hash(data: current).map { String(format: "%02x", $0) }.joined()
            let originalChartCard = sample.lastPathComponent == SkillDraft.chartID && filename == "card.html"
                && fingerprint == "551fae953cae718856bd8b9cbe14097c802c502aa4f5660017939000b47bba13"
            guard fingerprint == priorHash || originalChartCard else { return }
            pending.append((copy, bundled))
        }
        // Check the whole set before writing anything. Preserve user edits,
        // missing files and unrelated files in the same folder.
        for (url, data) in pending {
            try data.write(to: url, options: .atomic)
        }
    }

    private struct Entry {
        let info: SkillInfo
        let source: Source
        let tool: ToolSpec?
        let templateFile: URL?
        let height: Double
    }

    private enum Source {
        case folder(URL)
        case authored(URL)
    }

    private struct AuthoredSkill: Codable {
        let revision: UUID
        let title: String
        let summary: String
        let instructions: String
        let cardSkillID: String?
        let source: String?
        let uses: [String]?

        // Builds before 18 stored these providers as system groups.
        static let legacySources = [
            "Напоминания": ["reminder_list", "reminder_add", "reminder_edit"],
            "Курсы валют": ["exchange_rates"]
        ]

        func draft(id: String) -> SkillDraft {
            var draft = SkillDraft(title: title, summary: summary, instructions: instructions,
                                   cardSkillID: cardSkillID, source: source.flatMap(ToolGroup.init(rawValue:)),
                                   skillID: id, revision: revision)
            draft.uses = uses ?? []
            if let source, let names = Self.legacySources[source] {
                draft.uses += names.filter { !draft.uses.contains($0) }
            }
            return draft
        }
    }

    private static var staleDraft: SuperGemError {
        SuperGemError("Навык изменился. Откройте его заново.")
    }

    private var authoredFolder: URL {
        directory.appending(path: ".authored", directoryHint: .isDirectory)
    }

    private func authoredDirectory(create: Bool = false) throws -> URL {
        let folder = authoredFolder
        if create { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let attributes = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
            throw SuperGemError("Папка созданных навыков недоступна.")
        }
        return folder
    }

    private func authoredFile(for id: String) throws -> URL {
        guard let entry = entries[id], case .authored(let file) = entry.source else {
            throw SuperGemError("Этот навык доступен для редактирования только в «Файлах».")
        }
        _ = try authoredDirectory()
        return file
    }

    private func readAuthoredSkill(at file: URL) throws -> AuthoredSkill {
        let text = try readText(file, limit: Self.authoredFileLimit)
        let record = try JSONDecoder().decode(AuthoredSkill.self, from: Data(text.utf8))
        if let source = record.source, ToolGroup(rawValue: source) == nil, AuthoredSkill.legacySources[source] == nil {
            throw SuperGemError("Неизвестный источник навыка.")
        }
        if let message = record.draft(id: "").validationMessage { throw SuperGemError(message) }
        _ = try SkillTool.parseUses(record.uses)
        return record
    }

    private func loadAuthoredSkills(into entries: inout [String: Entry], errors: inout [String]) {
        guard files.fileExists(atPath: authoredFolder.path) else { return }
        do {
            let folder = try authoredDirectory()
            let urls = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            for file in urls where file.pathExtension == "json" {
                let id = file.deletingPathExtension().lastPathComponent
                do {
                    guard id.hasPrefix(Self.authoredPrefix),
                          UUID(uuidString: String(id.dropFirst(Self.authoredPrefix.count))) != nil,
                          entries[id] == nil else { throw SuperGemError("Идентификатор навыка недоступен.") }
                    let record = try readAuthoredSkill(at: file)
                    let draft = record.draft(id: id)
                    let info = SkillInfo(
                        id: id, title: record.title, summary: record.summary, servers: [],
                        artifactTool: nil, instant: false, isAuthored: true, cardSkillID: record.cardSkillID,
                        uses: draft.uses + (draft.source?.toolNames ?? [])
                    )
                    entries[id] = Entry(info: info, source: .authored(file), tool: nil, templateFile: nil, height: 0)
                } catch {
                    errors.append("\(id) — \(error.localizedDescription)")
                }
            }
        } catch {
            errors.append(error.localizedDescription)
        }
    }

    private func readEntry(_ folder: URL) throws -> Entry {
        let id = folder.lastPathComponent
        guard Self.validIdentifier(id) else {
            throw SuperGemError("Идентификатор папки может содержать латинские буквы, цифры, дефис и подчёркивание.")
        }
        let manifestData = try readText(folder.appending(path: "manifest.json"), limit: 128 * 1024)
        guard let manifest = try JSONSerialization.jsonObject(with: Data(manifestData.utf8)) as? [String: Any],
              let title = manifest["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let summary = manifest["description"] as? String, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 100, summary.count <= 240 else {
            throw SuperGemError("В manifest.json нужны название title и краткое описание description.")
        }
        let instructions = folder.appending(path: "skill.md")
        let hasInstructions = files.fileExists(atPath: instructions.path)
        if hasInstructions { try checkFile(instructions, limit: 128 * 1024) }
        let servers = try Self.parseServers(manifest["servers"])
        let tools = try SkillTool.parse(manifest["tools"], servers: servers)
        let uses = try SkillTool.parseUses(manifest["uses"])
        let example = try SkillExample.parse(manifest["example"])
        var tool: ToolSpec?
        var file: URL?
        var height: Double = 340
        var instant = false
        if let artifact = manifest["artifact"] {
            guard let config = artifact as? [String: Any], let name = config["tool"] as? String,
                  Self.validIdentifier(name),
                  let schema = config["schema"] as? [String: Any], schema["type"] as? String == "object" else {
                throw SuperGemError("У карточки должны быть tool, template и объектная schema.")
            }
            try SkillSchema.check(schema)
            if let value = config["instant"] {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    throw SuperGemError("Параметр instant должен быть true или false.")
                }
                instant = flag.boolValue
                if instant { try SkillSchema.validate([String: Any](), against: schema) }
            } else if (try? SkillSchema.validate([String: Any](), against: schema)) != nil {
                instant = bundledInstantDefault(id: id, tool: name)
            }
            if config["native"] as? String == "qr", id == "qr", name == "render_qr" {
                file = nil
            } else {
                guard let filename = config["template"] as? String, filename.hasSuffix(".html"),
                      Self.validIdentifier(String(filename.dropLast(5))) else {
                    throw SuperGemError("В карточке нужен HTML-шаблон.")
                }
                let templateFile = folder.appending(path: filename)
                try checkFile(templateFile, limit: 512 * 1024)
                file = templateFile
            }
            tool = SkillCatalogSpecs.card(name: name, description: config["description"] as? String ?? summary,
                                          schema: schema, instant: instant)
            if let configuredHeight = config["height"] {
                guard let value = configuredHeight as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      (180...720).contains(value.doubleValue) else {
                    throw SuperGemError("Высота карточки должна быть от 180 до 720.")
                }
                height = value.doubleValue
            }
        }
        guard hasInstructions || !servers.isEmpty || !tools.isEmpty || !uses.isEmpty || tool != nil else {
            throw SuperGemError("Добавь инструкции, инструменты, MCP-сервер или карточку навыка.")
        }
        var names = Self.reservedToolNames
        if let tool, !names.insert(tool.name).inserted {
            throw SuperGemError("Название инструмента «\(tool.name)» уже занято.")
        }
        for binding in tools {
            guard names.insert(binding.name).inserted else {
                throw SuperGemError("Название инструмента «\(binding.name)» уже занято.")
            }
            if binding.render == "self", tool == nil {
                throw SuperGemError("Для render: self нужна карточка навыка.")
            }
            if binding.render == id, binding.render != "self" {
                throw SuperGemError("Для карточки этого навыка используй render: self.")
            }
            if instant, binding.render != nil {
                throw SuperGemError("Карточка instant не поддерживает показ по результату инструмента.")
            }
        }
        return Entry(
            info: SkillInfo(id: id, title: title, summary: summary, servers: servers, artifactTool: tool?.name,
                            instant: instant, isAuthored: false, cardSkillID: nil, tools: tools, uses: uses, example: example),
            source: .folder(folder), tool: tool, templateFile: file, height: height
        )
    }

    // Existing Documents copies keep local edits when a bundled manifest gains this flag.
    private func bundledInstantDefault(id: String, tool: String) -> Bool {
        guard let bundledDirectory,
              let data = try? Data(contentsOf: bundledDirectory.appending(path: id).appending(path: "manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let artifact = manifest["artifact"] as? [String: Any],
              artifact["tool"] as? String == tool else { return false }
        return artifact["instant"] as? Bool == true
    }

    private static func parseServers(_ source: Any?) throws -> [SkillServer] {
        guard let source else { return [] }
        guard let list = source as? [[String: Any]] else {
            throw SuperGemError("Поле servers должно быть списком MCP-серверов.")
        }
        var names: Set<String> = []
        return try list.map { item in
            guard let name = item["name"] as? String, validIdentifier(name), names.insert(name).inserted,
                  let address = item["url"] as? String,
                  let components = URLComponents(string: address), let url = components.url,
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil, components.fragment == nil,
                  components.scheme?.lowercased() == "https" else {
                throw SuperGemError("У каждого MCP-сервера нужны уникальное имя и адрес HTTPS.")
            }
            return SkillServer(name: name, url: url)
        }
    }

    private static func validIdentifier(_ text: String) -> Bool {
        SkillTool.validIdentifier(text)
    }

    private func checkFile(_ url: URL, limit: Int) throws {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size > 0, size <= limit,
              url.resolvingSymlinksInPath().deletingLastPathComponent().path
                  == directory.resolvingSymlinksInPath().appending(path: url.deletingLastPathComponent().lastPathComponent).path else {
            throw SuperGemError("Файл \(url.lastPathComponent) должен быть обычным непустым файлом навыка.")
        }
    }

    private func readText(_ url: URL, limit: Int) throws -> String {
        try checkFile(url, limit: limit)
        return try String(contentsOf: url, encoding: .utf8)
    }
}
#endif
