import Foundation

enum PublicTools {
    // The model can fix a place name. Transport errors and cancellations must
    // propagate normally and must never trigger a fresh tool invocation.
    struct WeatherInputError: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    private static let searchResultLimit = 5

    static func search(_ query: String, langSearchKey: String?, braveKey: String?,
                       preferRussianDomains: Bool) async throws -> String {
        let provider: String
        let results: [[String: String]]
        var domainFilter: String?
        if let langSearchKey {
            provider = "LangSearch"
            let body = langSearchBody(query, preferRussianDomains: preferRussianDomains)
            let primary = try await langSearch(body, key: langSearchKey)
            if body["includeDomains"] != nil {
                if primary.isEmpty {
                    try Task.checkCancellation()
                    results = try await langSearch(langSearchBody(query, preferRussianDomains: false), key: langSearchKey)
                } else {
                    domainFilter = ".ru"
                    results = primary
                }
            } else {
                results = primary
            }
        } else if let braveKey {
            provider = "Brave Search"
            let response = try await request("https://api.search.brave.com/res/v1/web/search",
                                             query: ["q": query, "count": String(searchResultLimit), "extra_snippets": "true"],
                                             headers: ["X-Subscription-Token": braveKey])
            let web = response["web"] as? [String: Any]
            let rows = web?["results"] as? [[String: Any]] ?? []
            results = rows.compactMap {
                searchResult(url: $0["url"], title: $0["title"], snippet: $0["description"],
                             passages: $0["extra_snippets"])
            }
        } else {
            provider = "Wikipedia"
            let cyrillic = containsCyrillic(query)
            let primary = try await wikipedia(query, language: cyrillic ? "ru" : "en")
            results = primary.isEmpty ? try await wikipedia(query, language: cyrillic ? "en" : "ru") : primary
        }
        var seen = Set<String>()
        let unique = results.filter { item in item["url"].map { seen.insert($0).inserted } ?? false }
        var payload: [String: Any] = ["provider": provider, "query": query, "results": Array(unique.prefix(searchResultLimit))]
        payload["domain_filter"] = domainFilter
        return try toolJSON(payload)
    }

    static func langSearchBody(_ query: String, preferRussianDomains: Bool) -> [String: Any] {
        var body: [String: Any] = ["query": query, "count": searchResultLimit, "contents": ["highlights": true]]
        if preferRussianDomains, containsCyrillic(query),
           query.range(of: #"\bsite:\S"#, options: [.regularExpression, .caseInsensitive]) == nil {
            body["includeDomains"] = ["ru"]
        }
        return body
    }

    private static func containsCyrillic(_ query: String) -> Bool {
        query.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil
    }

    private static func langSearch(_ body: [String: Any], key: String) async throws -> [[String: String]] {
        let response = try await request("https://api.langsearch.com/v1/web-search",
                                         body: JSONSerialization.data(withJSONObject: body),
                                         headers: ["Authorization": "Bearer " + key])
        return try langSearchResults(response)
    }

    static func langSearchResults(_ response: [String: Any]) throws -> [[String: String]] {
        guard response["code"] as? Int == 200,
              let data = response["data"] as? [String: Any],
              let web = data["webPages"] as? [String: Any],
              let rows = web["value"] as? [[String: Any]] else {
            throw SuperGemError("LangSearch вернул неверный формат данных.")
        }
        return rows.compactMap {
            searchResult(url: $0["url"], title: $0["name"], snippet: $0["snippet"],
                         passages: $0["highlights"], published: $0["datePublished"])
        }
    }

    private static func wikipedia(_ query: String, language: String) async throws -> [[String: String]] {
        let domain = "\(language).wikipedia.org"
        let response = try await request("https://\(domain)/w/api.php", query: [
            "action": "query", "list": "search", "srsearch": query, "srlimit": String(searchResultLimit), "format": "json"
        ])
        if response["error"] != nil {
            throw SuperGemError("Википедия не смогла выполнить поиск.")
        }
        let query = response["query"] as? [String: Any]
        let results = query?["search"] as? [[String: Any]] ?? []
        return results.compactMap {
            guard let pageID = $0["pageid"] as? Int else { return nil }
            return searchResult(url: "https://\(domain)/?curid=\(pageID)", title: $0["title"], snippet: $0["snippet"])
        }
    }

    private static func searchResult(url: Any?, title: Any?, snippet: Any?, passages: Any? = nil,
                                     published: Any? = nil) -> [String: String]? {
        guard let address = url as? String, let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        let title = cleanSearchText(title as? String ?? "")
        let snippet = cleanSearchText(snippet as? String ?? "")
        let highlights = (passages as? [String] ?? []).map(cleanSearchText).filter { !$0.isEmpty }
        var excerpts: [String] = []
        let limit = 540
        var remaining = limit
        let candidates = Array(highlights.prefix(1)) + [snippet] + highlights.dropFirst()
        for text in candidates where !text.isEmpty {
            if excerpts.contains(where: { $0.localizedCaseInsensitiveContains(text) || text.localizedCaseInsensitiveContains($0) }) {
                continue
            }
            if !excerpts.isEmpty && text.count > remaining && remaining < 145 { continue }
            let excerpt = boundedExcerpt(text, limit: remaining)
            excerpts.append(excerpt)
            remaining -= excerpt.count + 1
            if excerpts.count == 2 || remaining <= 0 { break }
        }
        var row = ["title": title.isEmpty ? host : boundedExcerpt(title, limit: 180), "url": url.absoluteString,
                   "snippet": excerpts.joined(separator: "\n")]
        if let date = published as? String, !date.isEmpty { row["published"] = String(date.prefix(40)) }
        return row
    }

    private static func cleanSearchText(_ value: String) -> String {
        value.replacingOccurrences(of: #"<(?:br\b[^>]*|/p)>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func boundedExcerpt(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let prefix = String(text.prefix(limit))
        if let boundary = prefix.ranges(of: #/[.!?](?=\s+\p{Lu})/#).last,
           prefix.distance(from: prefix.startIndex, to: boundary.upperBound) >= limit / 3 {
            return String(prefix[..<boundary.upperBound])
        }
        let wordBoundary = prefix.lastIndex(where: \.isWhitespace) ?? prefix.index(before: prefix.endIndex)
        return String(prefix[..<wordBoundary]) + "…"
    }

    static func weather(city: String, countryCode: String?) async throws -> String {
        let location = try await weatherLocation(city: city, countryCode: countryCode)
        let latitude = location.latitude
        let longitude = location.longitude
        let weather = try await request("https://api.open-meteo.com/v1/forecast", query: [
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
        return try toolJSON([
            "city": location.name, "country": location.country ?? "",
            "temperature_c": temperature, "feels_like_c": current["apparent_temperature"] ?? NSNull(),
            "condition": condition(code), "weather_code": code,
            "humidity_pct": current["relative_humidity_2m"] ?? NSNull(), "wind_kmh": current["wind_speed_10m"] ?? NSNull(),
            "is_day": (current["is_day"] as? Int) == 1, "local_time": current["time"] ?? "",
            "timezone": weather["timezone"] ?? "", "days": days
        ])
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
        let data = try await requestData("https://geocoding-api.open-meteo.com/v1/search", query: query)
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

    private static func request(_ address: String, query: [String: String] = [:], body: Data? = nil,
                                headers: [String: String] = [:]) async throws -> [String: Any] {
        let data = try await requestData(address, query: query, body: body, headers: headers)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SuperGemError("Сервис вернул неверный формат данных.")
        }
        return json
    }

    private static func requestData(_ address: String, query: [String: String], body: Data? = nil,
                                    headers: [String: String] = [:]) async throws -> Data {
        var components = URLComponents(string: address)
        if !query.isEmpty {
            components?.queryItems = query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw SuperGemError("Некорректный адрес сервиса.") }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("SuperGem/1.0 (iOS app)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let options = URLSessionConfiguration.ephemeral
        options.timeoutIntervalForResource = 20
        let session = URLSession(configuration: options, delegate: ToolNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw SuperGemError("Сервис \(url.host ?? "") вернул HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        return data
    }
}

struct CurrencyHistory: Sendable {
    struct Point: Equatable, Sendable {
        let label: String
        let value: Double
    }

    private static let ids = ["USD": "R01235", "EUR": "R01239", "CNY": "R01375"]
    static let supported = ["USD", "EUR", "CNY"]

    let code: String
    let sourceURL: URL
    let points: [Point]

    var chart: [String: Any] {
        ["title": "\(code)/RUB · ЦБ РФ", "unit": "₽",
         "points": points.map { ["label": $0.label, "value": $0.value] }]
    }

    var rateSeries: String {
        let style = FloatingPointFormatStyle<Double>.number
            .precision(.fractionLength(2)).rounded(rule: .toNearestOrAwayFromZero)
            .locale(Locale(identifier: "ru_RU"))
        let quotes = points.map { "\($0.label) — \($0.value.formatted(style))" }
        return "Банк России, рублей за 1 \(code) с округлением до сотых. " + quotes.joined(separator: ", ")
    }

    static func fetch(code rawCode: String, days: Int = 30) async throws -> Self {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let id = ids[code] else { throw SuperGemError("Доступные валюты: \(supported.joined(separator: ", ")).") }
        guard (1...90).contains(days) else { throw SuperGemError("Период курса должен быть от 1 до 90 дней.") }
        try Task.checkCancellation()

        let format = dateFormat("dd/MM/yyyy")
        let today = format.calendar.startOfDay(for: Date())
        guard let first = format.calendar.date(byAdding: .day, value: 1 - days, to: today) else {
            throw SuperGemError("Не удалось вычислить период курса.")
        }
        let query = [
            "date_req1": format.string(from: first),
            "date_req2": format.string(from: today),
            "VAL_NM_RQ": id
        ]
        let (source, data) = try await PublicTools.currencyData(query)
        try Task.checkCancellation()
        return try parse(data, code: code, sourceURL: source)
    }

    static func parse(_ data: Data, code: String, sourceURL: URL) throws -> Self {
        guard let id = ids[code] else { throw SuperGemError("Неизвестный код валюты.") }
        let reader = CurrencyXMLReader(id: id)
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), reader.validRoot else {
            throw SuperGemError("Банк России вернул некорректные данные о курсе.")
        }
        guard !reader.records.isEmpty else {
            throw SuperGemError("Банк России не опубликовал курс \(code) за этот период.")
        }

        let format = dateFormat("dd.MM.yyyy")
        var dates = Set<Date>()
        let points = try reader.records.map { record in
            guard record.id == id, let date = format.date(from: record.label),
                  format.string(from: date) == record.label, dates.insert(date).inserted,
                  let nominal = Int(record.nominal.trimmingCharacters(in: .whitespacesAndNewlines)), nominal > 0,
                  let quote = Double(record.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: ",", with: ".")), quote.isFinite, quote > 0 else {
                throw SuperGemError("Банк России вернул некорректную запись курса.")
            }
            return (date, Point(label: record.label, value: quote / Double(nominal)))
        }.sorted { $0.0 < $1.0 }.map { $0.1 }
        return Self(code: code, sourceURL: sourceURL, points: points)
    }

    private static func dateFormat(_ pattern: String) -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(identifier: "Europe/Moscow")!
        format.dateFormat = pattern
        return format
    }
}

private extension PublicTools {
    static func currencyData(_ query: [String: String]) async throws -> (URL, Data) {
        let address = "https://www.cbr.ru/scripts/XML_dynamic.asp"
        var components = URLComponents(string: address)
        components?.queryItems = query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else { throw SuperGemError("Не удалось построить адрес Банка России.") }
        let data = try await requestData(address, query: query, headers: ["Accept": "application/xml, text/xml"])
        return (url, data)
    }
}

private final class CurrencyXMLReader: NSObject, XMLParserDelegate {
    struct Record {
        let id: String
        let label: String
        var nominal = ""
        var value = ""
    }

    private let id: String
    private var path: [String] = []
    private var record: Record?
    private(set) var validRoot = false
    private(set) var records: [Record] = []

    init(id: String) { self.id = id }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        path.append(elementName)
        if path.count == 1 {
            validRoot = elementName == "ValCurs" && attributeDict["ID"] == id
        } else if path == ["ValCurs", "Record"] {
            record = Record(id: attributeDict["Id"] ?? "", label: attributeDict["Date"] ?? "")
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        switch path {
        case ["ValCurs", "Record", "Nominal"]: record?.nominal += string
        case ["ValCurs", "Record", "Value"]: record?.value += string
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if path == ["ValCurs", "Record"], let record {
            records.append(record)
            self.record = nil
        }
        path.removeLast()
    }
}
