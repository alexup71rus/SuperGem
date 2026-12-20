import Foundation

struct TrainingSettings: Codable, Equatable {
    var rank = 8
    var epochs = 3
    var rate: Double = 0.0001
    var context = 4096
    var batch = 128
    var blocks = 1
    // Older recipes use the model's original projection.
    var projections: [String] = []
    var validationPercent = 20
    var decayRate = true
    var varyTools = true

    func resolvedProjections(default projection: String) -> [String] {
        projections.isEmpty ? [projection] : projections
    }
}

extension TrainingSettings {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        rank = try values.decode(Int.self, forKey: .rank)
        epochs = try values.decode(Int.self, forKey: .epochs)
        rate = try values.decode(Double.self, forKey: .rate)
        context = try values.decode(Int.self, forKey: .context)
        batch = try values.decode(Int.self, forKey: .batch)
        if let count = try values.decodeIfPresent(Int.self, forKey: .blocks) { blocks = count }
        projections = try values.decodeIfPresent([String].self, forKey: .projections) ?? []
        if let percent = try values.decodeIfPresent(Int.self, forKey: .validationPercent) { validationPercent = percent }
        // Existing datasets adopt the new defaults. An older frozen recipe
        // (AdapterVersion.settings or TrainingJob.settings) used neither option.
        let editable = decoder.codingPath.last?.stringValue != "settings"
        decayRate = try values.decodeIfPresent(Bool.self, forKey: .decayRate) ?? editable
        varyTools = try values.decodeIfPresent(Bool.self, forKey: .varyTools) ?? editable
    }
}

struct Trial: Codable {
    var messages: [StudioMessage]
    var tools: [StudioTool]
    var adapter: URL
    var scale: Float
}

struct TrainingJob: Codable {
    var settings: TrainingSettings
    var records: [StudioRecord]
    var target: URL
    var name: String
    var startingAdapter: URL? = nil
    var startingDigest: Data? = nil
    var validation: [StudioRecord]? = nil
}

enum StudioJob: Codable {
    case train(URL, TrainingJob)
    case compare(URL, Trial)
    case evaluate(model: URL, adapter: URL, records: [StudioRecord])
}

struct TrainingSummary: Codable, Equatable {
    var sha256: String
    var tokens: Int
    var steps: Int
    var before: Float
    var after: Float
    var perEpoch: [Float]
    var adapterDigest: Data? = nil
    var selectedEpoch: Int? = nil
    var validationBefore: Float? = nil
    var validationPerEpoch: [Float]? = nil
    var toolVariants: Int? = nil
}

enum StudioEvent: Codable {
    case progress(String, Double)
    case token(String)
    case comparison(Bool, String)
    case rejected(Bool, String)
    case loss(epoch: Int, step: Int, value: Float)
    case trained(TrainingSummary)
    case evaluated(QualityReport)
    case failed(String)
    case done
}

typealias StudioSink = @Sendable (StudioEvent) -> Void

struct ModelReference: Identifiable, Codable, Hashable {
    let url: URL
    let name: String
    let architecture: String
    let bytes: Int64
    private(set) var source: ModelFile?
    private(set) var trainingOptions: TrainingOptions?
    var managed: Bool { source != nil }
    var canTrain: Bool { trainingOptions != nil }
    var supportsTwoBlocks: Bool { (trainingOptions?.maxBlocks ?? 0) >= 2 }
    private var projection: String?
    private var twoBlockSupport: Bool?
    private var inspectedModification: Date?
    var supportsLegacyTwoBlocks: Bool { twoBlockSupport == true }
    var defaultTrainingProjection: String { trainingOptions?.defaultProjection ?? projection ?? "ffn_down" }
    var isExperimental: Bool { canTrain && architecture != "lfm2" && architecture != "lfm3" }
    mutating func refreshCapabilities() {
        guard architecture != "litertlm", available else { return }
        let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let options = trainingOptions, (1...TrainingOptions.maximumBlocks).contains(options.maxBlocks),
           let modified, modified == inspectedModification { return }
        let header = try? StudioGGUF(url: url)
        inspectedModification = modified
        trainingOptions = header?.trainingOptions
        projection = header?.projection ?? projection
        twoBlockSupport = header?.supportsTwoBlocks
    }
    var id: String { url.path }
    var available: Bool {
        FileManager.default.isReadableFile(atPath: id) &&
            (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(bytes)
    }

    init(_ url: URL, source: ModelFile? = nil) throws {
        let path = url.standardizedFileURL.resolvingSymlinksInPath()
        guard path.isFileURL else { throw SuperGemError("Выберите локальный файл.") }
        self.url = path
        self.source = source
        bytes = Int64(try path.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        if let source, source.isLiteRT {
            architecture = "litertlm"
            name = source.displayName
            return
        }
        guard path.pathExtension.lowercased() == "gguf" else { throw SuperGemError("Выберите локальный файл GGUF.") }
        let header = try StudioGGUF(url: path)
        guard header.kind == "model", header.blockCount > 0 || source != nil else {
            throw SuperGemError("Это не основная модель. Выберите полные веса GGUF.")
        }
        inspectedModification = try? path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        trainingOptions = header.trainingOptions
        projection = header.projection
        twoBlockSupport = header.supportsTwoBlocks
        architecture = header.architecture
        name = source?.title ?? (header.name.clean.isEmpty ? path.deletingPathExtension().lastPathComponent : header.name.clean)
    }

    var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    var quant: String? {
        let base = source.map { ($0.file as NSString).deletingPathExtension } ?? url.deletingPathExtension().lastPathComponent
        guard let range = base.range(of: #"(?i)(?:^|[-_. ])((?:I?Q\d|[BF]*F(?:16|32))[_A-Z0-9]*)$"#, options: .regularExpression) else { return nil }
        return String(base[range]).trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
    }
    var label: String {
        guard let quant, !name.localizedCaseInsensitiveContains(quant) else { return name }
        return name + " · " + quant
    }
}
