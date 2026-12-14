import Foundation

struct NativeSkillDefinition {
    let owner: String
    let spec: ToolSpec
    let title: String
    let network: Bool
    let privateRead: Bool
    let mutates: Bool
}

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

    nonisolated static func spec(_ name: String, _ summary: String, _ required: [String] = [],
                                 optional: [String] = [], typed: [String: String] = [:],
                                 needsMessageTimes: Bool = false) -> ToolSpec {
        let properties = Dictionary(uniqueKeysWithValues: (required + optional).map { ($0, ["type": typed[$0] ?? "string"]) })
        return ToolSpec(name: name, summary: summary, schema: [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false
        ], needsMessageTimes: needsMessageTimes)
    }

    nonisolated static func requiredText(_ value: Any?, field: String) throws -> String {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SuperGemError("Заполните поле «\(field)».") }
        return text
    }
}
