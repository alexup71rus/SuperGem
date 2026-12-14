import Foundation

enum CurrencySkillTool {
    static let definition = NativeSkillDefinition(
        owner: "currency",
        spec: ToolSpec(name: "exchange_rates",
            summary: "Курс валюты к рублю по данным Банка России с графиком. days — 1–90, по умолчанию 30.",
            schema: [
                "type": "object", "additionalProperties": false, "required": ["currency"],
                "properties": [
                    "currency": ["type": "string", "enum": CurrencyHistory.supported],
                    "days": ["type": "integer", "minimum": 1, "maximum": 90]
                ] as [String: [String: Any]]
            ]),
        title: "Курс валюты · Банк России", network: true, privateRead: false, mutates: false
    )

    static func run(_ arguments: [String: Any]) async throws -> SkillToolOutput {
        let code = try NativeSkillTools.requiredText(arguments["currency"], field: "валюта")
        let history = try await CurrencyHistory.fetch(code: code, days: arguments["days"] as? Int ?? 30)
        return SkillToolOutput(text: history.rateSeries, data: history.chart, source: history.sourceURL)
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
        let source = try ToolHTTP.url("https://www.cbr.ru/scripts/XML_dynamic.asp", query: query)
        let data = try await ToolHTTP.data(source, headers: ["Accept": "application/xml, text/xml"])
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
