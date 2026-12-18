import Foundation
import Observation

enum StudioCatalog {
    // Hub also lists GGUF adapters among base models. Match whole terms in
    // the repository name, leaving publisher names and merged models alone.
    static func isAdapter(_ repository: String) -> Bool {
        let name = repository.split(separator: "/").last?.lowercased() ?? ""
        let parts = Set(name.split { !$0.isLetter && !$0.isNumber })
        return !parts.contains("merged") && !parts.isDisjoint(with: ["lora", "qlora", "adapter", "adapters"])
    }

    static func search(_ query: String, session: URLSession = .shared) async throws -> [String] {
        try await HuggingFace.search(query, session: session).filter { !isAdapter($0) }
    }
}

@MainActor @Observable
final class StudioDownloads {
    private(set) var current: ModelFile?
    private(set) var progress = 0.0
    private(set) var verifying = false
    var error: String?
    private(set) var paused: [PausedModelDownload]

    private let directory: URL
    private let staging: ModelDownloadStaging
    private let configuration: URLSessionConfiguration
    @ObservationIgnored private var transfer: Task<Void, Never>?
    @ObservationIgnored private var transferID: UUID?
    @ObservationIgnored private var discarding = false

    init(root: URL, configuration: URLSessionConfiguration = .ephemeral) {
        directory = root.appendingPathComponent("Models", isDirectory: true)
        staging = ModelDownloadStaging(root: root.appendingPathComponent("Downloads", isDirectory: true),
                                       modelDirectory: directory, removesOrphans: false)
        self.configuration = configuration
        paused = staging.restore()
    }

    func localFile(_ model: ModelFile) -> URL? {
        guard hasModelsDirectory, model.weight.isInstalled(in: directory) else { return nil }
        return model.weight.localURL(in: directory)
    }

    func download(_ choice: ModelFile, finished: @escaping (URL) -> Void) {
        guard transfer == nil else { return }
        guard choice.weight.hasValidSHA256, choice.size > 0,
              choice.file.lowercased().hasSuffix(".gguf") || choice.isLiteRT else {
            error = "Неверные данные загрузки модели."
            return
        }
        var model = choice
        model.projector = nil
        let id = UUID()
        transferID = id
        current = choice
        paused.removeAll { $0.id == model.id }
        progress = 0
        error = nil
        transfer = Task {
            var destination: URL?
            defer {
                if discarding || destination != nil {
                    do { try staging.discard(model) }
                    catch { self.error = error.localizedDescription }
                }
                paused = staging.restore()
                verifying = false
                current = nil
                transferID = nil
                transfer = nil
                discarding = false
                if let destination { finished(destination) }
            }
            do { destination = try await install(model, id: id) }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    func pause() {
        transfer?.cancel()
    }

    func cancel() {
        guard let transfer else { return }
        discarding = true
        transfer.cancel()
    }

    func discard(_ paused: PausedModelDownload) {
        guard current?.id != paused.id else { return }
        error = nil
        do {
            try staging.discard(paused.model)
            self.paused.removeAll { $0.id == paused.id }
        } catch { self.error = error.localizedDescription }
    }

    private var hasModelsDirectory: Bool {
        guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    private func install(_ model: ModelFile, id: UUID) async throws -> URL {
        try Task.checkCancellation()
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        guard hasModelsDirectory else { throw SuperGemError("Папка моделей Studio недоступна.") }
        let asset = model.weight
        let destination = asset.localURL(in: directory)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        if let values = try? destination.resourceValues(forKeys: keys) {
            guard values.isRegularFile == true, values.isSymbolicLink == false else {
                throw SuperGemError("Путь к файлу модели уже занят.")
            }
            try await verify(asset, at: destination)
            try Task.checkCancellation()
            return destination
        }

        try staging.prepare(model)
        let partial = staging.partialURL(for: model, sha256: asset.sha256)
        if let values = try? partial.resourceValues(forKeys: keys),
           values.isRegularFile != true || values.isSymbolicLink != false {
            throw SuperGemError("Путь к файлу загрузки уже занят.")
        }
        let offset = staging.savedBytes(for: asset, in: model)
        if let available = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, available < asset.size - offset {
            throw SuperGemError("Недостаточно места для загрузки модели.")
        }
        progress = Double(offset) / Double(asset.size)
        try await AssetTransfer.fetch(from: asset.downloadURL, size: asset.size, to: partial,
                                      offset: offset, configuration: configuration) { [weak self] bytes in
            let fraction = Double(bytes) / Double(asset.size)
            Task { @MainActor in
                guard let self, self.transferID == id, !self.verifying else { return }
                self.progress = min(1, max(0, fraction))
            }
        }
        do {
            try await verify(asset, at: partial)
        } catch let invalid as ModelIntegrityError {
            try files.removeItem(at: partial)
            throw invalid
        }
        try Task.checkCancellation()
        // Linking publishes the verified data atomically without replacing an occupied destination.
        try files.linkItem(at: partial, to: destination)
        return destination
    }

    private func verify(_ asset: ModelAsset, at url: URL) async throws {
        progress = 1
        verifying = true
        let validator = Task.detached(priority: .utility) { try asset.verify(at: url) }
        try await withTaskCancellationHandler(operation: { try await validator.value }, onCancel: { validator.cancel() })
    }
}
