import Combine
import EventKit
import Foundation

struct PersonalFact: Codable, Identifiable {
    var id = UUID()
    var text: String
}

struct ChatToolCatalog {
    enum Category: String, CaseIterable, Sendable {
        case factEditing = "Редактирование памяти"
        case reminders = "Напоминания"
        case documents = "Документы"
        case mcp = "MCP"
        case skillAuthoring = "Создание навыка"

        func contains(_ spec: ToolSpec) -> Bool {
            switch self {
            case .factEditing: spec.name == "fact_update" || spec.name == "fact_delete"
            case .reminders: ToolGroup.reminders.includes(spec)
            case .documents: ToolGroup.files.includes(spec)
            case .mcp: ToolGroup.mcp.includes(spec)
            case .skillAuthoring: spec.name == "create_skill"
            }
        }
    }

    static let toolName = "load_tools"
    static let categoryArgument = "category"

    let specs: [ToolSpec]

    init(specs: [ToolSpec], loaded: [Category] = []) {
        var grouped: [Category: [ToolSpec]] = [:]
        var direct: [ToolSpec] = []
        for spec in specs {
            if let category = Category.allCases.first(where: { $0.contains(spec) }) {
                grouped[category, default: []].append(spec)
            } else {
                direct.append(spec)
            }
        }

        let categories = Category.allCases.filter { grouped[$0] != nil }
        guard specs.count - direct.count > 2 else {
            self.specs = specs
            return
        }

        // Keep the original declarations and earlier groups in place as new groups are opened.
        var seen: Set<Category> = []
        let opened = loaded.filter { seen.insert($0).inserted }
        self.specs = direct + [Self.loader(categories: categories)] + opened.flatMap { grouped[$0] ?? [] }
    }

    private static func loader(categories: [Category]) -> ToolSpec {
        ToolSpec(
            name: toolName,
            summary: "Открыть группу служебных инструментов из списка category для текущего ответа.",
            schema: [
                "type": "object",
                "properties": [categoryArgument: ["type": "string", "enum": categories.map(\.rawValue)]],
                "required": [categoryArgument],
                "additionalProperties": false
            ]
        )
    }
}

@MainActor
final class ToolHub: ObservableObject {
    struct WebUnavailable: LocalizedError {
        let errorDescription: String?
    }

    typealias WebSearch = @MainActor (_ query: String, _ preferRussianDomains: Bool) async throws -> String
    private let webSearch: WebSearch
    static let factLimit = 30
    @Published private(set) var facts: [PersonalFact]
    @Published private(set) var manualServers: [ManualMCPServer]
    @Published private(set) var registeredSkillServers: [SkillServer] = []
    @Published private var skillServers: [SkillServer] = []
    @Published private(set) var approvedSkillURLs: Set<String>
    let documents: DocumentSources
    let kiwix: KiwixStore
    @Published var kiwixEnabled: Bool { didSet { defaults.set(kiwixEnabled, forKey: "tools.kiwix.enabled") } }
    @Published private(set) var hasLangSearchKey: Bool
    @Published private(set) var hasBraveKey: Bool
    @Published var preferRussianSearchDomains: Bool {
        didSet { defaults.set(preferRussianSearchDomains, forKey: "tools.web.preferRussianDomains") }
    }
    @Published var webEnabled: Bool { didSet { defaults.set(webEnabled, forKey: "tools.web") } }
    @Published var currencyEnabled: Bool { didSet { defaults.set(currencyEnabled, forKey: "tools.currency") } }
    @Published var weatherEnabled: Bool { didSet { defaults.set(weatherEnabled, forKey: "tools.weather") } }
    @Published var factsEnabled: Bool { didSet { defaults.set(factsEnabled, forKey: "tools.facts.enabled") } }
    @Published var remindersEnabled: Bool { didSet { defaults.set(remindersEnabled, forKey: "tools.reminders.enabled") } }
    @Published var libraryEnabled: Bool { didSet { defaults.set(libraryEnabled, forKey: "tools.library.enabled") } }
    @Published var mcpEnabled: Bool { didSet { defaults.set(mcpEnabled, forKey: "tools.mcp.enabled") } }

    let defaults: UserDefaults
    private lazy var reminderStore = EKEventStore()

    var webSearchProvider: String {
        if hasLangSearchKey { return "LangSearch" }
        if hasBraveKey { return "Brave Search" }
        return "Википедия онлайн"
    }

    init(defaults: UserDefaults = .standard, kiwix: KiwixStore? = nil,
         webSearch: @escaping WebSearch = { query, preferRussianDomains in
             try await PublicTools.search(query, langSearchKey: ToolSecrets.get("langsearch"),
                                          braveKey: ToolSecrets.get("brave"), preferRussianDomains: preferRussianDomains)
         }) {
        self.webSearch = webSearch
        self.defaults = defaults
        self.documents = DocumentSources(defaults: defaults)
        self.kiwix = kiwix ?? .shared
        kiwixEnabled = defaults.object(forKey: "tools.kiwix.enabled") as? Bool ?? true
        facts = defaults.data(forKey: "tools.facts")
            .flatMap { try? JSONDecoder().decode([PersonalFact].self, from: $0) } ?? []
        manualServers = defaults.data(forKey: "tools.mcp.servers")
            .flatMap { try? JSONDecoder().decode([ManualMCPServer].self, from: $0) } ?? []
        approvedSkillURLs = Set(defaults.stringArray(forKey: "tools.mcp.approved") ?? [])
        hasLangSearchKey = ToolSecrets.get("langsearch") != nil
        hasBraveKey = ToolSecrets.get("brave") != nil
        preferRussianSearchDomains = defaults.object(forKey: "tools.web.preferRussianDomains") as? Bool ?? true
        webEnabled = defaults.object(forKey: "tools.web") as? Bool ?? true
        currencyEnabled = defaults.object(forKey: "tools.currency") as? Bool ?? true
        weatherEnabled = defaults.object(forKey: "tools.weather") as? Bool ?? true
        factsEnabled = defaults.object(forKey: "tools.facts.enabled") as? Bool ?? true
        remindersEnabled = defaults.object(forKey: "tools.reminders.enabled") as? Bool ?? true
        libraryEnabled = defaults.object(forKey: "tools.library.enabled") as? Bool ?? true
        mcpEnabled = defaults.object(forKey: "tools.mcp.enabled") as? Bool ?? true
    }

    private func spec(_ name: String, _ summary: String, _ required: [String] = [],
                      optional: [String] = [], typed: [String: String] = [:]) -> ToolSpec {
        let properties = Dictionary(uniqueKeysWithValues: (required + optional).map { ($0, ["type": typed[$0] ?? "string"]) })
        return ToolSpec(name: name, summary: summary, schema: [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false
        ])
    }

    func specs() -> [ToolSpec] {
        var tools: [ToolSpec] = []
        if webEnabled {
            let scope = hasLangSearchKey || hasBraveKey ? "Поиск по интернету" : "Поиск по статьям Википедии"
            tools.append(spec("web_search", "\(scope), ссылки и выдержки. Запрос на языке пользователя, названия в оригинале. Если данных мало, уточни запрос.", ["query"]))
        }
        if weatherEnabled {
            tools.append(spec("weather", "Погода и прогноз на 3 дня. city — город в именительном падеже, country_code — две буквы, если указана страна.", ["city"], optional: ["country_code"]))
        }
        if currencyEnabled {
            tools.append(ToolSpec(name: "exchange_rates", summary: "Курс валюты к рублю по данным Банка России с графиком. days — 1–90, по умолчанию 30.", schema: [
                "type": "object", "additionalProperties": false, "required": ["currency"],
                "properties": [
                    "currency": ["type": "string", "enum": CurrencyHistory.supported],
                    "days": ["type": "integer", "minimum": 1, "maximum": 90]
                ] as [String: [String: Any]]
            ]))
        }
        if factsEnabled {
            tools += [
                spec("fact_search", "Найти личные факты. Пустой запрос покажет все.", optional: ["query"]),
                spec("fact_add", "Сохранить личный факт.", ["text"]),
                spec("fact_update", "Изменить факт по ID из поиска.", ["id", "text"]),
                spec("fact_delete", "Удалить факт по ID из поиска.", ["id"])
            ]
        }
        if remindersEnabled {
            tools += [
                spec("reminder_list", "Показать напоминания SuperGem."),
                spec("reminder_add", "Создать напоминание. Срок в ISO 8601 с часовым поясом.", ["title"], optional: ["due_at", "notes"]),
                spec("reminder_edit", "Изменить своё напоминание по ID. Пустой срок убирает дату.", ["id"],
                     optional: ["title", "due_at", "notes", "completed"], typed: ["completed": "boolean"])
            ]
        }
        if kiwixEnabled && kiwix.enabledCount > 0 {
            tools.append(spec("kiwix_search", "Офлайн-энциклопедия Kiwix. query — название одной статьи на языке вопроса, section — тема или раздел.", ["query"], optional: ["section"]))
        }
        if libraryEnabled && documents.enabledCount > 0 {
            tools += [
                spec("library_list", "Список источников или содержимое папки. Используй path из результата.",
                     optional: ["path", "offset"], typed: ["offset": "integer"]),
                spec("library_read", "Читать документ по path из поиска или списка. Продолжение с next_offset.",
                     ["path"], optional: ["offset"], typed: ["offset": "integer"]),
                spec("library_search", "Искать по имени и тексту во всех моих документах или по path. Продолжение с next_cursor.",
                     ["query"], optional: ["path", "cursor"])
            ]
        }
        if mcpEnabled {
            let names = (manualServers.map(\.name) + skillServers.filter { isApproved($0) }.map(\.name)).joined(separator: ", ")
            if !names.isEmpty {
                tools += [
                    spec("mcp_list", "Получить инструменты MCP. Серверы: \(names).", ["server"]),
                    spec("mcp_call", "Вызвать инструмент MCP после mcp_list.", ["server", "tool", "arguments"],
                         typed: ["arguments": "object"])
                ]
            }
        }
        return tools
    }

    func execute(_ call: ToolCall, kiwixQuestion: String? = nil) async throws -> String {
        guard specs().contains(where: { $0.name == call.name }) else {
            throw SuperGemError("Инструмент недоступен.")
        }
        let args = call.arguments
        func required(_ name: String) throws -> String {
            try Self.requiredText(args[name], field: name)
        }
        switch call.name {
        case "web_search":
            let query = try required("query")
            do {
                return try await webSearch(query, preferRussianSearchDomains)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw WebUnavailable(errorDescription: error.localizedDescription)
            }
        case "weather":
            return try await PublicTools.weather(city: try required("city"), countryCode: args["country_code"] as? String)
        case "exchange_rates":
            let history = try await CurrencyHistory.fetch(code: required("currency"), days: args["days"] as? Int ?? 30)
            guard currencyEnabled else { throw SuperGemError("Курсы валют выключены.") }
            return try toolJSON(["chart": history.chart, "source": history.sourceURL.absoluteString, "rates": history.rateSeries])
        case "fact_search":
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return try toolJSON(matchingFacts(query)
                .map { ["id": $0.id.uuidString, "text": $0.text] })
        case "fact_add":
            let fact = try saveFact(id: nil, text: required("text"))
            return try toolJSON(["id": fact.id.uuidString, "text": fact.text])
        case "fact_update":
            let fact = try saveFact(id: factID(required("id")), text: required("text"))
            return try toolJSON(["id": fact.id.uuidString, "text": fact.text])
        case "fact_delete":
            try deleteFact(factID(required("id")))
            return try toolJSON(["deleted": true])
        case "reminder_list":
            try await ensureReminderAccess()
            let items = reminderIDs.compactMap { reminderStore.calendarItem(withIdentifier: $0) as? EKReminder }
                .sorted { ($0.dueDateComponents?.date ?? .distantFuture) < ($1.dueDateComponents?.date ?? .distantFuture) }
            return try toolJSON(items.map(reminderResult))
        case "reminder_add", "reminder_edit":
            return try toolJSON(try await saveReminder(isNew: call.name == "reminder_add", args: args))
        case "kiwix_search":
            let result = try await kiwix.search(required("query"), question: kiwixQuestion, section: args["section"] as? String)
            guard kiwixEnabled else { throw SuperGemError("Поиск по Kiwix выключен.") }
            return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        case "library_list", "library_read", "library_search":
            let result = try await documents.execute(name: call.name, path: args["path"] as? String ?? "",
                                                     query: call.name == "library_search" ? required("query") : "",
                                                     offset: args["offset"] as? Int ?? 0, cursor: args["cursor"] as? String ?? "")
            guard libraryEnabled else { throw SuperGemError("Поиск по документам выключен.") }
            return result
        case "mcp_list", "mcp_call":
            let name = try required("server")
            let endpoint = try mcpEndpoint(name)
            if call.name == "mcp_list" {
                return try await MCPHTTP.list(url: endpoint.url, token: endpoint.token)
            }
            guard let arguments = args["arguments"] as? [String: Any] else {
                throw SuperGemError("Передайте arguments как JSON-объект.")
            }
            return try await MCPHTTP.call(url: endpoint.url, token: endpoint.token, name: required("tool"), args: arguments)
        default:
            throw SuperGemError("Неизвестный инструмент.")
        }
    }

    private func matchingFacts(_ query: String) -> [PersonalFact] {
        guard !query.isEmpty else { return facts }
        let phraseMatches = facts.filter { $0.text.localizedStandardContains(query) }
        guard phraseMatches.isEmpty else { return phraseMatches }

        let words = Self.factWords(query)
        guard words.count > 1 else { return [] }
        return facts.filter { words.isSubset(of: Self.factWords($0.text)) }
    }

    private static func factWords(_ text: String) -> Set<String> {
        let normalized = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                      locale: .current)
        return Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    @discardableResult
    func saveFact(id: UUID?, text: String) throws -> PersonalFact {
        let text = try Self.requiredText(text, field: "текст")
        guard text.count <= 400 else { throw SuperGemError("Факт должен быть не длиннее 400 символов.") }
        if let id {
            guard let index = facts.firstIndex(where: { $0.id == id }) else {
                throw SuperGemError("Факт не найден.")
            }
            let fact = PersonalFact(id: id, text: text)
            var changed = facts
            changed.remove(at: index)
            changed.insert(fact, at: 0)
            try persistFacts(changed)
            return fact
        }
        if let duplicate = facts.first(where: { $0.text.localizedCaseInsensitiveCompare(text) == .orderedSame }) {
            return duplicate
        }
        let fact = PersonalFact(text: text)
        try persistFacts(Array(([fact] + facts).prefix(Self.factLimit)))
        return fact
    }

    func deleteFact(_ id: UUID) throws {
        guard facts.contains(where: { $0.id == id }) else { throw SuperGemError("Факт не найден.") }
        try persistFacts(facts.filter { $0.id != id })
    }

    private func persistFacts(_ changes: [PersonalFact]) throws {
        defaults.set(try JSONEncoder().encode(changes), forKey: "tools.facts")
        facts = changes
    }

    private func factID(_ text: String) throws -> UUID {
        guard let id = UUID(uuidString: text) else { throw SuperGemError("Факт не найден.") }
        return id
    }

    func setLangSearchKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: "langsearch")
        hasLangSearchKey = !value.isEmpty
    }

    func setBraveKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: "brave")
        hasBraveKey = !value.isEmpty
    }

    func registerSkillServers(_ servers: [SkillServer]) {
        registeredSkillServers = servers.filter { validMCPEndpoint($0.url) }
    }

    func setSkillServers(_ servers: [SkillServer]) {
        skillServers = servers.filter { validMCPEndpoint($0.url) }
    }

    func isApproved(_ server: SkillServer) -> Bool {
        approvedSkillURLs.contains(server.url.absoluteString)
    }

    func setApproval(_ approved: Bool, for server: SkillServer) {
        if approved {
            approvedSkillURLs.insert(server.url.absoluteString)
        } else {
            approvedSkillURLs.remove(server.url.absoluteString)
        }
        defaults.set(approvedSkillURLs.sorted(), forKey: "tools.mcp.approved")
    }

    func addServer(name: String, address: String, token: String) throws {
        let name = try Self.requiredText(name, field: "имя")
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), validMCPEndpoint(url) else {
            throw SuperGemError("Укажите полный HTTPS-адрес MCP.")
        }
        guard !manualServers.contains(where: { $0.name == name }),
              !registeredSkillServers.contains(where: { $0.name == name }) else {
            throw SuperGemError("Сервер с таким именем уже есть.")
        }
        let server = ManualMCPServer(name: name, url: url)
        let updated = manualServers + [server]
        let encoded = try JSONEncoder().encode(updated)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(token.isEmpty ? nil : token, account: server.secretAccount)
        defaults.set(encoded, forKey: "tools.mcp.servers")
        manualServers = updated
    }

    func removeServer(_ server: ManualMCPServer) throws {
        let updated = manualServers.filter { $0.id != server.id }
        let encoded = try JSONEncoder().encode(updated)
        try ToolSecrets.set(nil, account: server.secretAccount)
        defaults.set(encoded, forKey: "tools.mcp.servers")
        manualServers = updated
    }

    private func mcpEndpoint(_ name: String) throws -> (url: URL, token: String?) {
        if let server = manualServers.first(where: { $0.name == name }), validMCPEndpoint(server.url) {
            return (server.url, ToolSecrets.get(server.secretAccount))
        }
        let candidates = skillServers.filter { $0.name == name && isApproved($0) }
        guard let server = candidates.first, Set(candidates.map(\.url)).count == 1 else {
            throw SuperGemError("Сервер недоступен. Проверьте разрешение и имя сервера в настройках.")
        }
        return (server.url, ToolSecrets.get(skillSecretAccount(server.url)))
    }

    func setSkillBearer(_ bearer: String, for server: SkillServer) throws {
        let value = bearer.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: skillSecretAccount(server.url))
    }

    private func skillSecretAccount(_ url: URL) -> String { "mcp.skill." + url.absoluteString }

    private var reminderIDs: [String] {
        defaults.stringArray(forKey: "tools.reminders.ids") ?? []
    }

    private func ensureReminderAccess() async throws {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        if status == .fullAccess { return }
        if status == .notDetermined, (try await reminderStore.requestFullAccessToReminders()) { return }
        throw SuperGemError("Разрешите SuperGem доступ к напоминаниям в настройках iPhone.")
    }

    private func saveReminder(isNew: Bool, args: [String: Any]) async throws -> [String: Any] {
        let title: String?
        if isNew || args["title"] != nil {
            title = try Self.requiredText(args["title"], field: "название")
        } else {
            title = nil
        }
        let dueInput = args["due_at"] as? String
        let dateFormat = ISO8601DateFormatter()
        let date: Date?
        if let dueInput, !dueInput.isEmpty {
            dateFormat.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let fractional = dateFormat.date(from: dueInput)
            dateFormat.formatOptions = [.withInternetDateTime]
            guard let parsed = fractional ?? dateFormat.date(from: dueInput) else {
                throw SuperGemError("Укажите срок в ISO 8601 с часовым поясом.")
            }
            date = parsed
        } else {
            date = nil
        }
        try await ensureReminderAccess()
        try Task.checkCancellation()
        let reminder: EKReminder
        if isNew {
            guard let calendar = reminderStore.defaultCalendarForNewReminders() else {
                throw SuperGemError("В приложении «Напоминания» нет доступного списка.")
            }
            reminder = EKReminder(eventStore: reminderStore)
            reminder.calendar = calendar
        } else {
            let id = try Self.requiredText(args["id"], field: "ID")
            guard reminderIDs.contains(id), let item = reminderStore.calendarItem(withIdentifier: id) as? EKReminder else {
                throw SuperGemError("Напоминание SuperGem не найдено.")
            }
            reminder = item
        }
        if let title { reminder.title = title }
        if let notes = args["notes"] as? String { reminder.notes = notes.isEmpty ? nil : notes }
        if let completed = args["completed"] as? Bool { reminder.isCompleted = completed }
        if dueInput != nil {
            let calendar = Calendar.current
            reminder.dueDateComponents = date.map {
                calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: $0)
            }
            reminder.alarms = date.map { [EKAlarm(absoluteDate: $0)] }
        }
        try reminderStore.save(reminder, commit: true)
        if isNew {
            defaults.set(reminderIDs + [reminder.calendarItemIdentifier], forKey: "tools.reminders.ids")
        }
        return reminderResult(reminder)
    }

    private func reminderResult(_ reminder: EKReminder) -> [String: Any] {
        var result: [String: Any] = [
            "id": reminder.calendarItemIdentifier, "title": reminder.title ?? "",
            "completed": reminder.isCompleted
        ]
        if let date = reminder.dueDateComponents?.date {
            result["due_at"] = ISO8601DateFormatter().string(from: date)
        }
        if let notes = reminder.notes { result["notes"] = notes }
        return result
    }

    private static func requiredText(_ value: Any?, field: String) throws -> String {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SuperGemError("Заполните поле «\(field)».") }
        return text
    }
}

func toolJSON(_ value: Any) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
}
