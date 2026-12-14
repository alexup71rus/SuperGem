import Foundation

struct SuperGemError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ModelFamily: String, Codable, CaseIterable, Sendable {
    case lfm, lfm3, gemma3, gemma4, qwen3, qwen35, auto

    static func qwen35Temperature(thinking: Bool) -> Float {
        thinking ? 1 : 0.7
    }
}

struct Turn: Codable {
    let role: String
    var text: String
    var calls: [ToolCall] = []
    var callID: String? = nil
    var images: [Data] = []
    var reasoning: String = ""
    var sentAt: Date?
    // Names exposed by a successful local loader. Never infer these from
    // tool output. The current allowlist supplies the actual definitions.
    var introducedTools: [String]?
}

struct Reply {
    let text: String
    var calls: [ToolCall] = []
    var reasoning: String = ""
}

enum ToolGroup: String, CaseIterable, Codable, Sendable {
    case kiwix = "Kiwix", files = "Документы", facts = "Память", web = "Веб-поиск"
    case mcp = "MCP"

    var toolNames: [String] {
        switch self {
        case .kiwix: ["kiwix_search"]
        case .web: ["web_search"]
        case .files: ["library_list", "library_read", "library_search"]
        case .facts: ["fact_search", "fact_add", "fact_update", "fact_delete"]
        case .mcp: ["mcp_list", "mcp_call"]
        }
    }

    func includes(_ tool: ToolSpec) -> Bool { toolNames.contains(tool.name) }
}

struct ToolSpec {
    let name: String
    let summary: String
    let schema: [String: Any]
    var needsMessageTimes = false
}

struct ToolCall {
    var id: String = UUID().uuidString
    let name: String
    let arguments: [String: Any]
}

extension ToolCall: Codable {
    private enum CodingKeys: String, CodingKey { case id, name, arguments }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        let data = try fields.decode(Data.self, forKey: .arguments)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingError.dataCorruptedError(forKey: .arguments, in: fields, debugDescription: "Expected a JSON object")
        }
        arguments = object
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encode(JSONSerialization.data(withJSONObject: arguments), forKey: .arguments)
    }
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
    var contextLimit = 4096
    var temperature: Float? = nil
    var projector: URL? = nil
    var onReasoning: @Sendable (String) -> Void = { _ in }
    var onUsage: @Sendable (Int) -> Void = { _ in }
    var autoCompact = false
    var maxOutputTokens: Int? = nil
    var onPrefill: @Sendable (Int, Int) -> Void = { _, _ in }
    var onLoad: @Sendable () -> Void = {}
    var onContext: @Sendable (ContextUsage) -> Void = { _ in }

    // Both runtimes renew the lease after a request. Backgrounding by itself
    // does not invalidate the model or the conversation.
    static func idleMinutes(for contextLimit: Int) -> Int {
        let tokens = min(16_384, max(4096, contextLimit))
        return (tokens * 5 + 2048) / 4096
    }
}

struct ContextUsage: Sendable {
    let tokens: Int
    let limit: Int

    var hardInputLimit: Int { limit - min(384, limit / 4) }
    var softInputLimit: Int { limit * 4 / 5 }
}

// The welcome screen only edits the composer. These strings are never used
// to detect intent, pin a skill, or alter the tool catalog.
enum ChatExample {
    static func game(_ title: String) -> String {
        "Запусти игру «\(title)» из моих навыков."
    }
}
