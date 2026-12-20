import Foundation
import CryptoKit

/// Only addresses typed in this turn are candidates. Never follow a URL supplied
/// by the model, a retrieved page, an attachment, or an earlier conversation.
struct ArticleLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let urls: [URL]
    let request: String

    init(_ text: String) {
        let input = text.replacingOccurrences(of: #"\:"#, with: ":").replacingOccurrences(of: #"\/"#, with: "/")
        var found: [URL] = []
        var prompt = input
        let matches = Self.detector?.matches(in: input, range: NSRange(input.startIndex..., in: input)) ?? []
        for match in matches.reversed() {
            guard let range = Range(match.range, in: input),
                  let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  input[range].lowercased().hasPrefix("http") else { continue }
            prompt.replaceSubrange(range, with: " ")
            // NSDataDetector can treat the question mark ending a sentence
            // as an empty query. Never trim a real query or its last character.
            let address: URL
            if url.query == "", url.absoluteString.hasSuffix("?"),
               range.upperBound == input.endIndex, input[..<range.lowerBound].contains(where: \.isLetter),
               let plain = URL(string: String(url.absoluteString.dropLast())) {
                address = plain
            } else {
                address = url
            }
            if !found.contains(address) { found.append(address) }
        }
        urls = found.reversed()
        request = prompt.lowercased()
    }

    /// An explicit, single-page reading task can be dispatched before inference.
    /// A link on its own or a request to store a link isn't a request to open it.
    var direct: URL? {
        guard urls.count == 1, !forbidsReading,
              request.range(of: #"\b(?:прочита[йт]\w*|перескаж\w*|перевед\w*|суммариз\w*|резюмиру\w*|выжимк\w*|кратк\w* содержание|разбер\w*|о ч[её]м|что (?:здесь|там|в статье|по ссылке)|read|summari[sz]e|translate|tldr|tl;dr)\b"#, options: .regularExpression) != nil
        else { return nil }
        return urls.first
    }

    var forbidsReading: Bool {
        request.range(of: #"\b(?:не (?:надо |нужно |стоит )?(?:открыва|открыт|чита|прочита|переход|заход|загружа|ходи|используй интернет|лезь)|без (?:перехода|интернета|открытия)|do not (?:open|read|visit|fetch)|don['’]t (?:open|read|visit|fetch))"#, options: .regularExpression) != nil
    }

    func resolve(_ argument: String) throws -> URL {
        guard !forbidsReading, let url = urls.first(where: { $0.absoluteString == argument }) else {
            throw SuperGemError("Можно прочитать только ссылку из текущего сообщения пользователя.")
        }
        return url
    }
}

/// Rules shared by the device and Studio. A loader belongs to the current
/// request, except for the activation that owns a still-live card.
enum ChatReplay {
    static func retains(_ name: String, live: Bool, keepListing: Bool = false) -> Bool {
        (keepListing || name != SkillCatalogSpecs.listingName) && name != ToolSpec.loaderName &&
            (name != ToolSpec.activationName || live)
    }

    static func resultBudget(count: Int, brief: Bool) -> Int {
        count == 0 ? 0 : (brief ? 1024 : 4800) / count
    }

    static func excerpt(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let value = String(decoding: text.utf8.prefix(bytes), as: UTF8.self).drop(while: { $0.isWhitespace })
        let trimmed = value.last == "�" ? value.dropLast() : value
        if let end = trimmed.lastIndex(where: \.isWhitespace), trimmed[..<end].utf8.count >= bytes / 2 {
            return String(trimmed[..<end]) + "…"
        }
        return String(trimmed) + "…"
    }

    // Compare *inputs*, not a saved response, model name or mutable call IDs.
    // No transcript, intermediate thought, media or assembled prompt is logged.
    static func fingerprint(_ prompt: [Turn], tools: [ToolSpec]) -> Data? {
        let turns = Turn.withTimeContext(prompt, preciseForLatest: tools.contains(where: \.needsMessageTimes), keepRequestTimes: true)
        let input: [[Any]] = turns.map { turn in
            [turn.role, turn.text, turn.calls.map { [$0.name, $0.arguments] as [Any] }, turn.introducedTools ?? []]
        }
        let menu: [[Any]] = tools.map { [$0.name, $0.summary, $0.schema, $0.needsMessageTimes] }
        guard let data = try? JSONSerialization.data(withJSONObject: [input, menu], options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return Data(SHA256.hash(data: data))
    }
}

/// Sparse routing facts about one accepted step. No prompts, private skill
/// instructions, provider keys, repair text, chat summaries or reasoning.
struct ChatGeneration: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case model, automatic, repair }
    var source: Source
    var historyCount: Int?
    var liveCardDepth: Int?
    var briefBeforeDepth: Int?
    var categories: [String]?
    var wikiSearch: Bool?
    var systemSkills: [String]?
    var indexedSkills: [String]?
    var thinking: Bool?
    var contextLimit: Int?
    var fingerprint: Data?

    init(_ source: Source) { self.source = source }

    mutating func recordMenu(_ tools: [ToolSpec]) {
        for tool in tools {
            if tool.name == ToolSpec.loaderName {
                let properties = tool.schema["properties"] as? [String: [String: Any]]
                categories = properties?[ChatToolCatalog.categoryArgument]?["enum"] as? [String]
            } else if tool.name == "web_search" && tool.summary == CoreToolSpecs.webSearch(hasSearchProvider: false).summary {
                wikiSearch = true
            }
        }
    }
}
