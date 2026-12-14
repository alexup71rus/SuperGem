import Foundation

// A question is a gap in an actual article. The correct answer and the
// explanation come from the same excerpt, without a second model pass.
struct QuizDeck: Sendable {
    struct Article: Sendable {
        let title: String
        let text: String
        let archive: String
    }

    struct Question: Sendable {
        let question: String
        let options: [String]
        let correctIndex: Int
        let explanation: String
        let source: String
        var payload: [String: Any] {
            ["question": question, "options": options, "correctIndex": correctIndex,
             "explanation": explanation, "source": source]
        }
    }

    var questions: [Question] = []
    var notice: String?

    static func make(articles: [Article], alternatives: [String] = []) -> Self {
        var seen = Set<String>()
        let usable = articles.filter {
            $0.text.count >= 48 && (2...72).contains($0.title.count) && seen.insert($0.title.lowercased()).inserted
        }
        let choices = usable.map(\.title) + alternatives.filter {
            (2...72).contains($0.count) && seen.insert($0.lowercased()).inserted
        }
        var questions: [Question] = []
        var numbers: [Question] = []
        for article in usable {
            let paragraph = article.text.split(separator: "\n").first.map(String.init) ?? ""
            let lead = shortened(paragraph, limit: 195)
            let base = article.title.components(separatedBy: " (").first ?? article.title
            let clue = lead.replacingOccurrences(of: base, with: "…",
                options: [.caseInsensitive, .diacriticInsensitive])
            let variants = choices.filter { $0 != article.title && !clue.localizedStandardContains($0) }
            let source = article.title + " · " + article.archive
            if clue.count >= 34, variants.count >= 2 {
                let options = ([article.title] + variants.shuffled().prefix(3)).shuffled()
                questions.append(Question(question: "Из какой статьи отрывок?\n" + clue, options: options,
                                          correctIndex: options.firstIndex(of: article.title)!,
                                          explanation: lead, source: source))
            }
            if usable.count < 6 {
                numbers += numberGaps(article, source: source)
            }
        }
        questions = Array((questions + numbers.shuffled()).prefix(8)).shuffled()
        return QuizDeck(questions: questions,
                        notice: questions.isEmpty ? "В выбранных архивах не хватило материала для вопросов." : nil)
    }

    private static func shortened(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let prefix = text.prefix(limit)
        let end = prefix.lastIndex(of: " ") ?? prefix.endIndex
        return String(prefix[..<end]) + "…"
    }

    private static func numberGaps(_ article: Article, source: String) -> [Question] {
        var output: [Question] = []
        let pattern = #/\b[1-9][0-9]{2,3}\b(?![.,]\d)/#
        for line in article.text.split(separator: "\n").map(String.init) {
            let quote = shortened(line, limit: 180)
            guard !quote.hasSuffix("…") || quote.count > 80 else { continue }
            for match in quote.matches(of: pattern) {
                guard let number = Int(match.output),
                      !quote[..<match.range.lowerBound].hasSuffix("."),
                      !quote[..<match.range.lowerBound].hasSuffix(","),
                      quote.ranges(of: String(number)).count == 1 else { continue }
                let distractors = [-10, -5, -1, 1, 5, 10].map { String(number + $0) }
                    .filter { !quote.contains($0) }.shuffled()
                guard distractors.count >= 3 else { continue }
                let choices = ([String(number)] + distractors.prefix(3)).shuffled()
                let gap = quote.replacingCharacters(in: match.range, with: "___")
                output.append(Question(question: "«" + article.title + "». Какое число пропущено?\n" + gap,
                                       options: choices, correctIndex: choices.firstIndex(of: String(number))!,
                                       explanation: quote, source: source))
                if output.count == 4 { return output }
                break
            }
        }
        return output
    }
}
