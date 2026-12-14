import Foundation

enum WeatherSkillTool {
    static let definition = NativeSkillDefinition(
        owner: "weather",
        spec: NativeSkillTools.spec("weather",
            "Погода и прогноз на 3 дня. city — город в именительном падеже, country_code — две буквы, если указана страна.",
            ["city"], optional: ["country_code"]),
        title: "Погода", network: true, privateRead: false, mutates: false
    )

    // The model can fix a place name. Transport errors and cancellations must
    // propagate normally and must never trigger a fresh tool invocation.
    struct WeatherInputError: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    static func run(_ arguments: [String: Any]) async throws -> SkillToolOutput {
        let city = try NativeSkillTools.requiredText(arguments["city"], field: "город")
        let countryCode = arguments["country_code"] as? String
        let location = try await weatherLocation(city: city, countryCode: countryCode)
        let latitude = location.latitude
        let longitude = location.longitude
        let weather = try await ToolHTTP.request("https://api.open-meteo.com/v1/forecast", query: [
            "latitude": String(latitude), "longitude": String(longitude), "timezone": "auto",
            "current": "temperature_2m,apparent_temperature,weather_code,relative_humidity_2m,wind_speed_10m,is_day",
            "daily": "temperature_2m_min,temperature_2m_max,weather_code,precipitation_probability_max",
            "forecast_days": "3"
        ])
        guard let current = weather["current"] as? [String: Any],
              let daily = weather["daily"] as? [String: Any], let dates = daily["time"] as? [String],
              let code = current["weather_code"] as? Int, let temperature = current["temperature_2m"] as? Double else {
            throw SuperGemError("Сервис погоды вернул неполные данные.")
        }
        func dailyValue(_ key: String, _ index: Int) -> Any {
            guard let values = daily[key] as? [Any], values.indices.contains(index) else { return NSNull() }
            return values[index]
        }
        let days: [[String: Any]] = dates.enumerated().map { index, date in
            let code = dailyValue("weather_code", index)
            return ["date": date, "min_c": dailyValue("temperature_2m_min", index),
                    "max_c": dailyValue("temperature_2m_max", index),
                    "weather_code": code, "condition": condition(code as? Int),
                    "precipitation_probability_pct": dailyValue("precipitation_probability_max", index)]
        }
        let data: [String: Any] = [
            "city": location.name, "country": location.country ?? "",
            "temperature_c": temperature, "feels_like_c": current["apparent_temperature"] ?? NSNull(),
            "condition": condition(code), "weather_code": code,
            "humidity_pct": current["relative_humidity_2m"] ?? NSNull(), "wind_kmh": current["wind_speed_10m"] ?? NSNull(),
            "is_day": (current["is_day"] as? Int) == 1, "local_time": current["time"] ?? "",
            "timezone": weather["timezone"] ?? "", "days": days
        ]
        let place = [location.name, location.country].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        return SkillToolOutput(text: try toolJSON(data), data: data, detail: place)
    }

    private struct WeatherLocation: Decodable, Sendable {
        let id: Int
        let name: String
        let country: String?
        let admin1: String?
        let latitude: Double
        let longitude: Double
        let feature_code: String?
        let population: Int?

        var fullName: String {
            [name, admin1, country].compactMap { $0 }.joined(separator: ", ")
        }
    }

    private struct WeatherLocations: Decodable {
        let results: [WeatherLocation]?
    }

    private static func weatherLocation(city: String, countryCode: String?) async throws -> WeatherLocation {
        let pieces = city.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard city.count <= 160, pieces.count <= 2, let first = pieces.first, !first.isEmpty else {
            throw WeatherInputError("Укажите город и, при необходимости, регион или страну после запятой.")
        }
        let name = first.replacingOccurrences(of: #"^(?:в|во|из)\s+"#, with: "",
                                               options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let qualifier = pieces.dropFirst().first ?? ""
        let geocodingQualifier = weatherCountryAlias(weatherNameKey(qualifier)) ?? qualifier
        let country = try weatherCountryCode(countryCode)
        let cyrillic = name.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil
        let direct = try await geocodeWeather(name, qualifier: geocodingQualifier, country: country)
        if !cyrillic, let location = direct.first { return location }
        let key = weatherNameKey(name)
        if let exact = direct.first(where: { weatherNameKey($0.name) == key }) { return exact }

        if cyrillic {
            let searches = weatherDeclensionSearches(key)
            let matches = try await withThrowingTaskGroup(of: [WeatherLocation].self) { group in
                for (prefix, names) in searches {
                    group.addTask {
                        try await geocodeWeather(prefix, qualifier: geocodingQualifier, country: country)
                            .filter { names.contains(weatherNameKey($0.name)) }
                    }
                }
                var candidates: [WeatherLocation] = []
                for try await locations in group { candidates.append(contentsOf: locations) }
                return candidates
            }
            let ranked = matches.sorted {
                let first = $0.population ?? 0
                let second = $1.population ?? 0
                return first == second ? $0.id < $1.id : first > second
            }
            if let best = ranked.first {
                // Multiple cities can share an inflected form. Only prefer a clearly dominant city.
                if let other = ranked.dropFirst().first(where: { $0.id != best.id }) {
                    let population = best.population ?? 0
                    if population < 10_000 || population / 10 < (other.population ?? 0) {
                        throw WeatherInputError("Подходят несколько городов: «\(best.fullName)» и «\(other.fullName)». Уточните название или регион.")
                    }
                }
                return best
            }
        }
        throw WeatherInputError("Город «\(city)» не найден. Укажите название в именительном падеже или уточните регион.")
    }

    private static func geocodeWeather(_ name: String, qualifier: String, country: String?) async throws -> [WeatherLocation] {
        var query = ["name": qualifier.isEmpty ? name : "\(name), \(qualifier)", "count": "30",
                     "language": "ru", "format": "json"]
        query["countryCode"] = country
        let url = try ToolHTTP.url("https://geocoding-api.open-meteo.com/v1/search", query: query)
        let data = try await ToolHTTP.data(url)
        return try (JSONDecoder().decode(WeatherLocations.self, from: data).results ?? [])
            .filter { $0.feature_code?.hasPrefix("PPL") == true }
    }

    private static func weatherCountryCode(_ value: String?) throws -> String? {
        let name = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return nil }
        let key = weatherNameKey(name)
        if let code = weatherCountryAlias(key) { return code }
        let russian = Locale(identifier: "ru")
        let english = Locale(identifier: "en")
        if let region = Locale.Region.isoRegions.first(where: { region in
            let code = region.identifier
            return code.count == 2 && (code.lowercased() == key ||
                russian.localizedString(forRegionCode: code).map(weatherNameKey) == key ||
                english.localizedString(forRegionCode: code).map(weatherNameKey) == key)
        }) {
            return region.identifier
        }
        throw WeatherInputError("Страна «\(name)» не распознана. Укажите её двухбуквенный код.")
    }

    private static func weatherCountryAlias(_ country: String) -> String? {
        switch country {
        case "рф", "россии", "российская федерация", "российской федерации", "russian federation": "RU"
        case "сша", "usa": "US"
        case "uk": "GB"
        default: nil
        }
    }

    private static func weatherNameKey(_ name: String) -> String {
        name.lowercased().precomposedStringWithCanonicalMapping.replacingOccurrences(of: "ё", with: "е")
    }

    private static func weatherDeclensionSearches(_ name: String) -> [String: Set<String>] {
        // Reverse common noun and adjective endings, then require a complete match against the API name.
        // Prefix searches batch possible endings. Open-Meteo treats two characters as an exact query.
        let endings: [(inflexion: String, nominative: [String])] = [
            ("ом", ["ый", "ой", "ое", ""]), ("ем", ["ий", "ее", "ь", "й", ""]),
            ("ой", ["ая", "а"]), ("ей", ["яя", "я", "ь"]), ("ого", ["ый", "ой", "ое"]),
            ("его", ["ий", "ее"]), ("ому", ["ый", "ой", "ое"]), ("ему", ["ий", "ее"]),
            ("ую", ["ая"]), ("юю", ["яя"]), ("ых", ["ые"]), ("их", ["ие"]),
            ("е", ["", "а", "я", "о", "ь", "й"]), ("и", ["а", "я", "ь"]),
            ("ы", ["а"]), ("у", ["а", "о", ""]), ("ю", ["я", "ь", "й"]),
            ("а", [""]), ("я", ["ь", "й"])
        ]
        let parts = name.replacingOccurrences(of: #"([ -])"#, with: "\n$1\n", options: .regularExpression)
            .split(separator: "\n").map(String.init)
        var variants: [(name: String, prefix: String?)] = [("", nil)]
        for part in parts {
            var endingsForPart: [(name: String, prefix: String?)] = [(part, nil)]
            for ending in endings where part.hasSuffix(ending.inflexion) {
                let stem = String(part.dropLast(ending.inflexion.count))
                guard stem.count >= 2 else { continue }
                endingsForPart.append(contentsOf: ending.nominative.map { (stem + $0, stem) })
            }
            variants = variants.flatMap { previous in
                endingsForPart.map { variant in
                    (previous.name + variant.name, previous.prefix ?? variant.prefix.map { previous.name + $0 })
                }
            }
            if variants.count > 256 { return [:] }
        }
        var searches: [String: Set<String>] = [:]
        for (variant, prefix) in variants {
            if let prefix, variant.count >= 2 { searches[prefix.count >= 3 ? prefix : variant, default: []].insert(variant) }
        }
        // Avoid partial disambiguation when an unusually complex name would require many queries.
        return searches.count <= 6 ? searches : [:]
    }

    private static func condition(_ code: Int?) -> String {
        switch code {
        case 0: return "Ясно"
        case 1: return "Преимущественно ясно"
        case 2: return "Переменная облачность"
        case 3: return "Пасмурно"
        case 45, 48: return "Туман"
        case 51, 53, 55: return "Морось"
        case 56, 57: return "Ледяная морось"
        case 61, 63, 65: return "Дождь"
        case 66, 67: return "Ледяной дождь"
        case 71, 73, 75, 77: return "Снег"
        case 80, 81, 82: return "Ливень"
        case 85, 86: return "Снегопад"
        case 95: return "Гроза"
        case 96, 99: return "Гроза с градом"
        default: return "Нет данных"
        }
    }
}
