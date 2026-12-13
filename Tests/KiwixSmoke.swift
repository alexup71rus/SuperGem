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
                && $0.text.utf16.count <= 500 && !$0.text.contains("<")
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

    // Test the production Russian top mini archive only when explicitly supplied.
    private static func checkRussianWikipedia(_ url: URL) throws {
        let info = try ZIMReader.inspect(url)
        precondition(info.hasFullText)
        for query in ["Байкал", "озеро Байкал", "Какая глубина Байкала?"] {
            let hit = try ZIMReader.search(url, query: query, limit: 1).first
            precondition(hit?.path == "Байкал", "Unexpected result for \(query)")
            precondition(hit?.text.contains("Восточной Сибири") == true)
            precondition(hit?.text.contains("Наибольшая глубина : 1642 м") == true)
        }
        for query in ["Эйфелева башня", "Когда построена Эйфелева башня?"] {
            let hit = try ZIMReader.search(url, query: query, limit: 1).first
            precondition(hit?.path == "Эйфелева_башня", "Unexpected result for \(query)")
            precondition(hit?.text.contains("в центре Парижа") == true)
            precondition(hit?.text.contains("Строительство : 1887 — 1889") == true)
            precondition((hit?.text.utf16.count ?? 0) <= 550)
        }
        print("Russian Wikipedia smoke passed (Baikal location and depth, Eiffel Tower, full questions).")
    }
}
