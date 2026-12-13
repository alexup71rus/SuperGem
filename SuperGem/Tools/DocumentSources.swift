import Combine
import Foundation

struct DocumentSource: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case folder
        case file
    }

    static let localID = "local"
    static let local = Self(id: localID, name: "Library", kind: .folder, enabled: true, bookmark: nil)

    let id: String
    let name: String
    let kind: Kind
    var enabled: Bool
    let bookmark: Data?

    var isLocal: Bool { id == Self.localID }

    func replacingAccess(with source: Self) -> Self {
        Self(id: id, name: source.name, kind: source.kind, enabled: enabled, bookmark: source.bookmark)
    }
}

@MainActor
final class DocumentSources: ObservableObject {
    private static let key = "tools.library.sources"
    private static let oldBookmarkKey = "tools.library.bookmark"
    private static let oldNameKey = "tools.library.name"

    @Published private(set) var sources: [DocumentSource]
    @Published private(set) var unavailable: Set<String> = []

    var enabledCount: Int { sources.filter(\.enabled).count }
    var totalCount: Int { sources.count }

    private let defaults: UserDefaults
    private let localURL: URL
    private var operations: [UUID: Task<ReadOnlyLibrary.Result, Error>] = [:]

    init(defaults: UserDefaults, localURL: URL = ReadOnlyLibrary.defaultURL) {
        self.defaults = defaults
        self.localURL = localURL
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([DocumentSource].self, from: data) {
            sources = saved
        } else if let bookmark = defaults.data(forKey: Self.oldBookmarkKey) {
            let migrated = DocumentSource(
                id: "source-" + UUID().uuidString.lowercased(),
                name: defaults.string(forKey: Self.oldNameKey) ?? "Выбранная папка",
                kind: .folder,
                enabled: true,
                bookmark: bookmark
            )
            // Preserve the previous scope until the user also opts into the app folder.
            var local = DocumentSource.local
            local.enabled = false
            sources = [migrated, local]
            if let data = try? JSONEncoder().encode(sources) {
                defaults.set(data, forKey: Self.key)
                defaults.removeObject(forKey: Self.oldBookmarkKey)
                defaults.removeObject(forKey: Self.oldNameKey)
            }
        } else {
            sources = [.local]
        }
        Task.detached(priority: .utility) { try? ReadOnlyLibrary.createDefault(at: localURL) }
    }

    func setEnabled(_ enabled: Bool, id: String) throws {
        guard let index = sources.firstIndex(where: { $0.id == id }), sources[index].enabled != enabled else { return }
        var changes = sources
        changes[index].enabled = enabled
        try persist(changes)
    }

    func remove(_ id: String) throws {
        guard let source = sources.first(where: { $0.id == id }), !source.isLocal else { return }
        try persist(sources.filter { $0.id != id })
        unavailable.remove(id)
    }

    func add(_ urls: [URL], kind: DocumentSource.Kind, replacing id: String? = nil) async throws {
        guard !urls.isEmpty else { return }
        let task = Task.detached(priority: .userInitiated) {
            var prepared: [(source: DocumentSource, location: String)] = []
            var failures = 0
            for url in urls {
                try Task.checkCancellation()
                do { prepared.append(try ReadOnlyLibrary.bookmark(url, kind: kind)) }
                catch { failures += 1 }
            }
            return (prepared, failures)
        }
        let (prepared, failures) = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()

        // Resolve duplicates against the latest settings in case other sources changed during the picker.
        let changes: [DocumentSource]
        var refreshed: Set<String> = []
        while true {
            let snapshot = sources
            let localURL = localURL
            var existing = await Task.detached(priority: .userInitiated) {
                ReadOnlyLibrary.sourceLocations(snapshot, localURL: localURL)
            }.value
            try Task.checkCancellation()
            guard snapshot == sources else { continue }
            var updated = snapshot
            if let id {
                guard let index = updated.firstIndex(where: { $0.id == id }), let item = prepared.first else {
                    throw SuperGemError("Не удалось восстановить доступ. Выберите источник заново в приложении «Файлы».")
                }
                if let duplicate = existing[item.location], duplicate != id {
                    throw SuperGemError("Этот источник уже подключён.")
                }
                updated[index] = updated[index].replacingAccess(with: item.source)
                refreshed.insert(id)
            } else {
                for item in prepared {
                    if let duplicate = existing[item.location],
                       let index = updated.firstIndex(where: { $0.id == duplicate }) {
                        if !updated[index].isLocal {
                            updated[index] = updated[index].replacingAccess(with: item.source)
                            refreshed.insert(duplicate)
                        }
                    } else {
                        updated.append(item.source)
                        existing[item.location] = item.source.id
                    }
                }
            }
            changes = updated
            break
        }
        if changes != sources { try persist(changes) }
        unavailable.subtract(refreshed)
        if failures > 0 {
            throw SuperGemError(failures == urls.count
                ? "Не удалось подключить выбранные элементы. Проверьте доступ и тип файла."
                : "Часть выбранных элементов не удалось подключить. Остальные добавлены.")
        }
    }

    func refresh() async {
        let snapshot = sources
        let localURL = localURL
        let task = Task.detached(priority: .utility) {
            ReadOnlyLibrary.unavailableSources(snapshot, localURL: localURL)
        }
        let failed = await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        guard !Task.isCancelled else { return }
        for source in snapshot where sources.contains(source) {
            if failed.contains(source.id) { unavailable.insert(source.id) }
            else { unavailable.remove(source.id) }
        }
    }

    func execute(name: String, path: String, query: String, offset: Int, cursor: String = "") async throws -> String {
        let enabled = sources.filter(\.enabled)
        let localURL = localURL
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try ReadOnlyLibrary.execute(name: name, path: path, query: query, offset: offset, cursor: cursor,
                                       sources: enabled, localURL: localURL)
        }
        operations[id] = task
        defer { operations.removeValue(forKey: id) }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard !task.isCancelled else { throw CancellationError() }
            unavailable.subtract(result.openedSources)
            unavailable.formUnion(result.unavailableSources)
            return result.json
        } catch let error as ReadOnlyLibrary.UnavailableSource {
            guard !task.isCancelled else { throw CancellationError() }
            unavailable.insert(error.id)
            throw error
        }
    }

    private func persist(_ changes: [DocumentSource]) throws {
        defaults.set(try JSONEncoder().encode(changes), forKey: Self.key)
        for task in operations.values { task.cancel() }
        sources = changes
    }
}
