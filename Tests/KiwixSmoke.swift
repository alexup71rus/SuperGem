import Foundation

@main
struct KiwixSmoke {
    static func main() throws {
        let fixtures = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let climate = fixtures.appendingPathComponent("climate.zim")
        let index = try ZIMReader.inspect(climate)
        precondition(index.title == "Climate change by Wikipedia" && index.hasFullText)

        let query = "carbon dioxide emissions"
        let results = try ZIMReader.search(climate, query: query, limit: 3)
        precondition(results.count == 3)
        precondition(results[0].path == "List_of_countries_by_carbon_dioxide_emissions")
        precondition(results[0].text.contains("EDGAR database"))
        precondition(results.allSatisfy {
            !$0.title.isEmpty && !$0.path.isEmpty && !$0.text.isEmpty
                && $0.text.utf16.count <= 750 && !$0.text.contains("<")
        })
        let missing = try ZIMReader.search(climate, query: "zzzznotawordzzzz", limit: 3)
        precondition(missing.isEmpty)
        let blank = try ZIMReader.search(climate, query: " \n ", limit: 3)
        precondition(blank.isEmpty)

        let titlesOnly = fixtures.appendingPathComponent("small.zim")
        let info = try ZIMReader.inspect(titlesOnly)
        precondition(info.title == "Test ZIM file" && !info.hasFullText)
        let titleHits = try ZIMReader.search(titlesOnly, query: "test", limit: 1)
        precondition(titleHits.count == 1 && titleHits[0].path == "main.html")
        precondition(titleHits[0].text == "Test ZIM file")

        let corrupt = fixtures.appendingPathComponent("invalid.zim")
        precondition((try? ZIMReader.inspect(corrupt)) == nil)
        precondition((try? ZIMReader.search(corrupt, query: query, limit: 1)) == nil)
        print("Kiwix smoke passed (full-text search, title search, excerpts, invalid archive).")
        if CommandLine.arguments.count > 2 {
            try checkRussianWikipedia(URL(fileURLWithPath: CommandLine.arguments[2]))
        }
    }

    // Test a production Russian archive only when explicitly supplied.
    private static func checkRussianWikipedia(_ url: URL) throws {
        let info = try ZIMReader.inspect(url)
        precondition(info.hasFullText)
        for query in ["Байкал", "озеро Байкал", "Какая глубина Байкала?"] {
            let hit = try ZIMReader.search(url, query: query, limit: 1).first
            precondition(hit?.path == "Байкал", "Unexpected result for \(query)")
            precondition(hit?.text.contains("Восточной Сибири") == true)
            precondition(hit?.text.contains("Наибольшая глубина: 1642 м") == true)
        }
        for query in ["Эйфелева башня", "Когда построена Эйфелева башня?"] {
            let hit = try ZIMReader.search(url, query: query, limit: 1).first
            precondition(hit?.path == "Эйфелева_башня", "Unexpected result for \(query)")
            precondition(hit?.text.contains("в центре Парижа") == true)
            precondition(hit?.text.contains("Строительство: 1887 — 1889") == true)
            precondition((hit?.text.utf16.count ?? 0) <= 750)
        }
        for query in ["шимпанзе", "шемпанзе", "шампанзе", "шимпазне"] {
            let hits = try ZIMReader.search(url, query: query, limit: 3)
            precondition(hits.map(\.title) == ["Шимпанзе"], "Unexpected result for \(query)")
            precondition(hits.first?.text.contains("семейства гоминид") == true)
        }
        for query in ["шимпанзе и макаки", "шемпанзе и макаки"] {
            let hits = try ZIMReader.search(url, query: query, limit: 3)
            precondition(hits.map(\.title) == ["Шимпанзе", "Макаки"], "Unexpected result for \(query)")
            precondition(hits.first?.text.contains("семейства гоминид") == true)
            precondition(hits.last?.text.contains("семейства мартышковых") == true)
        }
        let chain = "Сначала найди в Kiwix статью «Байкал», затем найди в Kiwix статью «Эйфелева башня»."
        for query in ["Байкал", "Эйфелева башня"] {
            let hits = try ZIMReader.search(url, query: query, question: chain, limit: 3)
            precondition(hits.map(\.title) == [query], "Quoted title overrode query \(query)")
        }
        let oneQuote = try ZIMReader.search(url, query: "Эйфелева башня", question: "Сравни с «Байкал».", limit: 3)
        precondition(oneQuote.map(\.title) == ["Эйфелева башня"])
        let missingTarget = try ZIMReader.search(url, query: "zzzznotawordzzzz", question: chain, limit: 3)
        precondition(missingTarget.isEmpty)
        let ambiguousContext = try ZIMReader.search(
            url, query: "zzzznotawordzzzz qqqqnotawordqqqq",
            question: "Сравни «Байкал» и Эйфелеву башню.", limit: 3
        )
        precondition(ambiguousContext.isEmpty)
        let translatedTower = try ZIMReader.search(
            url, query: "Eiffel Tower built city year",
            question: "В каком городе и в каком году построили Эйфелеву башню?", limit: 3
        )
        precondition(translatedTower.map(\.title) == ["Эйфелева башня"])
        let macaques = try ZIMReader.search(url, query: "макака", limit: 3)
        precondition(macaques.map(\.title) == ["Макаки"])
        precondition(macaques.first?.text.contains("семейства мартышковых") == true)
        let castQuestion = "Кто из актёров играл в российском телесериале «Счастливы вместе»?"
        for (query, question, section) in [
            ("Счастливы вместе", nil, "актёры"),
            ("Актеры Счастливы вместе", nil, nil),
            ("Happy Together", castQuestion, nil),
            ("Happy Together", "Кто снимался в телесериале Счастливы вместе?", nil)
        ] {
            let hits = try ZIMReader.search(url, query: query, question: question, section: section, limit: 3)
            precondition(hits.map(\.title) == ["Счастливы вместе (телесериал)"])
            let text = hits.first?.text ?? ""
            precondition(text.contains("российский телесериал"))
            precondition(text.contains("В главных ролях: Виктор Логинов; Наталья Бочкарёва"))
            precondition(text.contains("Александр Якин"))
            precondition(!text.contains("Дата обращения") && !text.contains("Скрытая категория"))
        }
        // The small "mini" edition only includes the infobox. This larger
        // fixture also includes the article's full lists of roles.
        if try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == 1_324_258_846 {
            let roles = try ZIMReader.search(
                url, query: "«Счастливы вместе» Гену и Дашу Букиных",
                question: "Найди в Kiwix статью о российском сериале «Счастливы вместе». Кто играл Гену и Дашу Букиных?",
                limit: 1
            )
            let text = roles.first?.text ?? ""
            precondition(text.contains("Виктор Логинов — Гена Букин"))
            precondition(text.contains("Наталья Бочкарёва — Даша Букина"))
            precondition(!text.contains("Барон") && text.utf16.count <= 750)
        }
        let focused = try ZIMReader.search(url, query: "шимпанзе", section: "рост", limit: 1)
        precondition(focused.first?.text.contains("150 сантиметров") == true)
        print("Russian Wikipedia smoke passed (article identity, typos, cast, and focused excerpts).")
    }
}
