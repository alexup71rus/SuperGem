import Foundation

#if !SUPERGEM_STUDIO
import Combine
#endif

struct ChatToolCatalog {
    enum Category: String, CaseIterable, Sendable {
        case factEditing = "Редактирование памяти"
        case documents = "Документы"
        case mcp = "MCP"
        case skillAuthoring = "Создание навыка"

        func contains(_ spec: ToolSpec) -> Bool {
            switch self {
            case .factEditing: spec.name == "fact_update" || spec.name == "fact_delete"
            case .documents: ToolGroup.files.includes(spec)
            case .mcp: ToolGroup.mcp.includes(spec)
            case .skillAuthoring: spec.name == "create_skill"
            }
        }
    }

    static let toolName = ToolSpec.loaderName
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

    static func loader(categories: [Category]) -> ToolSpec {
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

enum CoreToolSpecs {
    static let webRead = ToolSpec.object("web_read",
        "Прочитать текст страницы по точной HTTPS-ссылке из текущего сообщения пользователя. Для пересказа, перевода и вопросов по статье.", ["url"])

    static func webSearch(hasSearchProvider: Bool) -> ToolSpec {
        let scope = hasSearchProvider ? "Поиск по интернету" : "Поиск по статьям Википедии"
        return .object("web_search", "\(scope), ссылки и выдержки. Запрос на языке пользователя, названия в оригинале. Если данных мало, уточни запрос.", ["query"])
    }

    static let facts: [ToolSpec] = [
        .object("fact_search", "Найти личные факты. Пустой запрос покажет все.", optional: ["query"]),
        .object("fact_add", "Сохранить личный факт.", ["text"]),
        .object("fact_update", "Изменить факт по ID из поиска.", ["id", "text"]),
        .object("fact_delete", "Удалить факт по ID из поиска.", ["id"])
    ]

    static let kiwix = ToolSpec.object("kiwix_search",
        "Офлайн-энциклопедия Kiwix. query — название одной статьи на языке вопроса, section — тема или раздел.",
        ["query"], optional: ["section"])

    static let files: [ToolSpec] = [
        .object("library_list", "Список источников или содержимое папки. Используй path из результата.",
                optional: ["path", "offset"], typed: ["offset": "integer"]),
        .object("library_read", "Читать документ по path из поиска или списка. Продолжение с next_offset.",
                ["path"], optional: ["offset"], typed: ["offset": "integer"]),
        .object("library_search", "Искать по имени и тексту во всех моих документах или по path. Продолжение с next_cursor.",
                ["query"], optional: ["path", "cursor"])
    ]

    static func mcp(serverNames: String = "") -> [ToolSpec] {
        let hint = serverNames.isEmpty ? "" : " Серверы: \(serverNames)."
        return [
            .object("mcp_list", "Получить инструменты MCP.\(hint)", ["server"]),
            .object("mcp_call", "Вызвать инструмент MCP после mcp_list.", ["server", "tool", "arguments"],
                    typed: ["arguments": "object"])
        ]
    }
}

#if !SUPERGEM_STUDIO
struct PersonalFact: Codable, Identifiable {
    var id = UUID()
    var text: String
}

@MainActor
final class ToolHub: ObservableObject {
    struct WebUnavailable: LocalizedError {
        let errorDescription: String?
    }

    typealias WebSearch = @MainActor (_ query: String, _ provider: SearchProvider, _ preferRussianDomains: Bool) async throws -> String
    typealias SkillMCPCall = @MainActor (_ url: URL, _ token: String?, _ tool: String, _ arguments: [String: Any]) async throws -> String
    typealias WebRead = @Sendable (URL) async throws -> WebArticle
    private let webRead: WebRead
    private let webSearch: WebSearch
    private let skillMCPCall: SkillMCPCall
    static let factLimit = 30
    @Published private(set) var facts: [PersonalFact]
    @Published private(set) var manualServers: [ManualMCPServer]
    @Published private(set) var registeredSkillServers: [SkillServer] = []
    @Published private var skillServers: [SkillServer] = []
    private var genericSkillServers: Set<SkillServer> = []
    @Published private(set) var approvedSkillURLs: Set<String>
    let nativeSkills: NativeSkillTools
    let documents: DocumentSources
    let kiwix: KiwixStore
    @Published var kiwixEnabled: Bool { didSet { defaults.set(kiwixEnabled, forKey: "tools.kiwix.enabled") } }
    @Published private(set) var hasLangSearchKey: Bool
    @Published private(set) var hasBraveKey: Bool
    @Published var preferRussianSearchDomains: Bool {
        didSet { defaults.set(preferRussianSearchDomains, forKey: "tools.web.preferRussianDomains") }
    }
    @Published var webEnabled: Bool { didSet { defaults.set(webEnabled, forKey: "tools.web") } }
    @Published var factsEnabled: Bool { didSet { defaults.set(factsEnabled, forKey: "tools.facts.enabled") } }
    @Published var libraryEnabled: Bool { didSet { defaults.set(libraryEnabled, forKey: "tools.library.enabled") } }
    @Published var mcpEnabled: Bool { didSet { defaults.set(mcpEnabled, forKey: "tools.mcp.enabled") } }

    let defaults: UserDefaults

    var searchProviders: [SearchProvider] {
        var available: [SearchProvider] = [.duckDuckGo, .wikipedia]
        if hasLangSearchKey { available.append(.langSearch) }
        if hasBraveKey { available.append(.brave) }
        return available
    }

    @Published private var searchPreference: SearchProvider?
    var webSearchProvider: SearchProvider {
        get {
            if let searchPreference, searchProviders.contains(searchPreference) { return searchPreference }
            if hasLangSearchKey { return .langSearch }
            if hasBraveKey { return .brave }
            return .duckDuckGo
        }
        set {
            guard searchProviders.contains(newValue) else { return }
            searchPreference = newValue
            defaults.set(newValue.rawValue, forKey: "tools.web.provider")
        }
    }

    init(defaults: UserDefaults = .standard, kiwix: KiwixStore? = nil,
         hasSecret: (String) -> Bool = { ToolSecrets.get($0) != nil },
         webSearch: @escaping WebSearch = { query, provider, preferRussianDomains in
             try await PublicTools.search(query, provider: provider, preferRussianDomains: preferRussianDomains)
         },
         webRead: @escaping WebRead = { try await WebArticle.fetch($0) },
         nativeSkills: NativeSkillTools? = nil,
         skillMCPCall: @escaping SkillMCPCall = { url, token, tool, arguments in
             try await MCPHTTP.call(url: url, token: token, name: tool, args: arguments)
         }) {
        self.webSearch = webSearch
        self.webRead = webRead
        self.skillMCPCall = skillMCPCall
        self.nativeSkills = nativeSkills ?? NativeSkillTools(defaults: defaults)
        self.defaults = defaults
        self.documents = DocumentSources(defaults: defaults)
        self.kiwix = kiwix ?? .shared
        kiwixEnabled = defaults.object(forKey: "tools.kiwix.enabled") as? Bool ?? true
        facts = defaults.data(forKey: "tools.facts")
            .flatMap { try? JSONDecoder().decode([PersonalFact].self, from: $0) } ?? []
        manualServers = defaults.data(forKey: "tools.mcp.servers")
            .flatMap { try? JSONDecoder().decode([ManualMCPServer].self, from: $0) } ?? []
        approvedSkillURLs = Set(defaults.stringArray(forKey: "tools.mcp.approved") ?? [])
        hasLangSearchKey = hasSecret("langsearch")
        hasBraveKey = hasSecret("brave")
        searchPreference = defaults.string(forKey: "tools.web.provider").flatMap(SearchProvider.init(rawValue:))
        preferRussianSearchDomains = defaults.object(forKey: "tools.web.preferRussianDomains") as? Bool ?? true
        webEnabled = defaults.object(forKey: "tools.web") as? Bool ?? true
        factsEnabled = defaults.object(forKey: "tools.facts.enabled") as? Bool ?? true
        libraryEnabled = defaults.object(forKey: "tools.library.enabled") as? Bool ?? true
        mcpEnabled = defaults.object(forKey: "tools.mcp.enabled") as? Bool ?? true
    }

    func specs() -> [ToolSpec] {
        var tools: [ToolSpec] = []
        if webEnabled {
            tools.append(CoreToolSpecs.webSearch(hasSearchProvider: webSearchProvider != .wikipedia))
            tools.append(CoreToolSpecs.webRead)
        }
        if factsEnabled {
            tools += CoreToolSpecs.facts
        }
        if kiwixEnabled && kiwix.enabledCount > 0 {
            tools.append(CoreToolSpecs.kiwix)
        }
        if libraryEnabled && documents.enabledCount > 0 {
            tools += CoreToolSpecs.files
        }
        if mcpEnabled {
            let names = Set(manualServers.map(\.name) + skillServers.map(\.name))
                .filter { genericMCPRoute($0) != nil }.sorted().joined(separator: ", ")
            if !names.isEmpty { tools += CoreToolSpecs.mcp(serverNames: names) }
        }
        return tools
    }

    func execute(_ call: ToolCall, question: String? = nil, contextLimit: Int = 4096) async throws -> String {
        guard specs().contains(where: { $0.name == call.name }) else {
            throw SuperGemError("Инструмент недоступен.")
        }
        let args = call.arguments
        func required(_ name: String) throws -> String {
            try Self.requiredText(args[name], field: name)
        }
        switch call.name {
        case "web_read":
            let url = try ArticleLinks(question ?? "").resolve(required("url"))
            _ = try WebArticle.publicHost(url)
            let page = try await webRead(url)
            try Task.checkCancellation()
            guard webEnabled else { throw SuperGemError("Веб-поиск выключен.") }
            return try page.evidence(bytes: WebArticle.budget(contextLimit) - 480)
        case "web_search":
            let query = try required("query")
            guard ArticleLinks(query).urls.isEmpty else {
                throw SuperGemError("Для страницы по ссылке используй web_read. В поиск передавай только ключевые слова.")
            }
            do {
                let result = try await webSearch(query, webSearchProvider, preferRussianSearchDomains)
                try Task.checkCancellation()
                guard webEnabled else { throw SuperGemError("Веб-поиск выключен.") }
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw WebUnavailable(errorDescription: error.localizedDescription)
            }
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
        case "kiwix_search":
            let result = try await kiwix.search(required("query"), question: question, section: args["section"] as? String)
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

    func setSkillServers(_ servers: [SkillServer], generic: [SkillServer]? = nil) {
        let active = servers.filter { validMCPEndpoint($0.url) }
        genericSkillServers = Set(generic ?? active).intersection(active)
        skillServers = active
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

    private func genericMCPRoute(_ name: String) -> (url: URL, secretAccount: String)? {
        let manual = manualServers.filter { $0.name == name && validMCPEndpoint($0.url) }
        let skills = Set(skillServers.filter { $0.name == name })
        guard manual.count + skills.count == 1 else { return nil }
        if let server = manual.first { return (server.url, server.secretAccount) }
        guard let server = skills.first, genericSkillServers.contains(server), isApproved(server) else { return nil }
        return (server.url, skillSecretAccount(server.url))
    }

    private func mcpEndpoint(_ name: String) throws -> (url: URL, token: String?) {
        guard let route = genericMCPRoute(name) else {
            throw SuperGemError("Сервер недоступен. Проверьте разрешение и уникальность имени сервера в настройках.")
        }
        return (route.url, ToolSecrets.get(route.secretAccount))
    }

    func callSkillMCP(_ server: SkillServer, tool: String, arguments: [String: Any]) async throws -> String {
        guard mcpEnabled, skillServers.contains(server), isApproved(server) else {
            throw SuperGemError("Сервер навыка недоступен. Проверьте разрешение на подключение.")
        }
        try Task.checkCancellation()
        return try await skillMCPCall(server.url, ToolSecrets.get(skillSecretAccount(server.url)), tool, arguments)
    }

    func setSkillBearer(_ bearer: String, for server: SkillServer) throws {
        let value = bearer.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: skillSecretAccount(server.url))
    }

    private func skillSecretAccount(_ url: URL) -> String { "mcp.skill." + url.absoluteString }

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
#endif
