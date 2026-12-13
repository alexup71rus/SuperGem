import Foundation

struct ZIMInfo: Sendable {
    let title: String
    let hasFullText: Bool
}

struct ZIMHit: Sendable {
    let title: String
    let path: String
    let text: String
    let matchesQuestionTitle: Bool
}

enum ZIMReader {
    private static let questionWords: Set<String> = [
        "какая", "какие", "какой", "какое", "какова", "каков", "кто", "что", "где", "когда", "сколько"
    ]

    static func inspect(_ url: URL) throws -> ZIMInfo {
        let archive = try SGZIMBridge.inspect(url)
        let title = archive.title.isEmpty ? url.deletingPathExtension().lastPathComponent : archive.title
        return ZIMInfo(title: title, hasFullText: archive.hasFullText)
    }

    static func search(_ url: URL, query: String, question: String? = nil, limit: Int) throws -> [ZIMHit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, limit > 0 else { return [] }
        if let question, let questionScript = script(of: question), let queryScript = script(of: query),
           questionScript != queryScript, let hit = questionTitleHit(url, question: question) {
            return [ZIMHit(title: hit.title, path: hit.path, text: hit.text, matchesQuestionTitle: true)]
        }
        var words = query.split(whereSeparator: \.isWhitespace)
        if words.count >= 3, let first = words.first, first.count == 1, first.first?.isLowercase == true {
            words.removeFirst()
        }
        var matches: [SGZIMSearchHit]
        if words.count >= 3, let first = words.first, questionWords.contains(first.lowercased()) {
            // The index combines terms with AND. Start with the subject and requested fact.
            let keywords = words.dropFirst()
            matches = try SGZIMBridge.search(url, query: keywords.joined(separator: " "), limit: limit)
            if matches.isEmpty, keywords.count > 2 {
                matches = try SGZIMBridge.search(url, query: keywords.dropFirst().joined(separator: " "), limit: limit)
            }
        } else {
            matches = try SGZIMBridge.search(url, query: words.joined(separator: " "), limit: limit)
        }
        // A model sometimes adds qualifiers absent from an otherwise exact title.
        // Narrow the query only if the shortened phrase itself names an article.
        if matches.isEmpty, words.count >= 2 {
            for length in (1...min(3, words.count - 1)).reversed() {
                let phrase = words.prefix(length).joined(separator: " ")
                let hits = try SGZIMBridge.search(url, query: phrase, limit: limit)
                matches = hits.filter { $0.title.localizedCaseInsensitiveCompare(phrase) == .orderedSame }
                if !matches.isEmpty { break }
            }
        }
        if let title = recoveredTitle(url, query: query, question: question, matches: matches),
           matches.first?.title != title,
           let hits = try? SGZIMBridge.search(url, query: title, limit: limit) {
            let corrected = hits.filter { $0.title == title }
            if !corrected.isEmpty { matches = corrected }
        }
        return matches.map {
            ZIMHit(title: $0.title, path: $0.path, text: $0.text, matchesQuestionTitle: false)
        }
    }

    private static func titleWords(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    static func matchesTitle(_ title: String, terms: [Substring]) -> Bool {
        let words = titleWords(title)
        guard !words.isEmpty, title.count >= 4, words.count <= terms.count else { return false }
        if words.count == 1 { return terms.contains(words[0]) }
        return (0...(terms.count - words.count)).contains { offset in
            zip(words, terms.dropFirst(offset)).allSatisfy(inflectedMatch)
        }
    }

    private static func inflectedMatch(_ word: Substring, _ term: Substring) -> Bool {
        if word == term { return true }
        let common = word.commonPrefix(with: term).count
        return common >= 4 && max(word.count, term.count) - common <= 2
    }

    private enum Script {
        case cyrillic, latin
    }

    private static func script(of text: String) -> Script? {
        let words = titleWords(String(text.prefix(512))).filter { $0 != "kiwix" }.joined(separator: " ")
        let cyrillic = words.range(of: "\\p{Cyrillic}", options: .regularExpression) != nil
        let latin = words.range(of: "\\p{Latin}", options: .regularExpression) != nil
        if cyrillic && !latin { return .cyrillic }
        if latin && !cyrillic { return .latin }
        return nil
    }

    private static func questionTitleHit(_ url: URL, question: String) -> ZIMHit? {
        let question = String(question.prefix(512))
        let words = question.split { !$0.isLetter && !$0.isNumber }
        let terms = titleWords(question)
        // A single title word needs evidence that the question names it.
        // Ignore the opening word, where capitalization is usually grammatical.
        let names = words.dropFirst().filter { $0.count >= 4 && $0.first?.isUppercase == true }
            .map { $0.lowercased()[...] }.filter { $0 != "kiwix" }
        func namesTitle(_ title: String) -> Bool {
            let titleTerms = titleWords(title)
            if titleTerms.count == 1 {
                return names.contains { inflectedMatch(titleTerms[0], $0) }
            }
            return matchesTitle(title, terms: terms)
        }
        if let hits = try? search(url, query: question, limit: 8),
           let hit = hits.first(where: { !$0.text.isEmpty && namesTitle($0.title) }) {
            return hit
        }
        let prefixes = names.prefix(4).map { String($0.prefix(max(4, $0.count - 2))) }
        guard !prefixes.isEmpty, let titles = try? SGZIMBridge.suggestTitles(url, prefixes: prefixes) else { return nil }
        let candidates = titles.filter(namesTitle)
        guard candidates.count == 1, let title = candidates.first,
              let hits = try? search(url, query: title, limit: 4) else { return nil }
        return hits.first { !$0.text.isEmpty && $0.title == title }
    }

    private static func oneLetterApart(_ lhs: Substring, _ rhs: Substring) -> Bool {
        guard min(lhs.count, rhs.count) >= 5, abs(lhs.count - rhs.count) <= 1,
              lhs.allSatisfy(\.isLetter), rhs.allSatisfy(\.isLetter) else { return false }
        let shared = lhs.commonPrefix(with: rhs).count
        let left = lhs.dropFirst(shared)
        let right = rhs.dropFirst(shared)
        if left.count == right.count { return !left.isEmpty && left.dropFirst() == right.dropFirst() }
        return left.count > right.count ? left.dropFirst() == right : left == right.dropFirst()
    }

    private static func recoveredTitle(_ url: URL, query: String, question: String?, matches: [SGZIMSearchHit]) -> String? {
        let requireConfirmation = !matches.isEmpty
        if requireConfirmation && question == nil { return nil }
        let terms = titleWords(query)
        if matches.contains(where: { containsPhrase(titleWords($0.title), in: terms) }) { return nil }
        let context = titleWords(String((question ?? "").prefix(512)))
        // The user can confirm a longer spelling of a truncated tool keyword.
        let expansions = Set(context.filter { word in
            terms.contains {
                $0.count >= 4 && word.count > $0.count && word.count <= $0.count + 2
                    && $0.allSatisfy(\.isLetter) && word.allSatisfy(\.isLetter) && word.hasPrefix($0)
            }
        })
        let spellings = context.filter { word in terms.contains { oneLetterApart(word, $0) } }
        if requireConfirmation && spellings.isEmpty && expansions.isEmpty { return nil }
        let anchors = spellings + expansions.sorted() + terms.filter { $0.count >= 5 && $0.allSatisfy(\.isLetter) }
        var seenAnchors = Set<Substring>()
        var seenPrefixes = Set<String>()
        let prefixes = anchors.filter { seenAnchors.insert($0).inserted }.prefix(6).flatMap { word in
            [word.dropLast(), word.dropLast(2)].filter { $0.count >= 4 }.map(String.init)
        }.filter { seenPrefixes.insert($0).inserted }
        // Suggestions need an unambiguous match against consecutive query terms.
        // Full-text results remain usable if the suggestion index is unavailable.
        guard !prefixes.isEmpty, let titles = try? SGZIMBridge.suggestTitles(url, prefixes: prefixes) else { return nil }
        let ranked = titles.compactMap { title -> (title: String, score: Int)? in
            let words = titleWords(title)
            guard !words.isEmpty, words.count <= terms.count else { return nil }
            let confirmed = containsPhrase(words, in: context)
            if requireConfirmation && !confirmed { return nil }
            let scores = (0...(terms.count - words.count)).compactMap { offset -> Int? in
                let pairs = zip(words, terms.dropFirst(offset))
                var score = 0
                for (word, term) in pairs {
                    if word == term { score += 4 }
                    else if oneLetterApart(word, term) || (expansions.contains(word) && word.hasPrefix(term)) {
                        score += 2
                    } else {
                        return nil
                    }
                }
                return score + (confirmed ? 1 : 0)
            }
            return scores.max().map { (title, $0) }
        }.sorted { $0.score > $1.score }
        guard let best = ranked.first, ranked.dropFirst().first?.score != best.score else { return nil }
        return best.title
    }

    private static func containsPhrase(_ phrase: [Substring], in words: [Substring]) -> Bool {
        !phrase.isEmpty && words.indices.contains {
            words.dropFirst($0).prefix(phrase.count).elementsEqual(phrase)
        }
    }
}
