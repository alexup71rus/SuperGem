import Foundation
import SQLite3

struct Dataset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var configuration = TrainingSettings()
    // Missing on existing sets. A later explicit choice of two blocks must stick.
    var usesSingleBlockDefaults: Bool? = true
    var modelPath: String?
    var starter: Bool?
    static var empty: Dataset { .init(name: "Мой набор", starter: true) }
}

struct AdapterVersion: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let created: Date
    let dataset: UUID
    let datasetName: String
    var model: ModelReference
    var settings: TrainingSettings
    let count: Int
    let result: TrainingSummary
    var validationCount: Int?
    var quality: QualityReport?
    var qualityIssue: String?
    var recipe: TrainingRecipe?
}

struct LibraryIndex: Codable, Equatable {
    var datasets: [Dataset]
    var active: UUID
    var models: [ModelReference] = []
    var currentModel: String?
    // Older versions may have a pending chat. Migrate it once to an editable dataset.
    var draftID: UUID?
    var versions: [AdapterVersion] = []
    var customTools: [StudioTool] = []

    init() {
        let dataset = Dataset.empty
        datasets = [dataset]
        active = dataset.id
    }

    var current: Dataset { datasets.first { $0.id == active } ?? datasets[0] }
    var selectedModel: ModelReference? { models.first { $0.id == currentModel } }

    mutating func select(_ id: UUID) {
        active = id
        if let path = current.modelPath,
           models.contains(where: { $0.id == path && $0.available && $0.canTrain }) { currentModel = path }
    }

    mutating func addModels(_ items: [ModelReference]) {
        for item in items {
            if let i = models.firstIndex(where: { $0.id == item.id }) { models[i] = item }
            else { models.append(item) }
        }
        selectAvailableModel()
    }

    mutating func selectAvailableModel() {
        if selectedModel?.available != true || selectedModel?.canTrain != true {
            currentModel = models.first(where: { $0.canTrain && $0.available })?.id
        }
    }
}

/// One private DB per library. Each edit updates only the changed examples, even in a large dataset.
/// Source text for templates and comparison queries never enters this store.
final class StudioLibrary {
    let root: URL
    private let db: OpaquePointer
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    static var location: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SuperGem Studio", isDirectory: true)
    }

    init(root: URL) throws {
        self.root = root
        let manager = FileManager.default
        for dir in [root, root.appendingPathComponent("Adapters", isDirectory: true)] {
            try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let url = root.appendingPathComponent("Studio.sqlite")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw SuperGemError("Не удалось открыть локальную библиотеку Studio.")
        }
        db = handle
        sqlite3_busy_timeout(db, 3_000)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try execute("""
            PRAGMA secure_delete=ON;
            PRAGMA temp_store=MEMORY;
            CREATE TABLE IF NOT EXISTS library(id INTEGER PRIMARY KEY CHECK(id=1), body BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS records(id TEXT PRIMARY KEY, dataset TEXT NOT NULL, body BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS training_history(adapter TEXT PRIMARY KEY, body BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS by_dataset ON records(dataset);
            """)
    }

    deinit { sqlite3_close_v2(db) }

    private var error: SuperGemError {
        SuperGemError("Не удалось прочитать или сохранить библиотеку. \(String(cString: sqlite3_errmsg(db)))")
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }

    private func statement<T>(_ sql: String, _ operation: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &handle, nil) == SQLITE_OK, let handle else { throw error }
        defer { sqlite3_finalize(handle) }
        return try operation(handle)
    }

    private func bind(_ uuid: UUID, _ statement: OpaquePointer, _ column: Int32) throws {
        guard sqlite3_bind_text(statement, column, uuid.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw error }
    }

    private func write<T: Encodable>(_ value: T, _ statement: OpaquePointer) throws {
        let data = try encoder.encode(value)
        guard data.count <= StudioWorker.limit else { throw SuperGemError("Размер одной записи превышает 128 МБ.") }
        try data.withUnsafeBytes { bytes in
            guard sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(data.count), nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE, sqlite3_reset(statement) == SQLITE_OK,
                  sqlite3_clear_bindings(statement) == SQLITE_OK else { throw error }
        }
    }

    private func read<T: Decodable>(_ type: T.Type, _ statement: OpaquePointer) throws -> T? {
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW, let pointer = sqlite3_column_blob(statement, 0) else { throw error }
        let data = Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0)))
        return try decoder.decode(type, from: data)
    }

    func index() throws -> LibraryIndex {
        try statement("SELECT body FROM library WHERE id = 1") { result in
            if var index = try read(LibraryIndex.self, result) {
                guard index.datasets.contains(where: { $0.id == index.active }) else {
                    throw SuperGemError("Не найден выбранный набор данных. Библиотека сохранена без изменений.")
                }
                for i in index.models.indices { index.models[i].refreshCapabilities() }
                index.selectAvailableModel()
                for i in index.datasets.indices where index.datasets[i].usesSingleBlockDefaults == nil {
                    if index.datasets[i].configuration == TrainingSettings(blocks: 2) {
                        index.datasets[i].configuration.blocks = 1
                    }
                    index.datasets[i].usesSingleBlockDefaults = true
                }
                // Old editable datasets inherit new defaults. Preserve the actual
                // training recipe of adapters written before holdout support.
                for i in index.versions.indices {
                    index.versions[i].model.refreshCapabilities()
                    guard index.versions[i].validationCount == nil else { continue }
                    index.versions[i].settings.blocks = 1
                    index.versions[i].settings.validationPercent = 0
                }
                return index
            }
            var index = LibraryIndex()
            // The installer can supply local paths to the project's existing weights on first use.
            if let paths = try? String(contentsOf: root.appendingPathComponent("Models.txt"), encoding: .utf8) {
                index.addModels(paths.split(whereSeparator: \.isNewline).compactMap {
                    try? ModelReference(URL(fileURLWithPath: String($0)))
                })
            }
            try save(index)
            return index
        }
    }

    func save(_ index: LibraryIndex) throws {
        try statement("INSERT OR REPLACE INTO library(id, body) VALUES(1, ?)") { try write(index, $0) }
    }

    func history(_ id: UUID) throws -> TrainingHistory? {
        try statement("SELECT body FROM training_history WHERE adapter=?") { stmt in
            try bind(id, stmt, 1)
            return try read(TrainingHistory.self, stmt)
        }
    }

    // Keep the larger fingerprint lists out of the index rewritten by settings changes.
    func saveVersion(_ id: UUID, history: TrainingHistory?, updating index: LibraryIndex) throws {
        try transaction {
            if let history {
                try statement("INSERT INTO training_history(body,adapter) VALUES(?,?)") { stmt in
                    try bind(id, stmt, 2)
                    try write(history, stmt)
                }
            } else {
                try statement("DELETE FROM training_history WHERE adapter=?") { stmt in
                    try bind(id, stmt, 1)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw error }
                }
            }
            try save(index)
        }
    }

    func owners(of ids: [UUID]) throws -> [UUID: UUID] {
        try statement("SELECT dataset FROM records WHERE id=?") { stmt in
            var matches = [UUID: UUID]()
            for id in ids {
                try bind(id, stmt, 1)
                switch sqlite3_step(stmt) {
                case SQLITE_ROW:
                    guard let text = sqlite3_column_text(stmt, 0), let owner = UUID(uuidString: String(cString: text)) else { throw error }
                    matches[id] = owner
                case SQLITE_DONE: break
                default: throw error
                }
                guard sqlite3_reset(stmt) == SQLITE_OK else { throw error }
            }
            return matches
        }
    }

    // The preview may have been open for a while. Never overwrite local edits,
    // even if another import has since inserted the same phone message.
    func insertPhoneRows(_ rows: [StudioRecord], updating index: LibraryIndex) throws {
        guard !rows.isEmpty, index.datasets.contains(where: { $0.id == index.active }),
              rows.allSatisfy({ $0.phone != nil }) else { throw PhoneTransfer.Failure.empty }
        try transaction {
            try statement("INSERT INTO records(body,id,dataset) VALUES(?,?,?)") { stmt in
                for row in rows {
                    try bind(row.id, stmt, 2)
                    try bind(index.active, stmt, 3)
                    try write(row, stmt)
                }
            }
            try save(index)
        }
    }

    func counts() throws -> [UUID: Int] {
        try statement("SELECT dataset, count(*) FROM records GROUP BY dataset") { stmt in
            var counts: [UUID: Int] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let text = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: text)) {
                    counts[id] = Int(sqlite3_column_int64(stmt, 1))
                }
            }
            return counts
        }
    }

    func rows(_ dataset: UUID) throws -> [StudioRecord] {
        try statement("SELECT body FROM records WHERE dataset=? ORDER BY rowid") { result in
            try bind(dataset, result, 1)
            var rows = [StudioRecord]()
            while let row = try read(StudioRecord.self, result) { rows.append(row) }
            return rows
        }
    }

    func save(_ rows: [StudioRecord], in dataset: UUID) throws {
        try transaction {
            try statement("""
                INSERT INTO records(body,id,dataset) VALUES(?,?,?)
                ON CONFLICT(id) DO UPDATE SET body=excluded.body WHERE dataset=excluded.dataset
                """) { stmt in
                for row in rows {
                    try bind(row.id, stmt, 2)
                    try bind(dataset, stmt, 3)
                    try write(row, stmt)
                    guard sqlite3_changes(db) == 1 else { throw SuperGemError("Идентификатор примера из другого набора.") }
                }
            }
        }
    }

    func remove(rows ids: [UUID], in dataset: UUID) throws {
        try transaction {
            try statement("DELETE FROM records WHERE dataset=? AND id=?") { stmt in
                for id in ids {
                    try bind(dataset, stmt, 1)
                    try bind(id, stmt, 2)
                    guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_reset(stmt) == SQLITE_OK else { throw error }
                }
            }
        }
    }

    func remove(dataset: UUID, updating index: LibraryIndex) throws {
        try transaction {
            try statement("DELETE FROM records WHERE dataset=?") { stmt in
                try bind(dataset, stmt, 1)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw error }
            }
            try save(index)
        }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func adapter(_ id: UUID) -> URL {
        root.appendingPathComponent("Adapters").appendingPathComponent(id.uuidString + ".gguf")
    }
}
