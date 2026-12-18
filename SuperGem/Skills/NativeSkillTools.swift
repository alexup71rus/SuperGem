import Foundation

struct NativeSkillDefinition {
    let owner: String
    let spec: ToolSpec
    let title: String
    let network: Bool
    let privateRead: Bool
    let mutates: Bool

    static let weather = Self(
        owner: "weather",
        spec: .object("weather",
            "Погода и прогноз на 3 дня. Если город неизвестен, спроси его у пользователя. Как только город известен, вызови weather с city в именительном падеже. country_code необязателен. Передай две буквы страны только если пользователь её указал.",
            ["city"], optional: ["country_code"]),
        title: "Погода", network: true, privateRead: false, mutates: false
    )

    static let currencies = ["USD", "EUR", "CNY"]

    static let exchangeRates = Self(
        owner: "currency",
        spec: ToolSpec(name: "exchange_rates",
            summary: "Курс валюты к рублю по данным Банка России с графиком. days — 1–90, по умолчанию 30.",
            schema: [
                "type": "object", "additionalProperties": false, "required": ["currency"],
                "properties": [
                    "currency": ["type": "string", "enum": currencies],
                    "days": ["type": "integer", "minimum": 1, "maximum": 90]
                ] as [String: [String: Any]]
            ]),
        title: "Курс валюты · Банк России", network: true, privateRead: false, mutates: false
    )

    static let reminderList = Self(
        owner: "reminders",
        spec: .object("reminder_list", "Показать напоминания SuperGem."),
        title: "Список напоминаний", network: false, privateRead: true, mutates: false
    )
    static let reminderAdd = Self(
        owner: "reminders",
        spec: .object("reminder_add", "Создать напоминание. Срок в ISO 8601 с часовым поясом.",
            ["title"], optional: ["due_at", "notes"], needsMessageTimes: true),
        title: "Создать напоминание", network: false, privateRead: false, mutates: true
    )
    static let reminderEdit = Self(
        owner: "reminders",
        spec: .object("reminder_edit", "Изменить напоминание SuperGem по ID. Пустой срок убирает дату.",
            ["id"], optional: ["title", "due_at", "notes", "completed"], typed: ["completed": "boolean"],
            needsMessageTimes: true),
        title: "Изменить напоминание", network: false, privateRead: true, mutates: true
    )
}

#if !SUPERGEM_STUDIO
@MainActor
final class NativeSkillTools {
    typealias Operation = @MainActor ([String: Any]) async throws -> SkillToolOutput

    private struct Provider {
        let definition: NativeSkillDefinition
        let run: @MainActor (NativeSkillTools, [String: Any]) async throws -> SkillToolOutput
    }

    private nonisolated static let providers: [String: Provider] = {
        let entries = [
            Provider(definition: WeatherSkillTool.definition) { try await $0.weather($1) },
            Provider(definition: CurrencySkillTool.definition) { try await $0.currency($1) },
            Provider(definition: ReminderSkillTools.listDefinition) { tools, _ in try await tools.reminders.list() },
            Provider(definition: ReminderSkillTools.addDefinition) { try await $0.reminders.save(isNew: true, args: $1) },
            Provider(definition: ReminderSkillTools.editDefinition) { try await $0.reminders.save(isNew: false, args: $1) }
        ]
        return Dictionary(uniqueKeysWithValues: entries.map { ($0.definition.spec.name, $0) })
    }()

    nonisolated static let definitions = providers.mapValues(\.definition)

    private let weather: Operation
    private let currency: Operation
    private let reminders: ReminderSkillTools

    init(defaults: UserDefaults, weather: @escaping Operation = WeatherSkillTool.run,
         currency: @escaping Operation = CurrencySkillTool.run) {
        self.weather = weather
        self.currency = currency
        self.reminders = ReminderSkillTools(defaults: defaults)
    }

    func run(_ call: ToolCall) async throws -> SkillToolOutput {
        guard let provider = Self.providers[call.name] else {
            throw SuperGemError("Инструмент навыка недоступен.")
        }
        try SkillSchema.validate(call.arguments, against: provider.definition.spec.schema, path: call.name)
        try Task.checkCancellation()
        return try await provider.run(self, call.arguments)
    }

    nonisolated static func requiredText(_ value: Any?, field: String) throws -> String {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SuperGemError("Заполните поле «\(field)».") }
        return text
    }
}
#endif
