import Foundation

enum StudioToolCatalog {
    struct SkillRoute: Decodable {
        let id: String?
        let title: String
        let summary: String?
        let opens: [String]
        let instant: Bool
    }
    private typealias Bundled = (skills: [SkillRoute], cards: [ToolSpec], instantCards: Set<String>)
    private static let bundled: Bundled = {
        do { return try loadBundledDeclarations() }
        catch { preconditionFailure("Invalid bundled declarations: \(error)") }
    }()

    static let groups: [(title: String, tools: [StudioTool])] = {
        do {
            return try build()
        } catch {
            preconditionFailure("Invalid bundled tool catalog: \(error)")
        }
    }()

    private static func build() throws -> [(title: String, tools: [StudioTool])] {
        typealias Native = NativeSkillDefinition
        let groups: [(String, [ToolSpec])] = [
            ("Навыки", [
                SkillCatalogSpecs.activation(names: bundled.skills.map(\.title)),
                SkillCatalogSpecs.listing,
                SkillCatalogSpecs.creation,
                ChatToolCatalog.loader(categories: ChatToolCatalog.Category.allCases)
            ]),
            ("Напоминания", [Native.reminderList.spec, Native.reminderAdd.spec, Native.reminderEdit.spec]),
            ("Погода", [Native.weather.spec]),
            ("Курсы валют", [Native.exchangeRates.spec]),
            (ToolGroup.facts.rawValue, CoreToolSpecs.facts),
            (ToolGroup.web.rawValue, [CoreToolSpecs.webSearch(hasSearchProvider: true), CoreToolSpecs.webRead]),
            (ToolGroup.kiwix.rawValue, [CoreToolSpecs.kiwix]),
            (ToolGroup.files.rawValue, CoreToolSpecs.files),
            (ToolGroup.mcp.rawValue, CoreToolSpecs.mcp()),
            ("Карточки", bundled.cards)
        ]
        return try groups.map { title, specs in
            let tools = try specs.map { spec in
                try StudioTool(name: spec.name, summary: spec.summary,
                               parameters: StudioJSON.encode(spec.schema, pretty: true),
                               needsTime: spec.needsMessageTimes)
            }
            return (title, tools)
        }
    }

    static func routes(for selected: [StudioTool]) throws -> String {
        let names = Set(selected.map(\.name))
        var lines = [String]()
        if names.contains(ToolSpec.activationName) {
            let skills = skillRoutes(for: names).map { route in
                if route.instant { return "«\(route.title)» — карточка открывается сразу, повторный вызов для показа не нужен" }
                return "«\(route.title)» → " + route.opens.joined(separator: ", ")
            }
            if !skills.isEmpty {
                lines.append("Навыки SuperGem. Если навык ещё не активен, его открывает activate_skill с полем name. Справа перечислены функции, доступные после активации.\n" + skills.joined(separator: "\n"))
            }
        }
        if names.contains(ToolSpec.loaderName) {
            let specs = try selected.map { try $0.spec() }
            let categories = categoryRoutes(for: specs).map { route in
                "«\(route.category.rawValue)» → " + route.opens.joined(separator: ", ")
            }
            if !categories.isEmpty {
                lines.append("Группы инструментов. Если функции группы ещё недоступны, их открывает load_tools с полем category.\n" + categories.joined(separator: "\n"))
            }
        }
        return lines.joined(separator: "\n\n")
    }

    static var instantCards: Set<String> { bundled.instantCards }

    static func skillRoutes(for names: Set<String>) -> [SkillRoute] {
        bundled.skills.compactMap { route in
            let opens = route.opens.filter(names.contains)
            guard route.instant || !opens.isEmpty else { return nil }
            return SkillRoute(id: route.id, title: route.title, summary: route.summary,
                              opens: opens, instant: route.instant)
        }
    }

    static func categoryRoutes(for specs: [ToolSpec]) -> [(category: ChatToolCatalog.Category, opens: [String])] {
        ChatToolCatalog.Category.allCases.compactMap { category in
            let opens = specs.filter(category.contains).map(\.name)
            return opens.isEmpty ? nil : (category, opens)
        }
    }

    private static func loadBundledDeclarations() throws -> Bundled {
        guard let data = Data(base64Encoded: studioBundledToolCatalog),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cards = root["cards"] as? [[String: Any]] else {
            throw SuperGemError("Повреждён список встроенных карточек.")
        }
        var instantCards: Set<String> = []
        let specs = try cards.map { card in
            guard let name = card["name"] as? String,
                  let description = card["description"] as? String,
                  let schema = card["schema"] as? [String: Any],
                  let instant = card["instant"] as? Bool else {
                throw SuperGemError("Повреждено описание встроенной карточки.")
            }
            if instant { instantCards.insert(name) }
            return SkillCatalogSpecs.card(name: name, description: description, schema: schema, instant: instant)
        }
        struct Routes: Decodable { let skills: [SkillRoute] }
        let routes = try JSONDecoder().decode(Routes.self, from: data)
        return (routes.skills, specs, instantCards)
    }
}
