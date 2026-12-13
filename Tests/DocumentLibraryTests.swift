import Foundation
import UIKit
import XCTest
@testable import SuperGem

final class DocumentLibraryTests: XCTestCase {
    @MainActor func testMigrationAndRemovalKeepDefaultLibraryAndPersistSettings() async throws {
        let suite = "DocumentLibraryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmark = Data([1, 2, 3])
        defaults.set(bookmark, forKey: "tools.library.bookmark")
        defaults.set("Папка из Файлов", forKey: "tools.library.name")

        let store = DocumentSources(defaults: defaults)
        let migrated = try XCTUnwrap(store.sources.first(where: { !$0.isLocal }))
        XCTAssertEqual(store.enabledCount, 1)
        XCTAssertTrue(migrated.enabled)
        XCTAssertEqual(migrated.bookmark, bookmark)
        XCTAssertEqual(migrated.name, "Папка из Файлов")
        XCTAssertNil(defaults.data(forKey: "tools.library.bookmark"))

        try store.setEnabled(false, id: DocumentSource.localID)
        try store.remove(migrated.id)
        let reopened = DocumentSources(defaults: defaults)
        XCTAssertEqual(reopened.sources.map(\.id), [DocumentSource.localID])
        XCTAssertEqual(reopened.enabledCount, 0)
    }

    func testSearchContinuesPastHundredsOfFilesAndResumesWithinOneFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<350 {
            try "Другая запись".write(to: directory.appendingPathComponent(String(format: "%04d.txt", index)),
                                     atomically: false, encoding: .utf8)
        }
        let file = directory.appendingPathComponent("Последний.txt")
        try (1...14).map { "Маяк \($0)" }.joined(separator: "\n").write(to: file, atomically: false, encoding: .utf8)
        let missing = DocumentSource(id: "source-" + UUID().uuidString.lowercased(), name: "Недоступная папка",
                                     kind: .folder, enabled: true, bookmark: Data([1, 2, 3]))

        var cursor = ""
        var lines: [Int] = []
        var pages = 0
        repeat {
            let page = try execute("library_search", query: "маяк", cursor: cursor, sources: [missing, .local], in: directory)
            if pages == 0 {
                XCTAssertEqual((page["unavailable"] as? [[String: String]])?.first?["path"], missing.id)
            }
            let matches = try XCTUnwrap(page["matches"] as? [[String: Any]])
            XCTAssertTrue(matches.allSatisfy { $0["path"] as? String == "local/Последний.txt" })
            lines.append(contentsOf: matches.compactMap { $0["line"] as? Int })
            cursor = page["next_cursor"] as? String ?? ""
            XCTAssertEqual(page["truncated"] as? Bool, !cursor.isEmpty)
            pages += 1
        } while !cursor.isEmpty && pages < 20

        XCTAssertEqual(lines, Array(1...14))
        XCTAssertTrue(cursor.isEmpty)
        XCTAssertGreaterThan(pages, 1)
    }

    func testListAndReadUseContainedPathsAndExplicitOffsets() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Встречи", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Заметки #1.txt")
        try (String(repeating: "а", count: 6_000) + "хвост текста").write(to: file, atomically: false, encoding: .utf16)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link.txt"), withDestinationURL: file)

        let rootList = try execute("library_list", in: directory)
        XCTAssertEqual((rootList["entries"] as? [[String: String]])?.first?["path"], "local")
        let folderList = try execute("library_list", path: "local", in: directory)
        XCTAssertEqual((folderList["entries"] as? [[String: String]])?.map { $0["path"] }, ["local/Встречи"])
        let files = try execute("library_list", path: "local/Встречи", in: directory)
        let path = try XCTUnwrap((files["entries"] as? [[String: String]])?.first?["path"])
        XCTAssertEqual(path, "local/Встречи/Заметки #1.txt")

        let first = try execute("library_read", path: path, in: directory)
        let offset = try XCTUnwrap(first["next_offset"] as? Int)
        XCTAssertEqual(offset, 6_000)
        let second = try execute("library_read", path: path, offset: offset, in: directory)
        XCTAssertEqual(second["text"] as? String, "хвост текста")
        XCTAssertTrue(second["next_offset"] is NSNull)
        XCTAssertThrowsError(try execute("library_read", path: "local/../Встречи/Заметки #1.txt", in: directory))
        XCTAssertThrowsError(try execute("library_read", path: "local/link.txt", in: directory))
        let search = try execute("library_search", query: "хвост", in: directory)
        XCTAssertEqual((search["matches"] as? [[String: Any]])?.compactMap { $0["path"] as? String }, [path])
    }

    func testTextPDFAndWorkbookAreSearchable() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pdf = directory.appendingPathComponent("Сводка.pdf")
        let page = CGRect(x: 0, y: 0, width: 400, height: 150)
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: pdf) { context in
            context.beginPage()
            ("Contract 705" as NSString).draw(at: CGPoint(x: 20, y: 24), withAttributes: [.font: UIFont.systemFont(ofSize: 41)])
            context.beginPage()
        }
        let workbook = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "sample", withExtension: "xlsx"))
        try FileManager.default.copyItem(at: workbook, to: directory.appendingPathComponent("Показатели.xlsx"))

        let search = try execute("library_search", query: "705", in: directory)
        XCTAssertEqual((search["matches"] as? [[String: Any]])?.first?["path"] as? String, "local/Сводка.pdf")
        XCTAssertEqual(search["skipped_pdf_scan_pages"] as? Int, 1)
        XCTAssertEqual(search["partial"] as? Bool, true)
        let table = try execute("library_search", query: "Тула", in: directory)
        let match = (table["matches"] as? [[String: Any]])?.first
        XCTAssertEqual(match?["path"] as? String, "local/Показатели.xlsx")
        XCTAssertTrue((match?["text"] as? String)?.contains("42") == true)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func execute(_ name: String, path: String = "", query: String = "", offset: Int = 0,
                         cursor: String = "", sources: [DocumentSource] = [.local], in directory: URL) throws -> [String: Any] {
        let result = try ReadOnlyLibrary.execute(name: name, path: path, query: query, offset: offset,
                                                cursor: cursor, sources: sources, localURL: directory)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
    }
}
