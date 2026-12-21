import Foundation
import CryptoKit
#if !SUPERGEM_STUDIO
import Combine
#endif

extension FileHandle {
    func sha256FromStart() throws -> String {
        try seek(toOffset: 0)
        var hash = SHA256()
        // Foundation can retain autoreleased read buffers for the entire detached task.
        // Drain each chunk before reading the next one, even for multi-GB downloads.
        while true {
            try Task.checkCancellation()
            let finished = try autoreleasepool {
                guard let block = try read(upToCount: 2 * 1024 * 1024), !block.isEmpty else { return true }
                hash.update(data: block)
                return false
            }
            if finished { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct ModelProjector: Codable, Hashable, Sendable {
    let file: String
    let size: Int64
    let sha256: String
}

struct ModelAsset: Sendable {
    enum Format: String {
        case gguf, litertlm

        var title: String { self == .gguf ? "GGUF" : "LiteRT-LM" }
        var header: Data { Data((self == .gguf ? "GGUF" : "LITERTLM").utf8) }
    }

    let repo: String
    let file: String
    let size: Int64
    let sha256: String
    var format: Format { file.lowercased().hasSuffix(".litertlm") ? .litertlm : .gguf }

    var hasValidSHA256: Bool { Self.validSHA256(sha256) }

    static func validSHA256(_ sha256: String) -> Bool {
        sha256.utf8.count == 64 && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func localURL(in directory: URL) -> URL { directory.appendingPathComponent(sha256 + "." + format.rawValue) }
    var downloadURL: URL { URL(string: "https://huggingface.co")!.appending(path: repo).appending(path: "resolve/main").appending(path: file) }
    func isInstalled(in directory: URL) -> Bool {
        guard hasValidSHA256 else { return false }
        let localURL = localURL(in: directory)
        guard let values = try? localURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == Int(exactly: size),
              let handle = try? FileHandle(forReadingFrom: localURL) else { return false }
        defer { try? handle.close() }
        let header = format.header
        return (try? handle.read(upToCount: header.count)) == header
    }

    func verify(at url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == size else { throw ModelIntegrityError.incomplete }
        try handle.seek(toOffset: 0)
        let header = format.header
        guard try handle.read(upToCount: header.count) == header else { throw ModelIntegrityError.invalidFormat(format) }
        guard try handle.sha256FromStart() == sha256 else { throw ModelIntegrityError.checksum }
    }
}

struct ModelFile: Identifiable, Codable, Hashable, Sendable {
    let title: String
    let repo: String
    let file: String
    let size: Int64
    let sha256: String
    var family: ModelFamily
    var projector: ModelProjector? = nil
    var id: String { sha256 }
    var formattedSize: String { Self.format(size + (projector?.size ?? 0)) }
    var formattedWeightSize: String { Self.format(size) }
    var formattedProjectorSize: String? { projector.map { Self.format($0.size) } }
    var formattedInstalledSize: String { Self.format(size + (projectorURL == nil ? 0 : (projector?.size ?? 0))) }
    var downloadURL: URL { weight.downloadURL }
    var localURL: URL { weight.localURL(in: Self.directory) }
    var projectorURL: URL? { projectorURL(in: Self.directory) }
    var requiresDownload: Bool { !weight.isInstalled(in: Self.directory) || (projector != nil && projectorURL == nil) }
    fileprivate func projectorURL(in directory: URL) -> URL? {
        projection.flatMap { $0.isInstalled(in: directory) ? $0.localURL(in: directory) : nil }
    }
    var weight: ModelAsset { .init(repo: repo, file: file, size: size, sha256: sha256) }
    fileprivate var projection: ModelAsset? {
        projector.map { .init(repo: repo, file: $0.file, size: $0.size, sha256: $0.sha256) }
    }
    fileprivate var assets: [ModelAsset] { [weight] + (projection.map { [$0] } ?? []) }
    static var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    static func liteRTCacheDirectory(for sha256: String, in cachesDirectory: URL = .cachesDirectory) -> URL? {
        guard ModelAsset.validSHA256(sha256) else { return nil }
        return cachesDirectory.appendingPathComponent("LiteRTLM", isDirectory: true)
            .appendingPathComponent(sha256, isDirectory: true)
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var isLiteRT: Bool { weight.format == .litertlm }
    var displayName: String {
        if isLiteRT { return title + " LiteRT" }
        if file == "gemma-4-E4B-it-Q8_0.gguf" { return title + " Q8" }
        return title
    }
    fileprivate var builtInCapabilities: ModelCapabilities? {
        guard isLiteRT else { return nil }
        return ModelCapabilities(thinking: .toggle, maxContext: 32_768, vision: true,
                                 details: "LiteRT-LM", defaultTemperature: 1)
    }
    var isGemmaE2BQuality: Bool { family == .gemma4 && file == "gemma-4-E2B-it-Q4_K_M.gguf" }
    var isPriority: Bool {
        isLiteRT || isGemmaE2BQuality || ((family == .lfm3 || family == .qwen35) && projector != nil)
            || (family == .gemma4 && file == "gemma-4-E4B-it-Q4_K_M.gguf")
    }

    static let featured = [
        ModelFile(title: "Gemma 4 · E2B", repo: "litert-community/gemma-4-E2B-it-litert-lm",
                  file: "gemma-4-E2B-it.litertlm", size: 2588147712,
                  sha256: "181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c", family: .gemma4),
        ModelFile(title: "Gemma 4 · E4B", repo: "litert-community/gemma-4-E4B-it-litert-lm",
                  file: "gemma-4-E4B-it.litertlm", size: 3659530240,
                  sha256: "0b2a8980ce155fd97673d8e820b4d29d9c7d99b8fa6806f425d969b145bd52e0", family: .gemma4),
        ModelFile(title: "Gemma 4 · E2B", repo: "unsloth/gemma-4-E2B-it-GGUF", file: "gemma-4-E2B-it-Q4_K_M.gguf", size: 3106738272, sha256: "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 985654080, sha256: "140be8d7849741f88c50757d529b84373ee8e27052cc2236855b537f4a8215fa")),
        ModelFile(title: "LFM 3 VL · 2B", repo: "LiquidAI/LFM3-VL-2B-GGUF", file: "LFM3-VL-2B-Q4_K_M.gguf", size: 1099627808, sha256: "56dac2e192ff0d9ab8507f4f1aeb4aed0463449bbbefaac79497f041c95f21eb", family: .lfm3,
                  projector: .init(file: "mmproj-LFM3-VL-2B-Q8_0.gguf", size: 203031872, sha256: "c5c5b58d544a18da919172d2d0368090ea1a4a351b6feb7f8a326a264a5918ab")),
        ModelFile(title: "Qwen 3.5 · 4B", repo: "unsloth/Qwen3.5-4B-GGUF",
                  file: "Qwen3.5-4B-Q4_K_M.gguf", size: 2740937888,
                  sha256: "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4", family: .qwen35,
                  projector: .init(file: "mmproj-F16.gguf", size: 672423616,
                                   sha256: "cd88edcf8d031894960bb0c9c5b9b7e1fea6ebee02b9f7ce925a00d12891f864")),
        ModelFile(title: "Gemma 4 · E4B", repo: "unsloth/gemma-4-E4B-it-GGUF", file: "gemma-4-E4B-it-Q4_K_M.gguf", size: 4977171584, sha256: "85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 990372672, sha256: "ddf46c21d7078e95338cfc22306b19b276a29a5ad089023449dd54d4b6170a51")),
        ModelFile(title: "Qwen 3.5 · 9B", repo: "unsloth/Qwen3.5-9B-GGUF",
                  file: "Qwen3.5-9B-Q4_K_S.gguf", size: 5394097376,
                  sha256: "023713a5240bf58a84d2890a30deb2e0485abb5b9b9c33ba67596e9248b35f80", family: .qwen35,
                  projector: .init(file: "mmproj-F16.gguf", size: 918166080,
                                   sha256: "f70dc3509053962b0d0d3ee8a7eacebf5d60aa560cad78254ae8698516ae029f")),
        ModelFile(title: "Gemma 4 · E4B", repo: "unsloth/gemma-4-E4B-it-GGUF",
                  file: "gemma-4-E4B-it-Q8_0.gguf", size: 8192953472,
                  sha256: "f8854aa4480df62585a279e7ca0a881554fc18a41c59c4f62642d16a2ae47012", family: .gemma4),
        ModelFile(title: "LFM 3 · 1.7B", repo: "LiquidAI/LFM3-1.7B-GGUF", file: "LFM3-1.7B-Q4_K_M.gguf", size: 1099627808, sha256: "3793e1e6e2266919d6e015287221b41100175a98eddaba92e111aed3b05c93c4", family: .lfm3),
        ModelFile(title: "LFM 2.5 · 1.2B", repo: "LiquidAI/LFM2.5-1.2B-Instruct-GGUF", file: "LFM2.5-1.2B-Instruct-Q4_K_M.gguf", size: 730895168, sha256: "b1b3de114215d9507409a662a501a631095a479a419584e8a2ded6304b19b4f5", family: .lfm),
        ModelFile(title: "Qwen 3 · 1.7B", repo: "unsloth/Qwen3-1.7B-GGUF", file: "Qwen3-1.7B-Q4_K_M.gguf", size: 1107409472, sha256: "b139949c5bd74937ad8ed8c8cf3d9ffb1e99c866c823204dc42c0d91fa181897", family: .qwen3),
        ModelFile(title: "Gemma 3 · 1B", repo: "unsloth/gemma-3-1b-it-GGUF", file: "gemma-3-1b-it-Q4_K_M.gguf", size: 806058272, sha256: "8270790f3ab69fdfe860b7b64008d9a19986d8df7e407bb018184caa08798ebd", family: .gemma3),
        ModelFile(title: "LFM 2.5 · 350M", repo: "LiquidAI/LFM2.5-350M-GGUF", file: "LFM2.5-350M-Q4_K_M.gguf", size: 229312224, sha256: "7e6f72643caafc9a68256686638c4d7916f2cec76d1df478d4c3ddcd95a6aed4", family: .lfm)
    ]

    static let gigaChatLightning = [
        ModelFile(title: "GigaChat 3.1 Lightning · Q4_K_M", repo: "ai-sage/GigaChat3.1-10B-A1.8B-GGUF",
                  file: "GigaChat3.1-10B-A1.8B-q4_K_M.gguf", size: 6_474_702_976,
                  sha256: "68a8732fb5cee04f83ebffd7924e15c534d4442c5a43d2ba9e2041fe310b8deb", family: .gigachat),
        ModelFile(title: "GigaChat 3.1 Lightning · Q6_K", repo: "ai-sage/GigaChat3.1-10B-A1.8B-GGUF",
                  file: "GigaChat3.1-10B-A1.8B-q6_K.gguf", size: 8_782_243_456,
                  sha256: "26da505491dae300f6521c669e2de582f576957eff355b534b8dae387d2ac9cc", family: .gigachat)
    ]

    fileprivate static let knownModels = featured + gigaChatLightning

    static func guess(_ name: String) -> ModelFamily {
        let compact = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if compact.contains("lfm3") { return .lfm3 }
        if compact.contains("lfm2") { return .lfm }
        if compact.contains("gemma4") { return .gemma4 }
        if compact.contains("gemma3") { return .gemma3 }
        if compact.contains("qwen35") { return .qwen35 }
        if compact.contains("qwen3") { return .qwen3 }
        if compact.contains("gigachat3110ba18b") || compact.contains("gigachat31lightning") { return .gigachat }
        return .auto
    }
}

private enum RetiredModels {
    // The original catalog could install these files before persisting a model index.
    static let legacy = [
        ModelFile(title: "Gemma 4 Mobile · E2B", repo: "unsloth/gemma-4-E2B-it-qat-mobile-GGUF",
                  file: "gemma-4-E2B-it-qat-UD-Q2_K_XL.gguf", size: 2186186784,
                  sha256: "0a5bbc20f91f92da96ab4870fa71b356c45b8500a7b8b9c3e0eb48359b72da28", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 985654080,
                                   sha256: "13c8966d1635d02e6727f27402880614906fa291850c07feda18dbcddf2291b6")),
        ModelFile(title: "Gemma 4 Mobile · E4B", repo: "unsloth/gemma-4-E4B-it-qat-mobile-GGUF",
                  file: "gemma-4-E4B-it-qat-UD-Q2_K_XL.gguf", size: 3219532192,
                  sha256: "79dde517866cfbb5c00230b530de17910fc7fc78f8827554d0e14281ce5faf03", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 990372672,
                                   sha256: "6a255159ee4b01b304f633a57f017dd7d5a69d30fff52abb2614bf0813cef034"))
    ]

    static func isQ2(_ name: String) -> Bool {
        let quantization = #"(?i)(?:^|[^a-z0-9])(?:[it]?q[._ -]?2(?:k[sml]?|xxs|xs|s|m|l|nl|0)?|2(?:\.[0-9]+)?[._ -]?(?:bits?|bpw))(?=$|[^a-z0-9])"#
        return name.range(of: quantization, options: .regularExpression) != nil
    }

    static func contains(_ model: ModelFile) -> Bool {
        contains(file: model.file, sha256: model.sha256)
    }

    static func contains(file: String, sha256: String) -> Bool {
        legacy.contains { $0.sha256 == sha256.lowercased() } || (file.lowercased().hasSuffix(".gguf") && isQ2(file))
    }

    static func removeFiles(in directory: URL, for models: [ModelFile], keeping references: [ModelFile]) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let values = try? directory.resourceValues(forKeys: keys),
              values.isDirectory == true, values.isSymbolicLink == false else { return }
        let shared = Set(references.flatMap(\.assets).map(\.sha256))
        for asset in models.filter({ $0.weight.hasValidSHA256 }).flatMap(\.assets)
            where asset.format == .gguf && !shared.contains(asset.sha256) && asset.isInstalled(in: directory) {
            try? FileManager.default.removeItem(at: asset.localURL(in: directory))
        }
    }
}

struct PausedModelDownload: Identifiable {
    let model: ModelFile
    let bytes: Int64

    var id: String { model.id }
    var formattedBytes: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

struct ModelDownloadStaging {
    let root: URL
    var modelDirectory = ModelFile.directory
    var removesOrphans = true
    private let files = FileManager.default

    static func removeLegacyTemporaryDownloads(in folder: URL) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        else { return }
        let prefix = "CFNetworkDownload_"
        let suffix = ".tmp"
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count,
                  let values = try? entry.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  hasGGUFHeader(entry) else { continue }
            try? files.removeItem(at: entry)
        }
    }

    private static func hasGGUFHeader(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 24), header.count == 24,
              header.prefix(4).elementsEqual("GGUF".utf8),
              header[4...7].elementsEqual([2, 0, 0, 0]) || header[4...7].elementsEqual([3, 0, 0, 0])
        else { return false }
        return header[8..<16].contains { $0 != 0 }
    }

    func prepare(_ model: ModelFile) throws {
        guard !RetiredModels.contains(model) else { throw SuperGemError("Модели Q2 больше не поддерживаются.") }
        guard Self.valid(model) else { throw SuperGemError("Неверные данные загрузки модели.") }
        let folder = directory(for: model)
        let metadata = folder.appendingPathComponent("model.json")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        guard isDirectory(root) else { throw SuperGemError("Папка загрузки модели недоступна.") }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        guard isDirectory(folder) else { throw SuperGemError("Папка загрузки модели недоступна.") }
        let metadataKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        if let values = try? metadata.resourceValues(forKeys: metadataKeys) {
            guard values.isRegularFile == true, values.isSymbolicLink == false else {
                throw SuperGemError("Файл состояния загрузки модели недоступен.")
            }
            let stored = (try? Data(contentsOf: metadata)).flatMap { try? JSONDecoder().decode(ModelFile.self, from: $0) }
            if stored == model { return }
            guard removesOrphans || stored?.id == model.id else {
                throw SuperGemError("Путь к файлу состояния загрузки уже занят.")
            }
        }
        try JSONEncoder().encode(model).write(to: metadata, options: .atomic)
    }

    func partialURL(for model: ModelFile, sha256: String) -> URL {
        // A mutable repository path may later name a different asset.
        directory(for: model).appendingPathComponent(sha256 + ".partial")
    }

    func discard(_ model: ModelFile) throws {
        let folder = directory(for: model)
        do {
            if removesOrphans { try files.removeItem(at: folder) }
            else { try discardOwnedFiles(of: model, in: folder) }
        }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private func discardOwnedFiles(of model: ModelFile, in folder: URL) throws {
        let metadata = folder.appendingPathComponent("model.json")
        guard Self.valid(model), isDirectory(root), isDirectory(folder),
              let values = try? metadata.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let data = try? Data(contentsOf: metadata),
              let stored = try? JSONDecoder().decode(ModelFile.self, from: data),
              stored.id == model.id else { return }
        for asset in model.assets {
            let part = partialURL(for: model, sha256: asset.sha256)
            if let values = try? part.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true {
                try files.removeItem(at: part)
            }
        }
        try files.removeItem(at: metadata)
        if try files.contentsOfDirectory(atPath: folder.path).isEmpty { try files.removeItem(at: folder) }
    }

    private func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    func restore(retiring: (ModelFile) -> Void = { _ in }) -> [PausedModelDownload] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let rootValues = try? root.resourceValues(forKeys: keys),
              rootValues.isDirectory == true, rootValues.isSymbolicLink == false,
              let folders = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        else { return [] }
        return folders.compactMap { folder in
            let metadata = folder.appendingPathComponent("model.json")
            let values = try? folder.resourceValues(forKeys: keys)
            let metadataKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            let metadataValues = try? metadata.resourceValues(forKeys: metadataKeys)
            let stored: ModelFile? = if values?.isDirectory == true, values?.isSymbolicLink == false,
                                        metadataValues?.isRegularFile == true, metadataValues?.isSymbolicLink == false,
                                        let data = try? Data(contentsOf: metadata),
                                        let model = try? JSONDecoder().decode(ModelFile.self, from: data),
                                        model.id == folder.lastPathComponent { model } else { nil }
            if let retired = stored, RetiredModels.contains(retired) {
                retiring(retired)
                if removesOrphans, retired.weight.hasValidSHA256 {
                    removeRetiredParts(of: retired, in: folder, metadata: metadata)
                }
                return nil
            }
            if let retired = RetiredModels.legacy.first(where: { $0.id == folder.lastPathComponent }) {
                if removesOrphans, values?.isDirectory == true, values?.isSymbolicLink == false {
                    removeRetiredParts(of: retired, in: folder, metadata: nil)
                }
                return nil
            }
            guard let model = stored, Self.valid(model) else {
                if removesOrphans { try? files.removeItem(at: folder) }
                return nil
            }
            return recover(model)
        }.sorted { $0.model.title.localizedStandardCompare($1.model.title) == .orderedAscending }
    }

    func recover(_ model: ModelFile) -> PausedModelDownload? {
        guard !RetiredModels.contains(model) else { return nil }
        let folder = directory(for: model)
        let missing = model.assets.filter { !$0.isInstalled(in: modelDirectory) }
        let parts = missing.map { partialURL(for: model, sha256: $0.sha256).lastPathComponent }
        if removesOrphans, let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent != "model.json" && !parts.contains(entry.lastPathComponent) {
                try? files.removeItem(at: entry)
            }
        }
        let bytes = missing.reduce(Int64.zero) { total, asset in
            total + savedBytes(for: asset, in: model)
        }
        guard bytes > 0 else {
            try? discard(model)
            return nil
        }
        return PausedModelDownload(model: model, bytes: bytes)
    }

    func savedBytes(for asset: ModelAsset, in model: ModelFile) -> Int64 {
        let url = partialURL(for: model, sha256: asset.sha256)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        else { return 0 }
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            if removesOrphans { try? files.removeItem(at: url) }
            return 0
        }
        guard let size = values.fileSize, size > 0, size <= asset.size else {
            try? files.removeItem(at: url)
            return 0
        }
        guard let file = try? FileHandle(forReadingFrom: url) else { return Int64(size) }
        defer { try? file.close() }
        let prefix = asset.format.header.prefix(size)
        do {
            if try file.read(upToCount: prefix.count) != prefix {
                try? files.removeItem(at: url)
                return 0
            }
        } catch {
            return Int64(size)
        }
        return Int64(size)
    }

    private func directory(for model: ModelFile) -> URL {
        root.appendingPathComponent(model.id, isDirectory: true)
    }

    private func removeRetiredParts(of model: ModelFile, in folder: URL, metadata: URL?) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        for asset in model.assets where asset.hasValidSHA256 {
            let part = folder.appendingPathComponent(asset.sha256 + ".partial")
            guard let values = try? part.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false else { continue }
            try? files.removeItem(at: part)
        }
        // Keep any unrelated entries and the manifest that identifies the retired transfer.
        if let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
           entries.allSatisfy({ $0.lastPathComponent == metadata?.lastPathComponent }) {
            if let metadata { try? files.removeItem(at: metadata) }
            try? files.removeItem(at: folder)
        }
    }

    private static func valid(_ model: ModelFile) -> Bool {
        model.assets.allSatisfy { asset in
            (Int64(asset.format.header.count)..<1_000_000_000_000).contains(asset.size) && asset.hasValidSHA256
        } && model.projection?.sha256 != model.sha256 && (!model.isLiteRT || model.projector == nil)
    }
}

enum HuggingFace {
    private struct Repository: Decodable { let id: String }
    private struct Metadata: Decodable {
        struct Entry: Decodable {
            struct LFS: Decodable {
                let sha256: String
                let size: Int64
                var isValid: Bool {
                    size > 0 && size < 1_000_000_000_000 && sha256.utf8.count == 64
                        && sha256.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
                }
            }
            let rfilename: String
            let lfs: LFS?
        }
        let siblings: [Entry]
    }

    static func search(_ query: String, session: URLSession = .shared) async throws -> [String] {
        let url = URL(string: "https://huggingface.co/api/models")!.appending(queryItems: [
            .init(name: "search", value: query), .init(name: "filter", value: "gguf"),
            .init(name: "limit", value: "25"), .init(name: "sort", value: "downloads"),
            .init(name: "direction", value: "-1")
        ])
        let repositories = try await fetch([Repository].self, from: url, session: session).map(\.id)
            .filter { repo in
                !RetiredModels.isQ2((repo as NSString).lastPathComponent)
                    && !RetiredModels.legacy.contains { $0.repo.caseInsensitiveCompare(repo) == .orderedSame }
            }
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }
        let known = ModelFile.knownModels.filter { file in
            let name = (file.title + " " + file.repo).lowercased()
            return !file.isLiteRT && (repositories.contains(file.repo) || (!words.isEmpty && words.allSatisfy { name.contains($0) }))
        }
        var seen = Set<String>()
        let promoted = known.map(\.repo).filter { seen.insert($0).inserted }
        return promoted + repositories.filter { !promoted.contains($0) }
    }

    static func files(_ repository: String, session: URLSession = .shared) async throws -> [ModelFile] {
        let url = URL(string: "https://huggingface.co/api/models")!.appending(path: repository)
            .appending(queryItems: [.init(name: "blobs", value: "true")])
        let metadata = try await fetch(Metadata.self, from: url, session: session)
        let candidates = metadata.siblings.filter { entry in
            let name = entry.rfilename.lowercased()
            return name.hasSuffix(".gguf") && !name.contains("-of-") && !name.contains("lora")
                && !name.contains("adapter") && !name.hasPrefix("/")
                && !name.hasPrefix("mtp/") && !name.contains("mtp-") && !name.contains("-mtp.")
                && !name.split(separator: "/").contains("..") && entry.lfs?.isValid == true
                && !RetiredModels.contains(file: name, sha256: entry.lfs?.sha256 ?? "")
        }
        let knownRepository = ModelFile.featured.first { $0.repo.caseInsensitiveCompare(repository) == .orderedSame }
        let projectorEntries = candidates.filter { $0.rfilename.lowercased().contains("mmproj") }
        var seen = Set<String>()
        return candidates.compactMap { entry -> ModelFile? in
            let name = entry.rfilename.lowercased()
            guard !name.contains("mmproj"), let lfs = entry.lfs, seen.insert(lfs.sha256.lowercased()).inserted else { return nil }
            if let known = ModelFile.knownModels.first(where: { $0.sha256 == lfs.sha256.lowercased() }) {
                return known.isLiteRT ? nil : known
            }
            let title = String((entry.rfilename as NSString).lastPathComponent.dropLast(5))
            let family = ModelFile.guess(repository + "/" + name)
            let projector = knownRepository?.projector ?? searchProjector(projectorEntries, repository: repository, family: family)
            return .init(title: title, repo: repository, file: entry.rfilename, size: lfs.size,
                         sha256: lfs.sha256.lowercased(), family: family, projector: projector)
        }.sorted {
            let priority = ($0.file.localizedCaseInsensitiveContains("Q4_K_M"), $1.file.localizedCaseInsensitiveContains("Q4_K_M"))
            return priority.0 == priority.1 ? $0.size < $1.size : priority.0
        }
    }

    private static func searchProjector(_ entries: [Metadata.Entry], repository: String, family: ModelFamily) -> ModelProjector? {
        let repo = repository.lowercased()
        guard (family == .lfm3 && repo.contains("lfm3-vl") || family == .gemma4 || family == .qwen35) else { return nil }
        // Only choose recognized projector variants from a single-model repository.
        let preferred = family == .lfm3 ? ["-q8_0.gguf", "-f16.gguf", "-bf16.gguf"] : ["-f16.gguf", "-bf16.gguf"]
        for suffix in preferred {
            let matching = entries.filter { $0.rfilename.lowercased().hasSuffix(suffix) }
            guard matching.count == 1, let entry = matching.first, let lfs = entry.lfs else { continue }
            return ModelProjector(file: entry.rfilename, size: lfs.size, sha256: lfs.sha256.lowercased())
        }
        return nil
    }

    private static func fetch<T: Decodable>(_ type: T.Type, from url: URL, session: URLSession) async throws -> T {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SuperGemError("Не удалось получить каталог Hugging Face.")
        }
        return try JSONDecoder().decode(type, from: data)
    }
}

private enum TransferError: LocalizedError {
    case http(Int)
    case badRange
    case incomplete
    case rangeIgnored

    var canRetry: Bool {
        switch self {
        case .http(let code): return code == 408 || code == 429 || (500...599).contains(code)
        case .incomplete: return true
        case .badRange, .rangeIgnored: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .http(let code): return "Не удалось скачать файл с Hugging Face (HTTP \(code))."
        case .badRange, .rangeIgnored: return "Сервер вернул неверный диапазон файла. Обновите результаты поиска."
        case .incomplete: return "Соединение прервалось до окончания загрузки. Попробуйте ещё раз."
        }
    }
}

final class AssetTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let output: FileHandle
    private let size: Int64
    private let start: Int64
    private let update: @Sendable (Int64) -> Void
    private var completion: CheckedContinuation<Void, Error>?
    private var written: Int64
    private var lastUpdate: Int64
    private var failure: Error?
    private var responseEnd: Int64 = 0

    init(output: FileHandle, size: Int64, offset: Int64, update: @escaping @Sendable (Int64) -> Void) {
        self.output = output
        self.size = size
        start = offset
        written = offset
        lastUpdate = offset
        self.update = update
    }

    static func fetch(from url: URL, size: Int64, to partial: URL, offset: Int64,
                      configuration: URLSessionConfiguration = .ephemeral,
                      update: @escaping @Sendable (Int64) -> Void) async throws {
        if offset == 0 && !FileManager.default.createFile(atPath: partial.path, contents: nil) {
            throw SuperGemError("Не удалось создать файл загрузки.")
        }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        try output.seek(toOffset: UInt64(offset))
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        var stalled = 0
        var restarted = false
        while true {
            try Task.checkCancellation()
            let offset = Int64(try output.offset())
            if offset == size { return }
            do {
                let transfer = AssetTransfer(output: output, size: size, offset: offset, update: update)
                try await transfer.fetchRange(url, configuration: configuration)
                stalled = 0
            } catch TransferError.rangeIgnored where !restarted {
                try Task.checkCancellation()
                try output.truncate(atOffset: 0)
                try output.seek(toOffset: 0)
                update(0)
                restarted = true
                stalled = 0
            } catch {
                try Task.checkCancellation()
                guard shouldRetry(error) else { throw error }
                if Int64(try output.offset()) > offset { stalled = 0 } else { stalled += 1 }
                guard stalled < 4 else { throw error }
                try await Task.sleep(for: .milliseconds(stalled == 0 ? 150 : 600 * stalled))
            }
        }
    }

    private static func shouldRetry(_ error: Error) -> Bool {
        if let transfer = error as? TransferError { return transfer.canRetry }
        let network = error as NSError
        guard network.domain == NSURLErrorDomain else { return false }
        return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed].contains(URLError.Code(rawValue: network.code))
    }

    // Each attempt resumes at the last byte written. Delegate callbacks serialize disk access.
    private func fetchRange(_ url: URL, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: rangeRequest(URLRequest(url: url)))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                session.delegateQueue.addOperation { [self] in
                    completion = pending
                    if task.state == .canceling || task.state == .completed {
                        completion = nil
                        pending.resume(throwing: CancellationError())
                    } else { task.resume() }
                }
            }
        } onCancel: {
            session.delegateQueue.addOperation { task.cancel() }
        }
    }

    private func rangeRequest(_ original: URLRequest) -> URLRequest {
        var request = original
        if start > 0 { request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? rangeRequest(request) : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = URLError(.badServerResponse)
            completionHandler(.cancel)
            return
        }
        do { responseEnd = try Self.responseEnd(http, offset: start, size: size) }
        catch { failure = error }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    static func responseEnd(_ response: HTTPURLResponse, offset: Int64, size: Int64) throws -> Int64 {
        let status = response.statusCode
        if status == 416 { throw TransferError.badRange }
        guard status == 200 || status == 206 else { throw TransferError.http(status) }
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity" else { throw TransferError.badRange }
        let range = response.value(forHTTPHeaderField: "Content-Range")
        let length = response.expectedContentLength
        if status == 200 {
            guard range == nil, length < 0 || length == size else { throw TransferError.badRange }
            guard offset == 0 else { throw TransferError.rangeIgnored }
            return size
        }
        guard let range, range.lowercased().hasPrefix("bytes ") else { throw TransferError.badRange }
        let parts = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Int64(parts[1]) == size else { throw TransferError.badRange }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, Int64(bounds[0]) == offset,
              let last = Int64(bounds[1]), (offset..<size).contains(last),
              length < 0 || length == last - offset + 1 else { throw TransferError.badRange }
        return last + 1
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard Int64(data.count) <= responseEnd - written else {
            failure = TransferError.badRange
            dataTask.cancel()
            return
        }
        do {
            try output.write(contentsOf: data)
            written += Int64(data.count)
            if written - lastUpdate >= 64_000 || written == size {
                lastUpdate = written
                update(written)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let completion else { return }
        self.completion = nil
        if let error = failure ?? error {
            completion.resume(throwing: error)
        } else if written == responseEnd {
            completion.resume()
        } else {
            completion.resume(throwing: TransferError.incomplete)
        }
    }
}

#if !SUPERGEM_STUDIO
struct ProviderCredential {
    static let legacyAccount = "chatProvider"
    var read: (String) -> String?
    var write: (String?, String) throws -> Void

    static let keychain = Self(read: ToolSecrets.get, write: ToolSecrets.set)
}

struct SavedProvider: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var profile: RemoteProfile
    var models: [RemoteProfile]
    fileprivate var credentialID: UUID
    fileprivate var legacyKeyPending = false
    // A manually entered model must still work when the server does not list it.
    fileprivate var selectedFromCatalog: Bool?
    var hasCatalogSelection: Bool {
        !profile.model.isEmpty && (selectedFromCatalog ?? models.contains(profile))
    }

    fileprivate var account: String {
        "chatProvider." + id.uuidString + "." + credentialID.uuidString
    }

    fileprivate func key(using credential: ProviderCredential) -> String? {
        credential.read(account) ?? (legacyKeyPending ? credential.read(ProviderCredential.legacyAccount) : nil)
    }

    fileprivate func tag(_ value: RemoteProfile, session: UUID? = nil) -> RemoteProfile {
        var value = value
        value.providerID = id
        value.providerSession = session
        value.usesLegacyGenerationSettings = profile.usesLegacyGenerationSettings
        return value
    }
}

struct SavedProviderState: Codable {
    private static let storageKey = "savedCloudProviders"
    var providers: [SavedProvider] = []
    var activeID: UUID?
    var session = UUID()

    var active: SavedProvider? {
        providers.first { $0.id == activeID }
    }

    static func open(defaults: UserDefaults, credential: ProviderCredential) -> Self {
        var store: Self
        if let data = defaults.data(forKey: storageKey) {
            store = (try? JSONDecoder().decode(Self.self, from: data)) ?? .init()
        } else {
            store = .init()
            guard let legacy = defaults.data(forKey: "remoteProfile"),
                  (try? JSONDecoder().decode(RemoteProfile.self, from: legacy)) != nil else { return store }
            var profile = RemoteProfile.load(defaults: defaults)
            guard let endpoint = profile.endpoint else { return store }
            profile.usesLegacyGenerationSettings = true
            let id = UUID()
            let models = defaults.data(forKey: "cloudModels")
                .flatMap { try? JSONDecoder().decode([RemoteProfile].self, from: $0) } ?? []
            var migrated = SavedProvider(id: id, name: Self.defaultName(for: profile),
                                         profile: profile, models: [], credentialID: UUID(),
                                         legacyKeyPending: true)
            migrated.models = models.filter {
                $0.endpoint == endpoint && CloudDiscovery.isChatModel(base: $0.base, model: $0.model)
            }.map { migrated.tag($0) }
            store.providers = [migrated]
            store.activeID = id
            guard (try? store.persist(in: defaults)) != nil else { return store }
            defaults.removeObject(forKey: "remoteProfile")
            defaults.removeObject(forKey: "cloudModels")
        }
        if let index = store.providers.firstIndex(where: \.legacyKeyPending),
           let old = credential.read(ProviderCredential.legacyAccount) {
            // Commit the new account before releasing the legacy key. A failed
            // Keychain migration can be retried on the next launch.
            let provider = store.providers[index]
            do {
                try credential.write(old, provider.account)
                try credential.write(nil, ProviderCredential.legacyAccount)
                store.providers[index].legacyKeyPending = false
                try store.persist(in: defaults)
            } catch {
                store.providers[index].legacyKeyPending = true
            }
        }
        return store
    }

    func persist(in defaults: UserDefaults) throws {
        let data = try JSONEncoder().encode(self)
        defaults.set(data, forKey: Self.storageKey)
    }

    static func defaultName(for profile: RemoteProfile) -> String {
        CloudDiscovery.isOpenAI(profile.base) ? "OpenAI" : profile.endpoint?.host ?? "Сервер"
    }

    static func key(for profile: RemoteProfile, defaults: UserDefaults = .standard,
                    credential: ProviderCredential = .keychain) throws -> String? {
        guard defaults.string(forKey: "selectedModel") == "external",
              let data = defaults.data(forKey: storageKey),
              let store = try? JSONDecoder().decode(Self.self, from: data),
              let provider = store.active, profile.providerID == provider.id,
              profile.providerSession == store.session, profile.base == provider.profile.base,
              profile.endpoint == provider.profile.endpoint, profile.model == provider.profile.model else {
            throw SuperGemError("Сервер изменился. Выберите модель заново.")
        }
        let key = provider.key(using: credential)
        if CloudDiscovery.isOpenAI(profile.base), key == nil {
            throw SuperGemError("Укажите ключ OpenAI в настройках сервера.")
        }
        return key
    }
}

@MainActor
final class ModelCatalog: ObservableObject {
    @Published private(set) var installed: [ModelFile] = []
    @Published private(set) var downloading: ModelFile?
    @Published private(set) var paused: [PausedModelDownload] = []
    @Published private var incompleteCleanup = false
    var hasModelDownloads: Bool {
        !installed.isEmpty || !paused.isEmpty || downloading != nil || incompleteCleanup
    }
    @Published private(set) var progress: Double = 0
    @Published private(set) var transferPart = ""
    @Published private(set) var isVerifying = false
    @Published private(set) var isCancelling = false
    @Published private(set) var isPausing = false
    @Published private(set) var capabilities = ModelCapabilities()
    @Published private var inspecting = Set<String>()
    var checkingModel: Bool { inspecting.contains(selection) }
    @Published private var profiles: [String: ModelMetadata.Inspection] = [:]
    @Published var error: String?
    @Published private var providerState: SavedProviderState
    var providers: [SavedProvider] { providerState.providers }
    var activeProviderID: UUID? { providerState.activeID }
    var remoteProfile: RemoteProfile {
        guard let active = providerState.active else { return RemoteProfile() }
        return active.tag(active.profile, session: providerState.session)
    }
    var cloudModels: [RemoteProfile] { providerState.active?.models ?? [] }
    var hasProviderKey: Bool { providerState.active?.key(using: credential) != nil }
    var providerConfigured: Bool { providerState.active != nil }
    @Published private(set) var providerRevision = 0
    private let credential: ProviderCredential
    private var cloudRefresh: [UUID: UUID] = [:]
    private var localSelectionAfterProviderChange: String {
        installed.first?.id ?? ""
    }
    @Published var selection: String {
        didSet {
            defaults.set(selection, forKey: "selectedModel")
            capabilities = profiles[selection]?.capabilities ?? ModelCapabilities()
        }
    }
    private var transfer: Task<Void, Never>?
    private var transferID: UUID?
    private var inspection: Task<Void, Never>?
    private let defaults: UserDefaults
    private let directory: URL
    private let cachesDirectory: URL
    private let staging: ModelDownloadStaging
    static let remote = "external"
    var current: ModelFile? {
        guard var model = installed.first(where: { $0.id == selection }) else { return nil }
        if let inspection = profiles[model.id] { model.family = inspection.family }
        return model
    }
    var isRemote: Bool {
        selection == Self.remote && providerConfigured
            && CloudDiscovery.isChatModel(base: remoteProfile.base, model: remoteProfile.model)
    }
    var selectionID: String {
        isRemote ? GenerationSettings.key(fileID: selection, remote: remoteProfile) : selection
    }
    var formattedProgress: String {
        progress.formatted(.percent.precision(.fractionLength(2)).locale(Locale(identifier: "ru_RU")))
    }

    init(defaults: UserDefaults = .standard, directory: URL = ModelFile.directory,
         temporaryDirectory: URL = FileManager.default.temporaryDirectory, cachesDirectory: URL = .cachesDirectory,
         credential: ProviderCredential = .keychain) {
        self.defaults = defaults
        self.credential = credential
        providerState = SavedProviderState.open(defaults: defaults, credential: credential)
        self.directory = directory
        self.cachesDirectory = cachesDirectory
        staging = ModelDownloadStaging(root: directory.appendingPathComponent(".staging", isDirectory: true),
                                       modelDirectory: directory)
        selection = defaults.string(forKey: "selectedModel") ?? ""
        // Device installs can also contain models transferred by Xcode.
        let directoryValues = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let hasModelsDirectory = directoryValues?.isDirectory == true && directoryValues?.isSymbolicLink == false
        if hasModelsDirectory {
            var directory = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        let extra = (try? JSONDecoder().decode([ModelFile].self, from: defaults.data(forKey: "modelIndex") ?? Data())) ?? []
        let retained = extra.filter { !RetiredModels.contains($0) }
        let transferredGigaChatIDs = Set(ModelFile.gigaChatLightning.map(\.id)).subtracting(retained.map(\.id))
        var retired = RetiredModels.legacy + extra.filter(RetiredModels.contains)
        if hasModelsDirectory {
            let installedModels = (ModelFile.knownModels + retained).filter { $0.weight.isInstalled(in: directory) }
            var seen = Set<String>()
            installed = installedModels.filter { seen.insert($0.id).inserted }
            paused = staging.restore { retired.append($0) }
            RetiredModels.removeFiles(in: directory, for: retired, keeping: installedModels + paused.map(\.model))
        }
        if retained.count != extra.count { defaults.set(try? JSONEncoder().encode(retained), forKey: "modelIndex") }
        ModelDownloadStaging.removeLegacyTemporaryDownloads(in: temporaryDirectory)
        if !isRemote && current == nil {
            let wasRetired = retired.contains { $0.id == selection }
            let quality = wasRetired ? installed.first(where: \.isGemmaE2BQuality) : nil
            let fallback = quality?.id ?? installed.first { !transferredGigaChatIDs.contains($0.id) }?.id ?? ""
            if selection != fallback { selection = fallback }
            if wasRetired { defaults.set(selection, forKey: "selectedModel") }
        }
        refreshCapabilities()
    }

    func installedCapabilities(_ model: ModelFile) -> ModelCapabilities? { profiles[model.id]?.capabilities }
    func installedWeightURL(_ model: ModelFile) -> URL { model.weight.localURL(in: directory) }

    // GGUF and LiteRT editions share a catalogue title. Pick a single edition
    // for the shelf, but always use the exact weight ID for download state.
    var recommendations: [ModelFile] {
        let variants = ModelFile.featured.filter(\.isPriority)
        let installedIDs = Set(installed.map(\.id))
        return variants.filter { !$0.isLiteRT }.map { standard in
            let available = variants.filter {
                $0.title == standard.title && installedIDs.contains($0.id)
            }
            let ready = available.filter { $0.isLiteRT || $0.projectorURL(in: directory) != nil }
            return ready.first { $0.id == selection }
                ?? ready.first { $0.id == standard.id }
                ?? ready.first ?? standard
        }
    }

    func missingProjector(for model: ModelFile) -> ModelFile? {
        guard let installed = installed.first(where: { $0.id == model.id }),
              downloading?.id != model.id, !paused.contains(where: { $0.id == model.id }) else { return nil }
        let bundle = installed.projector == nil ? model : installed
        guard bundle.projector != nil, bundle.projectorURL(in: directory) == nil else { return nil }
        return bundle
    }

    func hasKey(for providerID: UUID) -> Bool {
        providers.first { $0.id == providerID }?.key(using: credential) != nil
    }

    func selectRemote(_ profile: RemoteProfile) throws {
        guard let id = activeProviderID else { throw Self.staleProvider }
        try selectRemote(profile, providerID: id, requireSavedModel: false)
    }

    func selectRemote(_ profile: RemoteProfile, providerID: UUID) throws {
        try selectRemote(profile, providerID: providerID, requireSavedModel: true)
    }

    private func selectRemote(_ profile: RemoteProfile, providerID: UUID, requireSavedModel: Bool) throws {
        guard let index = providers.firstIndex(where: { $0.id == providerID }) else { throw Self.staleProvider }
        let provider = providers[index]
        guard !profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profile.endpoint != nil, profile.base == provider.profile.base,
              profile.providerID == nil || profile.providerID == providerID else { throw Self.staleProvider }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw SuperGemError("Эта модель не поддерживает чат.")
        }
        if CloudDiscovery.isOpenAI(profile.base), provider.key(using: credential) == nil {
            throw SuperGemError("В настройках сервера укажите API-ключ OpenAI.")
        }
        var model = profile
        if requireSavedModel {
            let saved = provider.profile.model == profile.model ? provider.profile
                : provider.models.first(where: { $0.model == profile.model })
            guard let saved else { throw Self.staleProvider }
            model = saved
        }
        var next = providerState
        let changedProvider = next.activeID != providerID
        let changedModel = next.active?.profile.model != model.model
        if changedProvider || changedModel { next.session = UUID() }
        next.activeID = providerID
        model.providerID = providerID
        model.providerSession = nil
        model.usesLegacyGenerationSettings = provider.profile.usesLegacyGenerationSettings
        next.providers[index].profile = model
        next.providers[index].selectedFromCatalog = requireSavedModel &&
            (provider.profile.model != model.model || provider.hasCatalogSelection)
        try publish(next)
        if changedProvider {
            cloudRefresh = [:]
            providerRevision += 1
        }
        selection = Self.remote
    }

    func saveProvider(_ profile: RemoteProfile, newKey: String?) throws {
        try saveProvider(profile, newKey: newKey,
                         name: providerState.active?.name ?? SavedProviderState.defaultName(for: profile),
                         editing: activeProviderID)
    }

    @discardableResult
    func saveProvider(_ profile: RemoteProfile, newKey: String?, name: String, editing id: UUID?) throws -> UUID {
        guard let endpoint = profile.endpoint else {
            throw SuperGemError("Укажите полный HTTPS-адрес API или адрес сервера в локальной сети.")
        }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              profile.model.isEmpty || CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw SuperGemError("Для переписки нужна чат-модель.")
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SuperGemError("Введите название сервера.")
        }
        let value = newKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value?.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SuperGemError("Проверьте формат ключа API.")
        }
        let index = id.flatMap { id in providers.firstIndex { $0.id == id } }
        if id != nil && index == nil { throw Self.staleProvider }
        let previous = index.map { providers[$0] }
        let changedEndpoint = previous?.profile.endpoint != endpoint
        let changedBase = previous?.profile.base != profile.base
        let replaceKey = value != nil || changedEndpoint
        let invalidatesModels = changedBase || replaceKey

        var saved = SavedProvider(id: previous?.id ?? UUID(), name: name, profile: profile,
                                  models: invalidatesModels ? [] : previous?.models ?? [],
                                  credentialID: replaceKey ? UUID() : previous?.credentialID ?? UUID(),
                                  legacyKeyPending: !replaceKey && previous?.legacyKeyPending == true)
        saved.profile.providerID = saved.id
        saved.profile.providerSession = nil
        saved.profile.usesLegacyGenerationSettings = previous?.profile.usesLegacyGenerationSettings
        saved.selectedFromCatalog = previous?.hasCatalogSelection == true && previous?.profile == saved.profile

        var next = providerState
        if let index { next.providers[index] = saved }
        else { next.providers.append(saved) }
        if next.activeID == nil { next.activeID = saved.id }
        let changedActive = next.activeID == saved.id && (previous == nil || changedEndpoint || changedBase
            || replaceKey || previous?.profile.model != profile.model)
        if changedActive { next.session = UUID() }

        if let value, !value.isEmpty { try credential.write(value, saved.account) }
        do {
            if let previous, replaceKey { try deleteKey(previous) }
            if changedActive && selection == Self.remote { selection = localSelectionAfterProviderChange }
            try publish(next)
        } catch {
            if let value, !value.isEmpty { try? credential.write(nil, saved.account) }
            throw error
        }
        if invalidatesModels { cloudRefresh.removeValue(forKey: saved.id) }
        if changedActive { providerRevision += 1 }
        return saved.id
    }

    func activateProvider(_ id: UUID) throws {
        guard providers.contains(where: { $0.id == id }) else { throw Self.staleProvider }
        guard activeProviderID != id else { return }
        var next = providerState
        next.activeID = id
        next.session = UUID()
        if selection == Self.remote { selection = localSelectionAfterProviderChange }
        try publish(next)
        cloudRefresh = [:]
        providerRevision += 1
    }

    func removeProvider(_ id: UUID) throws {
        guard let provider = providers.first(where: { $0.id == id }) else { throw Self.staleProvider }
        var next = providerState
        next.providers.removeAll { $0.id == id }
        let wasActive = next.activeID == id
        if wasActive {
            next.activeID = next.providers.first?.id
            next.session = UUID()
        }
        try deleteKey(provider)
        if wasActive && selection == Self.remote { selection = localSelectionAfterProviderChange }
        try publish(next)
        cloudRefresh.removeValue(forKey: id)
        if wasActive { providerRevision += 1 }
    }

    func refreshCloudModels(configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard let id = activeProviderID else { throw SuperGemError("Сначала сохраните настройки сервера.") }
        try await refreshCloudModels(for: id, configuration: configuration)
    }

    func refreshCloudModels(for id: UUID, configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard let provider = providers.first(where: { $0.id == id }) else { throw Self.staleProvider }
        let token = UUID()
        let key = provider.key(using: credential)
        if CloudDiscovery.isOpenAI(provider.profile.base), key == nil {
            throw SuperGemError("Укажите ключ OpenAI в настройках сервера.")
        }
        cloudRefresh[id] = token
        defer { if cloudRefresh[id] == token { cloudRefresh.removeValue(forKey: id) } }
        let models = try await CloudDiscovery.list(base: provider.profile.base, key: key, configuration: configuration)
        try Task.checkCancellation()
        guard cloudRefresh[id] == token, let index = providers.firstIndex(where: { $0.id == id }) else {
            throw CancellationError()
        }
        var next = providerState
        // Selection may have changed while the server was answering. Resolve
        // against the current profile, keeping manual IDs and overrides intact.
        let current = next.providers[index]
        let refreshed = models.map { current.tag($0) }
        next.providers[index].models = refreshed
        var lostActiveModel = false
        if current.hasCatalogSelection {
            if let updated = refreshed.first(where: { $0.model == current.profile.model }) {
                next.providers[index].profile = updated
            } else {
                let empty = CloudDiscovery.inferred(base: current.profile.base, model: "")
                next.providers[index].profile = current.tag(empty)
                next.providers[index].selectedFromCatalog = false
                if next.activeID == id {
                    next.session = UUID()
                    lostActiveModel = true
                }
            }
        }
        try publish(next)
        if lostActiveModel {
            if selection == Self.remote { selection = "" }
            providerRevision += 1
        }
    }

    private static var staleProvider: SuperGemError {
        SuperGemError("Этот список устарел. Обновите модели сервера.")
    }

    private func deleteKey(_ provider: SavedProvider) throws {
        try credential.write(nil, provider.account)
        if provider.legacyKeyPending { try credential.write(nil, ProviderCredential.legacyAccount) }
    }

    private func publish(_ next: SavedProviderState) throws {
        try next.persist(in: defaults)
        providerState = next
    }

    private func refreshCapabilities() {
        inspection?.cancel()
        let currentID = selection
        let models = installed.sorted { $0.id == currentID && $1.id != currentID }
        let ids = Set(installed.map(\.id))
        profiles = profiles.filter { ids.contains($0.key) }
        let modelsToInspect = models.filter { model in
            guard let capabilities = model.builtInCapabilities else { return true }
            profiles[model.id] = .init(family: model.family, capabilities: capabilities)
            return false
        }
        inspecting = Set(modelsToInspect.map(\.id))
        capabilities = profiles[currentID]?.capabilities ?? ModelCapabilities()
        let directory = directory
        inspection = Task { [weak self] in
            for model in modelsToInspect {
                guard !Task.isCancelled else { return }
                let reader = Task.detached(priority: .userInitiated) {
                    try? ModelMetadata.inspect(weight: model.weight.localURL(in: directory),
                                               projector: model.projectorURL(in: directory))
                }
                let value = await withTaskCancellationHandler(operation: { await reader.value }, onCancel: { reader.cancel() })
                guard let self, !Task.isCancelled else { return }
                self.profiles[model.id] = value
                self.inspecting.remove(model.id)
                if model.id == self.selection { self.capabilities = value?.capabilities ?? ModelCapabilities() }
            }
        }
    }

    func download(_ choice: ModelFile) {
        guard transfer == nil else { return }
        guard !RetiredModels.contains(choice) else {
            error = "Модели Q2 больше не поддерживаются."
            return
        }
        let incumbent = installed.first { $0.id == choice.id }
        let model = paused.first(where: { $0.id == choice.id })?.model
            ?? ModelFile.knownModels.first { $0.id == choice.id }
            ?? (incumbent?.projector == nil && choice.projector != nil ? choice : incumbent ?? choice)
        let missing = model.assets.filter { !$0.isInstalled(in: directory) }
        guard !missing.isEmpty else {
            if incumbent != model { finishInstallation(model) }
            updatePaused(model)
            return
        }
        let id = UUID()
        transferID = id
        downloading = model
        progress = 0
        error = nil
        transfer = Task { [self] in
            var verified: [(ModelAsset, URL)] = []
            var committing = false
            defer {
                if isCancelling {
                    do { try staging.discard(model) }
                    catch { self.error = error.localizedDescription }
                }
                updatePaused(model)
                downloading = nil
                transfer = nil
                transferID = nil
                isVerifying = false
                isCancelling = false
                isPausing = false
                transferPart = ""
            }
            do {
                try Task.checkCancellation()
                try staging.prepare(model)
                let size = missing.reduce(Int64.zero) { $0 + $1.size }
                let offsets = missing.map { staging.savedBytes(for: $0, in: model) }
                let saved = offsets.reduce(0, +)
                try Self.prepareStorage(in: directory, expectedBytes: size - saved)
                var completed: Int64 = 0
                for (index, asset) in missing.enumerated() {
                    try Task.checkCancellation()
                    isVerifying = false
                    transferPart = asset.sha256 == model.weight.sha256 ? "Модель" : "Модуль зрения"
                    let earlier = completed
                    let laterSaved = offsets.dropFirst(index + 1).reduce(0, +)
                    let alreadySaved = earlier + laterSaved
                    let part = transferPart
                    let partial = staging.partialURL(for: model, sha256: asset.sha256)
                    progress = Double(alreadySaved + offsets[index]) / Double(size)
                    try await AssetTransfer.fetch(from: asset.downloadURL, size: asset.size, to: partial,
                                                  offset: offsets[index]) { [weak self] bytes in
                        let fraction = Double(alreadySaved + bytes) / Double(size)
                        Task { @MainActor in
                            guard let self, self.transferID == id, self.transferPart == part, !self.isVerifying else { return }
                            self.progress = fraction
                        }
                    }
                    completed += asset.size
                    progress = Double(completed + laterSaved) / Double(size)
                    isVerifying = true
                    do {
                        try await Self.check(partial, asset: asset)
                    } catch let invalid as ModelIntegrityError {
                        try FileManager.default.removeItem(at: partial)
                        throw invalid
                    }
                    verified.append((asset, partial))
                }
                try Task.checkCancellation()
                // Recover a published weight if the app stops between the file moves.
                save(pending: model)
                committing = true
                try Self.commit(verified, in: directory)
                finishInstallation(model)
            } catch {
                if committing {
                    if model.weight.isInstalled(in: directory) { finishInstallation(model) }
                    else { save() }
                }
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func pause() {
        guard let transfer, !isCancelling, !isPausing else { return }
        isPausing = true
        transfer.cancel()
    }

    func cancel() {
        guard let transfer, let downloading, !isCancelling, !isPausing else { return }
        isCancelling = true
        transfer.cancel()
        // Unlink staging immediately so a relaunch during cancellation cannot restore the transfer.
        // An open file handle remains valid until the transfer closes it.
        try? staging.discard(downloading)
    }

    func deletePartial(_ model: ModelFile) {
        guard downloading?.id != model.id else { return }
        do {
            try staging.discard(model)
            updatePaused(model)
        } catch { self.error = error.localizedDescription }
    }

    private func updatePaused(_ model: ModelFile) {
        paused.removeAll { $0.id == model.id }
        if let item = staging.recover(model) { paused.append(item) }
        paused.sort { $0.model.title.localizedStandardCompare($1.model.title) == .orderedAscending }
    }

    func remove(_ model: ModelFile) {
        // A shared projector in use by a transfer must survive until it finishes.
        guard downloading == nil, model.weight.hasValidSHA256 else { return }
        do {
            try FileManager.default.removeItem(at: model.weight.localURL(in: directory))
            installed.removeAll { $0.id == model.id }
            if let projection = model.projection, projection.hasValidSHA256,
               !installed.contains(where: { $0.projector?.sha256 == projection.sha256 }),
               FileManager.default.fileExists(atPath: projection.localURL(in: directory).path) {
                try FileManager.default.removeItem(at: projection.localURL(in: directory))
            }
            if model.isLiteRT { try removeLiteRTCache(for: model) }
        } catch { self.error = error.localizedDescription }
        if selection == model.id && current == nil { selection = installed.first?.id ?? "" }
        save()
        refreshCapabilities()
    }

    func removeAllModels() {
        guard transfer == nil else {
            error = "Приостановите или завершите текущую загрузку."
            return
        }
        let files = FileManager.default
        var failures: [String] = []
        func attempt(_ operation: () throws -> Void) {
            do { try operation() }
            catch { failures.append(error.localizedDescription) }
        }
        func checkDirectory(_ folder: URL) throws -> Bool {
            do {
                let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw SuperGemError("Папка «\(folder.lastPathComponent)» недоступна.")
                }
                return true
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return false
            }
        }
        func entries(in folder: URL) throws -> [URL] {
            guard try checkDirectory(folder) else { return [] }
            return try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        }
        func removeFile(_ url: URL) throws {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw SuperGemError("Путь «\(url.lastPathComponent)» занят.")
            }
            try files.removeItem(at: url)
        }

        let models: [URL]
        do {
            models = try entries(in: directory)
        } catch {
            self.error = error.localizedDescription
            return
        }
        // Models and vision projectors use the same content-addressed filenames.
        for url in models where ModelAsset.Format(rawValue: url.pathExtension) != nil
            && ModelAsset.validSHA256(url.deletingPathExtension().lastPathComponent) {
            attempt { try removeFile(url) }
        }
        attempt {
            for folder in try entries(in: staging.root) where ModelAsset.validSHA256(folder.lastPathComponent) {
                attempt {
                    let parts = try entries(in: folder)
                    for part in parts where part.pathExtension == "partial"
                        && ModelAsset.validSHA256(part.deletingPathExtension().lastPathComponent) {
                        try removeFile(part)
                    }
                    if let manifest = parts.first(where: { $0.lastPathComponent == "model.json" }) {
                        try removeFile(manifest)
                    }
                    if try files.contentsOfDirectory(atPath: folder.path).isEmpty { try files.removeItem(at: folder) }
                }
            }
        }
        attempt {
            guard try checkDirectory(cachesDirectory) else { return }
            let root = cachesDirectory.appendingPathComponent("LiteRTLM", isDirectory: true)
            for url in try entries(in: root) where ModelAsset.validSHA256(url.lastPathComponent) {
                attempt {
                    if try checkDirectory(url) { try files.removeItem(at: url) }
                }
            }
        }

        installed = installed.filter { $0.weight.isInstalled(in: directory) }
        var retainedStaging = staging
        retainedStaging.removesOrphans = false
        paused = retainedStaging.restore()
        if !isRemote && current == nil { selection = installed.first?.id ?? "" }
        save()
        refreshCapabilities()
        incompleteCleanup = !failures.isEmpty
        error = failures.isEmpty ? nil : "Не удалось полностью очистить модели.\n" + failures.joined(separator: "\n")
    }

    private func removeLiteRTCache(for model: ModelFile) throws {
        guard let cache = ModelFile.liteRTCacheDirectory(for: model.sha256, in: cachesDirectory) else { return }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        for directory in [cachesDirectory, cache.deletingLastPathComponent(), cache] {
            guard let values = try? directory.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink == false else { return }
        }
        try FileManager.default.removeItem(at: cache)
    }

    private func finishInstallation(_ model: ModelFile) {
        if let index = installed.firstIndex(where: { $0.id == model.id }) { installed[index] = model }
        else { installed.append(model) }
        if selection.isEmpty { selection = model.id }
        save()
        refreshCapabilities()
    }

    private func save(pending: ModelFile? = nil) {
        let items: [ModelFile]
        if let pending { items = installed.filter { $0.id != pending.id } + [pending] }
        else { items = installed }
        defaults.set(try? JSONEncoder().encode(items), forKey: "modelIndex")
    }

    nonisolated private static func prepareStorage(in directory: URL, expectedBytes: Int64) throws {
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        if expectedBytes > 0,
           let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           available < expectedBytes + 100_000_000 { throw SuperGemError("Недостаточно места для загрузки модели.") }
    }

    nonisolated private static func check(_ url: URL, asset: ModelAsset) async throws {
        let job = Task.detached(priority: .utility) { try asset.verify(at: url) }
        try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }

    nonisolated private static func commit(_ staging: [(ModelAsset, URL)], in directory: URL) throws {
        for (asset, temp) in staging where !asset.isInstalled(in: directory) {
            let destination = asset.localURL(in: directory)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: destination)
            }
        }
    }

    nonisolated static func verify(_ url: URL, model: ModelFile) throws {
        try model.weight.verify(at: url)
    }
}
#endif

enum ModelIntegrityError: LocalizedError {
    case incomplete, invalidFormat(ModelAsset.Format), checksum

    var errorDescription: String? {
        switch self {
        case .incomplete: "Файл модели загружен не полностью."
        case .invalidFormat(let format): "Файл не в формате \(format.title)."
        case .checksum: "Контрольная сумма файла не совпала. Обновите результаты поиска."
        }
    }
}
