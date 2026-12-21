import Foundation

@main
struct SkillsSmoke {
    @MainActor
    static func main() throws {
        let arguments = CommandLine.arguments
        let bundles = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let suite = "SuperGemTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "tools.weather")
        defaults.set(true, forKey: "tools.currency")
        defaults.set(false, forKey: "tools.reminders.enabled")
        defaults.set(["currency"], forKey: "supergem.skills.disabled")
        let library = SkillLibrary(directory: root, bundledDirectory: bundles, defaults: defaults)

        precondition(library.skills.map(\.id) == ["astronomy", "beacons", "chart", "converter", "currency", "diagram",
                                                  "expenses", "game", "loom", "qr", "quiz", "randomizer", "recipes",
                                                  "reminders", "trip", "weather"], "\(library.errors)")
        precondition(library.disabledSkillIDs == ["weather", "currency", "reminders"])
        for id in ["weather", "currency", "reminders"] { library.setEnabled(true, for: id) }
        precondition(SkillLibrary(directory: root, bundledDirectory: bundles, defaults: defaults).disabledSkillIDs.isEmpty)
        precondition(library.skills.filter(\.instant).map(\.id) == ["beacons", "game", "loom"])
        precondition(library.errors.isEmpty)
        let specs = library.specs()
        precondition(specs.map(\.name) == ["activate_skill", "list_skills"])
        precondition(library.catalog(["query": "weather"]).contains("Open‑Meteo"))
        precondition(!library.catalog(["query": "weather"], excluding: ["weather"]).contains("Open‑Meteo"))
        precondition(library.specs(excluding: Set(library.skills.map(\.id))).isEmpty)

        func activate(_ id: String) throws -> ActiveSkill {
            try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": id]))
        }
        let chart = try activate("chart")
        precondition(chart.tool?.name == "render_chart" && chart.renderer?.name == "render_chart")
        let chartArgs: [String: Any] = [
            "title": "Посещения за неделю",
            "unit": "чел.",
            "points": [
                ["label": "Понедельник", "value": -12], ["label": "Вторник", "value": 21],
                ["label": "Среда", "value": 18], ["label": "Четверг", "value": 32],
                ["label": "Пятница", "value": 27], ["label": "Суббота", "value": 39]
            ]
        ]
        let chartArtifact = try chart.render(chartArgs)
        var untrustedChart = chartArgs
        untrustedChart["title"] = "Посещения </script><script>window.injected = true</script>"
        let untrustedArtifact = try chart.render(untrustedChart)
        precondition(!untrustedArtifact.html.contains("window.injected"))
        precondition(chartArtifact.html.contains("connect-src 'none'"))
        precondition(chartArtifact.html.contains("media(prefers-color-scheme:dark)"))
        precondition((try? chart.render(["title": "Числа", "points": []])) == nil)
        precondition((try? chart.render(["title": "Числа", "points": [["label": "Б", "value": true]]])) == nil)
        precondition((try? chart.render(["title": "Числа", "points": [["label": "Б", "value": Double.infinity]]])) == nil)
        precondition((try? chart.render(["title": "Числа", "points": [["label": "Б", "value": 1, "other": 1]]])) == nil)

        let weather = try activate("Погода")
        precondition(weather.tool?.name == "render_weather" && weather.renderer == nil)
        precondition(weather.tools.first?.native == true && weather.tools.first?.direct == true)
        precondition(weather.tools.first?.name == "weather" && weather.tools.first?.render == "self")
        let currency = try activate("currency")
        precondition(currency.tool == nil && currency.tools.first?.render == "chart")
        let reminders = try activate("reminders")
        precondition(Set(reminders.tools.map(\.name)) == ["reminder_list", "reminder_add", "reminder_edit"])
        precondition(reminders.tools.allSatisfy { $0.native && !$0.direct && $0.spec == nil })
        let days = (0..<7).map { day -> [String: Any] in
            ["date": "2026-12-\(13 + day)", "min_c": -7 + day, "max_c": -3 + day,
             "weather_code": [71, 3, 0, 3, 1, 0, 3][day], "precipitation_probability_pct": 35]
        }
        let weatherArgs: [String: Any] = [
            "city": "Москва", "country": "Россия", "temperature_c": -4,
            "feels_like_c": -9, "condition": "Небольшой снег", "weather_code": 71,
            "humidity_pct": 78, "wind_kmh": 19, "is_day": false,
            "local_time": "2026-12-13T21:15", "timezone": "Europe/Moscow", "days": days
        ]
        let weatherArtifact = try weather.render(weatherArgs)
        precondition((try? weather.render(["city": "Москва"])) == nil)
        var sparseWeather = weatherArgs
        sparseWeather["feels_like_c"] = NSNull()
        sparseWeather["humidity_pct"] = NSNull()
        sparseWeather["wind_kmh"] = NSNull()
        sparseWeather["days"] = [["date": "2026-12-13", "min_c": NSNull(), "max_c": NSNull(),
                                   "weather_code": NSNull(), "precipitation_probability_pct": NSNull()]]
        precondition((try? weather.render(sparseWeather)) != nil)
        var wrongWeather = weatherArgs
        wrongWeather["is_day"] = 1
        precondition((try? weather.render(wrongWeather)) == nil)

        let game = try activate("game")
        precondition(game.tool?.name == "render_game")
        let gameArtifact = try game.render([:])
        precondition((try? game.render(["title": 1])) == nil)
        precondition((try? activate("missing")) == nil)
        let beacons = try activate("beacons")
        let loom = try activate("loom")
        precondition(beacons.instant && loom.instant && game.instant)
        precondition(!chart.instant && !weather.instant)
        let beaconsArtifact = try beacons.render([:])
        let loomArtifact = try loom.render([:])
        library.setEnabled(false, for: "beacons")
        precondition(!library.isEnabled("beacons"))
        precondition(library.skills.contains(where: { $0.id == "beacons" }))
        precondition(!library.enabledSkills.contains(where: { $0.id == "beacons" }))
        precondition(library.specs().first?.summary.contains("Береговые огни") == false)
        precondition((try? activate("beacons")) == nil)
        precondition((try? beacons.render([:])) == nil)
        library.reload()
        precondition(!library.isEnabled("beacons"))
        let reopened = SkillLibrary(directory: root, bundledDirectory: bundles, defaults: defaults)
        precondition(!reopened.isEnabled("beacons"))
        library.setEnabled(true, for: "beacons")
        precondition(library.isEnabled("beacons"))
        precondition((try? activate("beacons")) != nil)
        let gameManifest = root.appending(path: "game/manifest.json")
        let seededGame = try String(contentsOf: gameManifest, encoding: .utf8)
        try seededGame.replacingOccurrences(of: "\n    \"instant\": true,", with: "")
            .write(to: gameManifest, atomically: true, encoding: .utf8)
        library.reload()
        precondition(library.enabledSkills.first(where: { $0.id == "game" })?.instant == true)
        try seededGame.replacingOccurrences(of: "\"instant\": true", with: "\"instant\": false")
            .write(to: gameManifest, atomically: true, encoding: .utf8)
        library.reload()
        precondition(library.enabledSkills.first(where: { $0.id == "game" })?.instant == false)

        let documentsEdit = root.appending(path: "chart/skill.md")
        try "Обновлённые инструкции".write(to: documentsEdit, atomically: true, encoding: .utf8)
        let updatedChart = try activate("chart")
        precondition(updatedChart.instructions == "Обновлённые инструкции")
        library.reload()
        let persistedEdit = try activate("chart")
        precondition(persistedEdit.instructions == "Обновлённые инструкции")

        let custom = root.appending(path: "test_custom")
        try files.createDirectory(at: custom, withIntermediateDirectories: false)
        try """
        {"title":"Пример","description":"Карточка и MCP","servers":[{"name":"example","url":"https://example.com/mcp"}],
        "tools":[{"native":"weather","render":"chart"},
        {"name":"ask_example","description":"Запросить ответ","server":"example","tool":"tools.ask","schema":{"type":"object"},"render":"self"}],
        "uses":["web_search","kiwix_search"],
        "artifact":{"tool":"render_example","template":"view.html","schema":{"type":"object","required":["email"],
        "additionalProperties":false,"properties":{"email":{"type":"string","maxLength":40}}}}}
        """.write(to: custom.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
        try "Инструкция".write(to: custom.appending(path: "skill.md"), atomically: true, encoding: .utf8)
        try "<p>Example</p>".write(to: custom.appending(path: "view.html"), atomically: true, encoding: .utf8)
        library.reload()
        let active = try activate("test_custom")
        precondition(active.servers.first?.url.absoluteString == "https://example.com/mcp")
        precondition(active.tools.first?.render == "chart" && active.tools.last?.server == active.servers.first)
        precondition(active.tools.last?.remoteName == "tools.ask" && active.tools.last?.spec?.name == "ask_example")
        precondition(active.tools.last?.direct == false && active.renderer == nil && active.tool?.name == "render_example")
        precondition(active.uses == ["web_search", "kiwix_search"] && library.isEnabled("weather"))
        precondition((try? active.render(["email": "example@example.com"])) != nil)
        precondition((try? active.render(["email": 1])) == nil)
        library.setEnabled(false, for: "test_custom")
        precondition((try? activate("test_custom")) == nil)
        precondition((try? active.render(["email": "example@example.com"])) == nil)
        library.setEnabled(true, for: "test_custom")
        let alias = root.appending(path: "alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: custom)
        library.reload()
        precondition(library.errors.contains(where: { $0.hasPrefix("alias") }))
        precondition((try? activate("alias")) == nil)
        try files.removeItem(at: custom.appending(path: "skill.md"))
        try files.createSymbolicLink(at: custom.appending(path: "skill.md"), withDestinationURL: documentsEdit)
        precondition((try? activate("test_custom")) == nil)
        library.reload()
        precondition(library.errors.contains(where: { $0.hasPrefix("test_custom") }))

        try checkComponents(in: library)
        try checkWeatherUpgrade(bundles: bundles, defaults: defaults)
        try checkRecipeUpgrade(bundles: bundles, defaults: defaults)

        try files.removeItem(at: root.appending(path: "game"))
        library.reload()
        precondition((try? activate("game")) == nil)

        if arguments.count > 2 {
            let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
            try files.createDirectory(at: output, withIntermediateDirectories: true)
            for id in ["astronomy", "converter", "diagram", "expenses", "quiz", "randomizer", "recipes", "trip"] {
                let card = try activate(id).render([:])
                try card.html.write(to: output.appending(path: id + ".html"), atomically: true, encoding: .utf8)
            }
            var daytime = weatherArgs
            daytime["is_day"] = true
            daytime["local_time"] = "2026-12-13T12:15"
            let weatherDay = try weather.render(daytime)
            for (name, artifact) in [("chart", chartArtifact), ("weather", weatherArtifact),
                                     ("weather-day", weatherDay), ("game", gameArtifact),
                                     ("beacons", beaconsArtifact), ("loom", loomArtifact)] {
                try artifact.html.write(to: output.appending(path: name + ".html"), atomically: true, encoding: .utf8)
            }
        }
        print("Skills smoke passed")
    }

    @MainActor
    private static func checkComponents(in library: SkillLibrary) throws {
        let files = FileManager.default
        let server = ["name": "local", "url": "https://example.com/mcp"]
        func write(_ id: String, _ fields: [String: Any], instructions: String? = nil, card: Bool = false) throws {
            let folder = library.directory.appending(path: id)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            var manifest: [String: Any] = ["title": id, "description": "Smoke"]
            manifest.merge(fields) { _, value in value }
            if card { try "<p>Example</p>".write(to: folder.appending(path: "card.html"), atomically: true, encoding: .utf8) }
            if let instructions { try instructions.write(to: folder.appending(path: "skill.md"), atomically: true, encoding: .utf8) }
            try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appending(path: "manifest.json"))
        }
        func activate(_ id: String) throws -> ActiveSkill {
            try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": id]))
        }
        try write("tools_only", ["tools": [["native": "weather"], ["native": "another_tool"]]])
        try write("mcp_only", ["servers": [server]])
        try write("instructions_only", [:], instructions: "Инструкции без карточки")
        try write("uses_only", ["uses": ["web_search"]])
        try write("card_only", ["artifact": ["tool": "render_smoke", "template": "card.html",
                                             "schema": ["type": "object"]]], card: true)
        try write("z_collision", ["artifact": ["tool": "render_smoke", "template": "card.html",
                                               "schema": ["type": "object"]]], card: true)
        try write("bad_server", ["tools": [["name": "ask_smoke", "description": "MCP", "server": "unknown",
                                           "tool": "ask", "schema": ["type": "object"]]]])
        try write("bad_self", ["tools": [["native": "another_tool", "render": "self"]]])
        try write("bad_duplicate", ["tools": [["native": "another_tool"], ["native": "another_tool"]]])
        try write("bad_reserved", ["tools": [["native": "load_tools"]]])
        try write("bad_system", ["artifact": ["tool": "kiwix_search", "template": "card.html",
                                             "schema": ["type": "object"]]], card: true)
        try write("bad_uses", ["uses": ["library_*"]])
        try write("bad_instant", ["tools": [["native": "another_tool", "render": "self"]],
                                  "artifact": ["tool": "render_instant", "template": "card.html", "instant": true,
                                               "schema": ["type": "object"]]], card: true)
        library.reload()
        let toolsOnly = try activate("tools_only")
        precondition(toolsOnly.instructions.isEmpty && toolsOnly.tools.count == 2 && library.isEnabled("weather"))
        let mcpOnly = try activate("mcp_only")
        precondition(mcpOnly.instructions.isEmpty && mcpOnly.tools.isEmpty && mcpOnly.servers.count == 1)
        let instructionsOnly = try activate("instructions_only")
        precondition(instructionsOnly.instructions == "Инструкции без карточки" && instructionsOnly.tool == nil)
        let usesOnly = try activate("uses_only")
        precondition(usesOnly.uses == ["web_search"] && usesOnly.instructions.isEmpty)
        precondition(library.canOpenCard("card_only"))
        for id in ["z_collision", "bad_server", "bad_self", "bad_duplicate",
                   "bad_reserved", "bad_system", "bad_uses", "bad_instant"] {
            precondition(!library.isEnabled(id) && library.errors.contains(where: { $0.hasPrefix(id + " ") }))
        }

        var draft = SkillDraft(title: "Свой навык", summary: "Описание", instructions: "Инструкции", source: .kiwix)
        draft.uses = ["web_search"]
        draft.cardSkillID = "randomizer"
        let id = try library.save(draft)
        let saved = try library.draft(for: id)
        let active = try activate(id)
        let textOnly = try library.activateTextOnly(id)
        precondition(saved.uses == draft.uses && saved.source == .kiwix)
        precondition(active.uses == saved.uses && active.source == .kiwix && textOnly.uses.isEmpty)
        precondition(library.skills.first(where: { $0.id == id })?.uses == ["web_search", "kiwix_search"])
        let cards = Set(library.reusableCards.map(\.id))
        precondition(Set(["card_only", "chart", "recipes", "trip", "expenses", "randomizer", "quiz"]).isSubset(of: cards))
        precondition(cards.isDisjoint(with: ["qr", "weather", "currency", "reminders", "beacons"]))
        precondition(active.renderer?.name == "render_randomizer" && active.instructions.contains("render_randomizer"))
        precondition(active.servers.isEmpty && active.tools.isEmpty && textOnly.renderer == nil)

        let dice: [String: Any] = ["mode": "dice", "count": 2, "sides": 6]
        let artifact = try active.render(dice)
        precondition(artifact.title == "Рандомайзер" && artifact.initialResult != nil)
        library.setEnabled(false, for: "randomizer")
        let fallback = try activate(id)
        precondition(fallback.renderer == nil && fallback.instructions.contains("недоступна"))
        precondition((try? active.render(dice)) == nil)
        precondition(library.reusableCards.contains(where: { $0.id == "randomizer" }))
        library.setEnabled(true, for: "randomizer")
        let reopened = try activate(id)
        precondition(reopened.renderer?.name == "render_randomizer")

        var edit = try library.draft(for: id)
        edit.cardSkillID = "chart"
        try library.save(edit)
        let chart = try activate(id)
        let plot = try chart.render(["title": "Покупки", "points": [["label": "Хлеб", "value": 55]]])
        precondition(chart.renderer?.name == "render_chart" && plot.title == "График")

        let file = library.directory.appending(path: ".authored/\(id).json")
        var old = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        old.removeValue(forKey: "uses")
        for (group, tools) in [("Курсы валют", ["exchange_rates"]),
                               ("Напоминания", ["reminder_list", "reminder_add", "reminder_edit"])] {
            old["source"] = group
            try JSONSerialization.data(withJSONObject: old).write(to: file)
            library.reload()
            let upgraded = try library.draft(for: id)
            precondition(upgraded.source == nil && upgraded.uses == tools)
            try library.save(upgraded)
            let restored = try activate(id)
            precondition(restored.source == nil && restored.uses == tools)
        }
    }

    @MainActor
    private static func checkRecipeUpgrade(bundles: URL, defaults: UserDefaults) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let target = root.appending(path: "recipes")
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: ".seeded-recipes"))

        let manifestURL = target.appending(path: "manifest.json")
        let cardURL = target.appending(path: "card.html")
        let instructionsURL = target.appending(path: "skill.md")
        let bundledManifestURL = bundles.appending(path: "recipes/manifest.json")
        let bundledManifest = try String(contentsOf: bundledManifestURL, encoding: .utf8)
        let oldManifest = bundledManifest.replacingOccurrences(
            of: "Поиск по названию или продуктам, варианты блюд, шаги и КБЖУ на порцию",
            with: "Поиск рецептов по названию или продуктам, шаги и КБЖУ на порцию"
        )
        try oldManifest.write(to: manifestURL, atomically: true, encoding: .utf8)
        let customCard = "<p>Моя карточка</p>"
        let customInstructions = "Мой рецепт"
        try customCard.write(to: cardURL, atomically: true, encoding: .utf8)
        try customInstructions.write(to: instructionsURL, atomically: true, encoding: .utf8)

        let library = SkillLibrary(directory: root, bundledDirectory: bundles, defaults: defaults)
        let upgraded = try String(contentsOf: manifestURL, encoding: .utf8)
        let retainedCard = try String(contentsOf: cardURL, encoding: .utf8)
        let retainedInstructions = try String(contentsOf: instructionsURL, encoding: .utf8)
        precondition(upgraded == bundledManifest && upgraded != oldManifest)
        precondition(retainedCard == customCard && retainedInstructions == customInstructions)
        let recipe = try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": "recipes"]))
        let artifact = try recipe.render(["dish": "гречка с котлетой", "servings": 3])
        precondition(artifact.html.contains(customCard))
    }

    @MainActor
    private static func checkWeatherUpgrade(bundles: URL, defaults: UserDefaults) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let target = root.appending(path: "weather")
        let backup = root.appending(path: ".backup-weather")
        try files.copyItem(at: bundles.appending(path: "weather"), to: backup)
        try files.createSymbolicLink(at: target, withDestinationURL: backup)
        try Data().write(to: root.appending(path: ".seeded-weather"))
        let backupManifest = backup.appending(path: "manifest.json")
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: backupManifest)) as! [String: Any]
        legacy.removeValue(forKey: "tools")
        legacy["description"] = "Локальное описание"
        let customManifest = try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys, .prettyPrinted])
        try customManifest.write(to: backupManifest)
        let instructionsURL = backup.appending(path: "skill.md")
        try "Сохранённые инструкции".write(to: instructionsURL, atomically: true, encoding: .utf8)

        let library = SkillLibrary(directory: root, bundledDirectory: bundles, defaults: defaults)
        let unmodified = try Data(contentsOf: backupManifest)
        precondition(!library.isEnabled("weather") && unmodified == customManifest)
        try files.removeItem(at: target)
        try files.moveItem(at: backup, to: target)
        let manifestURL = target.appending(path: "manifest.json")
        library.reload()
        let weather = try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": "weather"]))
        precondition(weather.tools.first?.name == "weather" && weather.renderer == nil)
        precondition(weather.instructions == "Сохранённые инструкции")
        let upgraded = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
        precondition(upgraded["description"] as? String == "Локальное описание")
        try customManifest.write(to: manifestURL)
        library.reload()
        precondition(library.skills.first(where: { $0.id == "weather" })?.tools.isEmpty == true)
    }
}
