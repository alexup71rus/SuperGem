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
        let library = SkillLibrary(directory: root, bundledDirectory: bundles, defaults: defaults)

        precondition(library.skills.map(\.id) == ["astronomy", "beacons", "chart", "converter", "diagram", "expenses", "game", "loom",
                                                     "qr", "quiz", "randomizer", "recipes", "trip", "weather"], "\(library.errors)")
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
        precondition(chart.tool?.name == "render_chart")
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

        let weather = try activate("weather")
        precondition(weather.tool?.name == "render_weather")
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
        "artifact":{"tool":"render_example","template":"view.html","schema":{"type":"object","required":["email"],
        "additionalProperties":false,"properties":{"email":{"type":"string","maxLength":40}}}}}
        """.write(to: custom.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
        try "Инструкция".write(to: custom.appending(path: "skill.md"), atomically: true, encoding: .utf8)
        try "<p>Example</p>".write(to: custom.appending(path: "view.html"), atomically: true, encoding: .utf8)
        library.reload()
        let active = try activate("test_custom")
        precondition(active.servers.first?.url.absoluteString == "https://example.com/mcp")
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
}
