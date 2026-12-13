import Foundation

struct SuperGemError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ModelFamily: String, Codable, CaseIterable, Sendable {
    case lfm, lfm3, gemma3, gemma4, qwen3, auto
}

struct Turn {
    let role: String
    var text: String
    var calls: [ToolCall] = []
    var callID: String? = nil
    var images: [Data] = []
    var reasoning: String = ""
}

struct Reply {
    let text: String
    var calls: [ToolCall] = []
    var reasoning: String = ""
}

enum ToolGroup: String, CaseIterable, Codable, Sendable {
    case kiwix = "Kiwix", files = "Документы", facts = "Память", web = "Веб-поиск"
    case reminders = "Напоминания", currency = "Курсы валют", mcp = "MCP"
    func includes(_ tool: ToolSpec) -> Bool {
        switch self {
        case .kiwix: tool.name == "kiwix_search"
        case .web: tool.name == "web_search"
        case .currency: tool.name == "exchange_rates"
        case .files: tool.name.hasPrefix("library_")
        case .facts: tool.name.hasPrefix("fact_")
        case .reminders: tool.name.hasPrefix("reminder_")
        case .mcp: tool.name.hasPrefix("mcp_")
        }
    }
}

struct ToolSpec {
    let name: String
    let summary: String
    let schema: [String: Any]
}

struct ToolCall {
    var id: String = UUID().uuidString
    let name: String
    let arguments: [String: Any]
}

struct SkillServer: Hashable {
    let name: String
    let url: URL
}

enum ThinkingSupport: String, Codable, Sendable {
    case none, toggle, always, effort
}

struct ModelCapabilities: Equatable, Sendable {
    var thinking: ThinkingSupport = .none
    var maxContext: Int? = nil
    var vision = false
    var details = ""
    var defaultTemperature: Float? = nil
}

struct LocalOptions: Sendable {
    var contextLimit = 8192
    var temperature: Float? = nil
    var projector: URL? = nil
    var onReasoning: @Sendable (String) -> Void = { _ in }
    var onUsage: @Sendable (Int) -> Void = { _ in }
    var autoCompact = false
    var maxOutputTokens: Int? = nil
    var onPrefill: @Sendable (Int, Int) -> Void = { _, _ in }
}

// The welcome screen only edits the composer. These strings are never used
// to detect intent, pin a skill, or alter the tool catalog.
enum ChatExample {
    static let weather = "Покажи прогноз погоды в Туле на ближайшие три дня."
    static let currency = "Покажи график курса USD к рублю за последние 30 дней по данным Банка России. В одной строке укажи последний курс и дату."
    static func game(_ title: String) -> String {
        "Запусти игру «\(title)» из моих навыков."
    }
}
