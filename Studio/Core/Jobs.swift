import Foundation

struct TrainingSettings: Codable, Equatable {
    var rank = 8
    var epochs = 3
    var rate: Double = 0.0001
    var context = 4096
    var batch = 128
    var blocks = 1
    var validationPercent = 20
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
        if let percent = try values.decodeIfPresent(Int.self, forKey: .validationPercent) { validationPercent = percent }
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
    private var trainingSupported: Bool?
    var managed: Bool { source != nil }
    var canTrain: Bool { trainingSupported == true }
    private var projection: String?
    var projectionLabel: String { projection == "proj" ? "Послойные эмбеддинги" : "Выход FFN" }
    var isExperimental: Bool { canTrain && architecture != "lfm2" && architecture != "lfm3" }
    private var twoBlockSupport: Bool?
    var supportsTwoBlocks: Bool { twoBlockSupport ?? false }
    mutating func refreshCapabilities() {
        if projection == nil, architecture != "litertlm", available, let header = try? StudioGGUF(url: url) {
            projection = header.projection
            twoBlockSupport = header.supportsTwoBlocks
            trainingSupported = (try? header.checkTrainingSupport()) != nil
        }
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
            twoBlockSupport = false
            trainingSupported = false
            return
        }
        guard path.pathExtension.lowercased() == "gguf" else { throw SuperGemError("Выберите локальный файл GGUF.") }
        let header = try StudioGGUF(url: path)
        guard header.kind == "model", header.blockCount > 0 || source != nil else {
            throw SuperGemError("Это не основная модель. Выберите полные веса GGUF.")
        }
        trainingSupported = (try? header.checkTrainingSupport()) != nil
        twoBlockSupport = header.supportsTwoBlocks
        projection = header.projection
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
