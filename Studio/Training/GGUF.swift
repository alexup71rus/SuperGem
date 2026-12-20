import CryptoKit
import Darwin
import Foundation
import llama

struct StudioGGUF {
    let url: URL
    let architecture: String
    let name: String
    let kind: String
    let blockCount: Int
    let template: String
    let baseHash: String?

    private let fileStatus: stat
    private let tensors: [String: Tensor]
    private let dataOffset: Int
    private let epsilon: Float?
    private let finalLogitSoftcap: Float
    private let isCausal: Bool
    private let nextTokenLayers: UInt32
    private let expertCount: UInt32
    private let perLayerWidth: UInt32
    private let hasFoldedWeights: Bool
    private let rotary: RotaryMetadata

    private struct RotaryMetadata {
        var frequency: Float = 10000
        var localFrequency: Float?
        var dimensions: Int?
        var window = 0
        var localLayers = [Bool]()
        var unsupported = false
    }

    private var isLFM: Bool { architecture == "lfm2" || architecture == "lfm3" }
    var projection: String { architecture == "gemma4" && perLayerWidth > 0 ? "proj" : "ffn_down" }

    init(url: URL) throws {
        let file = try GGUFFile(url)
        let header = GGUFHeader(file)
        guard try header.integer(UInt32.self) == 0x46554747 else {
            throw headerError()
        }
        let version = try header.integer(UInt32.self)
        guard version == 2 || version == 3 else {
            throw SuperGemError("Поддерживаются только файлы GGUF v2 и v3 с порядком байтов little-endian.")
        }
        let tensorCount = try header.count(upTo: 65_536)
        let keyCount = try header.count(upTo: 65_536)

        // Keep only the metadata that Studio needs, even when the file contains a full tokenizer.
        var rotary = RotaryMetadata()
        var keys = Set<String>()
        var strings: [String: String] = [:]
        var integers: [String: UInt32] = [:]
        var floats: [String: Float] = [:]
        var booleans: [String: Bool] = [:]
        for _ in 0..<keyCount {
            try Task.checkCancellation()
            let key = try header.string(upTo: 4_096)
            guard !key.isEmpty, keys.insert(key).inserted else { throw headerError() }
            let type = try header.integer(UInt32.self)
            switch key {
            case "general.architecture", "general.name", "general.type", "supergem.base_sha256", "tokenizer.chat_template":
                guard type == 8 else { throw headerError() }
                let limit = key == "tokenizer.chat_template" ? 4 * 1_024 * 1_024 : 4_096
                strings[key] = try header.string(upTo: limit)
            case "general.alignment":
                guard type == 4 else { throw headerError() }
                integers[key] = try header.integer(UInt32.self)
            case "split.count":
                guard type == 2, try header.integer(UInt16.self) == 1 else {
                    throw SuperGemError("Модель разделена на части. Для обучения нужен один полный GGUF.")
                }
            default:
                if key.hasSuffix(".attention.sliding_window_pattern"), type == 9 {
                    let element = try header.integer(UInt32.self)
                    guard element == 7 else { throw headerError() }
                    let n = try header.count(upTo: 65_536)
                    rotary.localLayers = try (0..<n).map { _ in
                        let flag = try header.integer(UInt8.self)
                        guard flag <= 1 else { throw headerError() }
                        return flag == 1
                    }
                } else if key.hasSuffix(".rope.freq_base") || key.hasSuffix(".rope.freq_base_swa"), type == 6 {
                    let value = Float(bitPattern: try header.integer(UInt32.self))
                    if key.hasSuffix("_swa") { rotary.localFrequency = value }
                    else { rotary.frequency = value }
                } else if key.hasSuffix(".rope.dimension_count") || key.hasSuffix(".attention.sliding_window"), type == 4 {
                    let n = Int(try header.integer(UInt32.self))
                    if key.hasSuffix(".dimension_count") { rotary.dimensions = n }
                    else { rotary.window = n }
                } else if key.hasSuffix(".rope.scaling.type"), type == 8 {
                    if try header.string(upTo: 128) != "none" { rotary.unsupported = true }
                } else if [".block_count", ".nextn_predict_layers", ".expert_count", ".embedding_length_per_layer_input",
                    ".decision.block_count"].contains(where: key.hasSuffix) {
                    guard type == 4 else { throw headerError() }
                    integers[key] = try header.integer(UInt32.self)
                } else if [".attention.layer_norm_rms_epsilon", ".final_logit_softcapping"].contains(where: key.hasSuffix) {
                    guard type == 6 else { throw headerError() }
                    floats[key] = Float(bitPattern: try header.integer(UInt32.self))
                } else if key.hasSuffix(".attention.causal") {
                    guard type == 7 else { throw headerError() }
                    let value = try header.integer(UInt8.self)
                    guard value <= 1 else { throw headerError() }
                    booleans[key] = value == 1
                } else {
                    try header.skipValue(type)
                }
            }
        }

        guard let architecture = strings["general.architecture"], !architecture.isEmpty else { throw headerError() }
        let alignment = Int(integers["general.alignment"] ?? 32)
        guard alignment > 0, alignment <= 65_536, alignment.nonzeroBitCount == 1 else { throw headerError() }

        var tensors: [String: Tensor] = [:]
        var nextOffset = 0
        var endOffset = 0
        for _ in 0..<tensorCount {
            try Task.checkCancellation()
            let name = try header.string(upTo: 63)
            let dimensionCount = Int(try header.integer(UInt32.self))
            guard !name.isEmpty, tensors[name] == nil, (1...4).contains(dimensionCount) else { throw headerError() }
            let shape = try (0..<dimensionCount).map { _ in try header.count(upTo: Int(Int32.max)) }
            let rawType = try header.integer(UInt32.self)
            let offset = try header.count(upTo: file.size)
            guard offset == nextOffset, rawType < GGML_TYPE_COUNT.rawValue,
                  shape.allSatisfy({ $0 > 0 }) else { throw headerError() }
            let type = ggml_type(rawValue: rawType)
            let traits = ggml_get_type_traits(type).pointee
            guard traits.blck_size > 0, traits.type_size > 0,
                  shape[0].isMultiple(of: Int(traits.blck_size)) else { throw headerError() }
            let rowBytes = try checkedProduct(shape[0] / Int(traits.blck_size), traits.type_size)
            let byteCount = try shape.dropFirst().reduce(rowBytes, checkedProduct)
            guard byteCount <= file.size - offset else { throw headerError() }
            endOffset = offset + byteCount
            nextOffset = try padded(endOffset, to: alignment)
            tensors[name] = Tensor(shape: shape, type: type, rowBytes: rowBytes, offset: offset)
        }

        let dataOffset = tensorCount == 0 ? header.position : try padded(header.position, to: alignment)
        guard dataOffset <= file.size, dataOffset <= header.limit,
              endOffset <= file.size - dataOffset else { throw headerError() }
        try file.checkUnchanged()

        self.rotary = rotary
        self.url = url
        self.architecture = architecture
        name = strings["general.name"] ?? url.deletingPathExtension().lastPathComponent
        kind = strings["general.type"] ?? "model"
        let allLayers = Int(integers[architecture + ".block_count"] ?? 0)
        let nextTokenLayers = integers[architecture + ".nextn_predict_layers"] ?? 0
        blockCount = allLayers - Int(architecture == "qwen35" ? nextTokenLayers : 0)
        template = strings["tokenizer.chat_template"] ?? ""
        baseHash = strings["supergem.base_sha256"]
        self.tensors = tensors
        self.dataOffset = dataOffset
        fileStatus = file.status
        epsilon = floats[architecture + ".attention.layer_norm_rms_epsilon"]
        finalLogitSoftcap = floats[architecture + ".final_logit_softcapping"] ?? 0
        isCausal = (booleans[architecture + ".attention.causal"] ?? true)
            && integers[architecture + ".decision.block_count", default: 0] == 0
        self.nextTokenLayers = nextTokenLayers
        expertCount = integers[architecture + ".expert_count"] ?? 0
        perLayerWidth = integers[architecture + ".embedding_length_per_layer_input"] ?? 0
        hasFoldedWeights = keys.contains { $0.hasPrefix("prism.hadamard.") }
    }

    // Header-only check used when choosing a model. Dequantization stays in the worker.
    func checkTrainingSupport() throws { _ = try headLayout() }

    private struct HeadLayout {
        let post: Tensor?
        let final: Tensor
        let output: Tensor
        let inputSize: Int
        let epsilon: Float
        let layerScale: Tensor?
    }

    private func headLayout() throws -> HeadLayout {
        try Task.checkCancellation()
        guard kind == "model", ModelFamily.studioFamily(architecture: architecture) != nil, blockCount > 0 else {
            throw SuperGemError("Для обучения нужен GGUF совместимой текстовой модели LFM2, LFM3, Qwen3, Qwen3.5, Gemma 3 или Gemma 4.")
        }
        guard isCausal, architecture == "qwen35" || nextTokenLayers == 0, expertCount == 0, !hasFoldedWeights else {
            throw SuperGemError("В GGUF используется неподдерживаемая схема MoE, MTP, внимания или преобразования весов.")
        }

        let block = "blk.\(blockCount - 1)."
        let downName = block + projection
        let final = architecture == "lfm2"
            ? (tensors["token_embd_norm.weight"] ?? tensors["output_norm.weight"])
            : tensors["output_norm.weight"]
        let post = tensors[block + (projection == "proj" ? "post_norm.weight" : "post_ffw_norm.weight")]
        let outputName = tensors["output.weight"] == nil ? "token_embd" : "output"
        guard let down = tensors[downName + ".weight"], down.shape.count == 2,
              let final, final.shape == [down.shape[1]], final.canDecode,
              let output = tensors[outputName + ".weight"], output.canDecode,
              output.shape.count == 2, output.shape[0] == down.shape[1],
              let epsilon, epsilon.isFinite, epsilon > 0 else {
            throw SuperGemError("В GGUF отсутствует совместимый выходной слой или его размеры не совпадают.")
        }
        let inputSize = down.shape[0]
        let hiddenSize = down.shape[1]
        let vocabularySize = output.shape[1]
        guard inputSize <= 65_536, hiddenSize <= 65_536, vocabularySize <= 1_048_576,
              !isLFM || hiddenSize * vocabularySize <= 268_435_456 else {
            throw SuperGemError("Выходной слой модели слишком велик для обучения в Studio.")
        }
        if let post, post.shape != [hiddenSize] || !post.canDecode {
            throw SuperGemError("Нормализация последнего блока FFN не совпадает с выходным слоем.")
        }
        if !isLFM {
            let gemma = architecture == "gemma3" || architecture == "gemma4"
            guard tensors[block + "ffn_gate_inp.weight"] == nil, (post != nil) == gemma else {
                throw SuperGemError("В GGUF отсутствует совместимый плотный FFN последнего блока.")
            }
            if projection == "proj" {
                guard inputSize == Int(perLayerWidth), tensors["per_layer_token_embd.weight"] != nil,
                      tensors[block + "inp_gate.weight"]?.shape == [hiddenSize, inputSize] else {
                    throw SuperGemError("В GGUF отсутствует совместимая проекция послойных эмбеддингов Gemma 4.")
                }
            } else {
                guard tensors[block + "ffn_gate.weight"]?.shape == [hiddenSize, inputSize],
                      tensors[block + "ffn_up.weight"]?.shape == [hiddenSize, inputSize] else {
                    throw SuperGemError("В GGUF отсутствует совместимый плотный FFN последнего блока.")
                }
            }
        }
        for name in [outputName, "output", downName] {
            guard tensors[name + ".bias"] == nil, tensors[name + ".scale"] == nil,
                  tensors[name + ".input_scale"] == nil else {
                throw SuperGemError("В выходном слое или FFN используются дополнительные параметры матричного умножения.")
            }
        }
        let layerScale: Tensor?
        if architecture == "gemma4" {
            if projection == "ffn_down",
               tensors["per_layer_token_embd.weight"] != nil || tensors[block + "inp_gate.weight"] != nil {
                throw headerError()
            }
            layerScale = tensors[block + "layer_output_scale.weight"]
            if let layerScale, layerScale.shape != [1] || !layerScale.canDecode { throw headerError() }
        } else {
            layerScale = nil
        }
        guard finalLogitSoftcap.isFinite, finalLogitSoftcap >= 0 else { throw headerError() }
        return HeadLayout(post: post, final: final, output: output, inputSize: inputSize,
                          epsilon: epsilon, layerScale: layerScale)
    }

    /// Two projections can be trained jointly if the only token mixing left
    /// between them is a bounded causal convolution. Detect it from the file.
    private var tailDimensions: (width: Int, kernel: Int)? {
        guard isLFM, blockCount >= 2, let layout = try? headLayout() else { return nil }
        let hidden = layout.output.shape[0], intermediate = layout.inputSize
        let previous = "blk.\(blockCount - 2).", final = "blk.\(blockCount - 1)."
        guard let down = tensors[previous + "ffn_down.weight"], down.shape.count == 2,
              down.shape[1] == hidden, down.shape[0] <= 65_536,
              let conv = tensors[final + "shortconv.conv.weight"], conv.shape.count == 2,
              (2...32).contains(conv.shape[0]), conv.shape[1] == hidden,
              tensors[final + "attn_norm.weight"]?.shape == [hidden],
              tensors[final + "shortconv.in_proj.weight"]?.shape == [hidden, 3 * hidden],
              tensors[final + "shortconv.out_proj.weight"]?.shape == [hidden, hidden],
              tensors[final + "ffn_norm.weight"]?.shape == [hidden],
              tensors[final + "ffn_gate.weight"]?.shape == [hidden, intermediate],
              tensors[final + "ffn_up.weight"]?.shape == [hidden, intermediate],
              hidden * (4 * hidden + 3 * intermediate) <= 268_435_456 else { return nil }
        for key in [previous + "post_ffw_norm.weight", final + "post_attention_norm.weight"] {
            if let tensor = tensors[key], tensor.shape != [hidden] || !tensor.canDecode { return nil }
        }
        for suffix in ["attn_norm", "shortconv.conv", "shortconv.in_proj", "shortconv.out_proj",
                       "ffn_norm", "ffn_gate", "ffn_up", "ffn_down"] {
            let name = final + suffix
            guard tensors[name + ".weight"]?.canDecode == true,
                  tensors[name + ".bias"] == nil, tensors[name + ".scale"] == nil,
                  tensors[name + ".input_scale"] == nil else { return nil }
        }
        return (down.shape[0], conv.shape[0])
    }

    var supportsTwoBlocks: Bool { tailDimensions != nil }

    #if SUPERGEM_STUDIO
    var trainingOptions: TrainingOptions? {
        guard let layout = try? headLayout() else { return nil }
        return TrainingOptions(header: self, hidden: layout.output.shape[0], width: layout.inputSize)
    }

    var hasExtendedRotarySupport: Bool { !rotary.unsupported }

    func attentionGeometry(layer: Int, dimension: Int) throws -> AttentionGeometry {
        let local = !rotary.localLayers.isEmpty
        guard !rotary.unsupported, !local || rotary.localLayers.count == blockCount,
              architecture != "lfm3" || local, local || rotary.window == 0 else { throw headerError() }
        let sliding = local && rotary.localLayers[layer]
        let freq = sliding ? (rotary.localFrequency ?? rotary.frequency) : rotary.frequency
        let span = rotary.dimensions ?? dimension
        guard !sliding || rotary.window > 0, freq.isFinite, freq > 0, span > 0,
              span <= dimension, span.isMultiple(of: 2), dimension.isMultiple(of: 2) else { throw headerError() }
        let factors = !sliding && tensors["rope_freqs.weight"] != nil
        guard !factors || decodedShape("rope_freqs.weight") == [span / 2] else { throw headerError() }
        return AttentionGeometry(dimension: dimension, rotated: span, frequency: freq,
                                 window: sliding ? rotary.window : 0, usesFactors: factors)
    }

    func decodedShape(_ name: String) -> [Int]? {
        guard let tensor = tensors[name], tensor.canDecode else { return nil }
        return tensor.shape
    }

    func hasTensor(_ name: String) -> Bool { tensors[name] != nil }

    func readLayerWeights(_ keys: [String]) throws -> [String: [Float]] {
        let file = try GGUFFile(url)
        guard file.matches(fileStatus) else { throw GGUFFile.changedError }
        var values = [String: [Float]]()
        for key in keys {
            try Task.checkCancellation()
            guard let tensor = tensors[key] else { throw headerError() }
            values[key] = try tensor.decode(from: file, dataOffset: dataOffset)
        }
        try file.checkUnchanged()
        return values
    }

    // The stand-alone installer only inspects model headers.
    func trainingHead(blocks: Int = 1) throws -> LoRAHead {
        let layout = try headLayout()
        guard blocks == 1 || blocks == 2 && supportsTwoBlocks else {
            throw SuperGemError("Для этой модели доступен режим с одним блоком. Проверьте выбор в настройках обучения.")
        }
        let output = layout.output
        let hiddenSize = output.shape[0]
        let vocabularySize = output.shape[1]
        let file = try GGUFFile(url)
        guard file.matches(fileStatus) else { throw GGUFFile.changedError }
        let postNorm = try layout.post?.decode(from: file, dataOffset: dataOffset)
        let finalNorm = try layout.final.decode(from: file, dataOffset: dataOffset)
        let layerScale = try layout.layerScale?.decode(from: file, dataOffset: dataOffset).first ?? 1
        let outputWeights = isLFM ? try output.decode(from: file, dataOffset: dataOffset) : []
        let readOutput: LoRAHead.OutputReader = { [dataOffset] rows in
            try file.checkUnchanged()
            let weights = try output.decode(from: file, dataOffset: dataOffset, rows: rows)
            try file.checkUnchanged()
            return weights
        }
        var tail: LoRATail?
        if blocks == 2, let dims = tailDimensions {
            func read(_ suffix: String, block: Int = 1) throws -> [Float] {
                guard let tensor = tensors["blk.\(blockCount - block)." + suffix + ".weight"] else { throw headerError() }
                return try tensor.decode(from: file, dataOffset: dataOffset)
            }
            tail = try LoRATail(previousWidth: dims.width, kernel: dims.kernel,
                                previousNorm: tensors["blk.\(blockCount - 2).post_ffw_norm.weight"]?.decode(from: file, dataOffset: dataOffset),
                                operatorNorm: read("attn_norm"), convolution: read("shortconv.conv"),
                                inputProjection: read("shortconv.in_proj"), outputProjection: read("shortconv.out_proj"),
                                postOperator: tensors["blk.\(blockCount - 1).post_attention_norm.weight"]?.decode(from: file, dataOffset: dataOffset),
                                ffnNorm: read("ffn_norm"), gate: read("ffn_gate"), up: read("ffn_up"), down: read("ffn_down"))
        }
        try file.checkUnchanged()
        let gemma = architecture == "gemma3" || architecture == "gemma4"
        return LoRAHead(inputSize: layout.inputSize, hiddenSize: hiddenSize, vocabularySize: vocabularySize,
                        epsilon: layout.epsilon, postNorm: postNorm, finalNorm: finalNorm, output: outputWeights, tail: tail,
                        outputReader: isLFM ? nil : readOutput, logitSoftcap: gemma ? finalLogitSoftcap : 0, layerScale: layerScale)
    }

    static func readAdapter(from url: URL, against base: StudioAdapter.Base, rank: Int,
                            expectedDigest: Data? = nil) throws -> LoRAWeights {
        let final = StudioAdapter.Target(layer: base.layer, projection: base.projection, input: base.input, output: base.output)
        let previous = base.previousInput.map {
            StudioAdapter.Target(layer: base.layer - 1, projection: base.projection, input: $0, output: base.output)
        }
        let restored = try readAdapter(from: url, against: base, rank: rank, targets: [final] + [previous].compactMap { $0 },
                                       expectedDigest: expectedDigest)
        guard let weights = restored[final.key] else { throw StudioAdapter.Failure.invalid }
        let previousWeights = previous.flatMap { restored[$0.key] }
        return LoRAWeights(a: weights.a, b: weights.b, previous: previousWeights.map { ($0.a, $0.b) })
    }

    static func readAdapter(from url: URL, against base: StudioAdapter.Base, rank: Int,
                            targets: [StudioAdapter.Target], expectedDigest: Data? = nil) throws -> [String: LoRAWeights] {
        guard url.isFileURL else { throw StudioAdapter.Failure.invalid }
        let data = try StudioAdapter.read(from: url)
        if let expectedDigest, Data(SHA256.hash(data: data)) != expectedDigest {
            throw SuperGemError("Файл LoRA изменился после обучения. Верните исходный файл или выберите другую версию.")
        }
        _ = try StudioAdapter.validate(data, against: base)
        return try data.withUnsafeBytes { bytes in
            // Validate and decode the same snapshot. A library file can be moved or replaced in the meantime.
            guard let header = gguf_init_from_buffer(bytes.baseAddress, bytes.count, .init(no_alloc: true, ctx: nil)) else {
                throw StudioAdapter.Failure.invalid
            }
            defer { gguf_free(header) }
            let alpha = gguf_find_key(header, "adapter.lora.alpha")
            guard (1...StudioAdapter.maximumTargets).contains(targets.count),
                  gguf_get_n_tensors(header) == Int64(targets.count * 2),
                  Set(targets.map(\.key)).count == targets.count,
                  alpha >= 0, gguf_get_val_f32(header, alpha) == Float(rank) else {
                throw SuperGemError("Ранг, масштаб или набор проекций исходного адаптера не совпадают с параметрами обучения.")
            }
            func weights(_ index: Int64) throws -> [Float] {
                let start = gguf_get_data_offset(header) + gguf_get_tensor_offset(header, index)
                let end = start + gguf_get_tensor_size(header, index)
                guard end <= bytes.count else { throw StudioAdapter.Failure.invalid }
                return try Array(unsafeUninitializedCapacity: (end - start) / 2) { buffer, initializedCount in
                    for offset in stride(from: start, to: end, by: 2) {
                        if initializedCount.isMultiple(of: 32_768) { try Task.checkCancellation() }
                        let bits = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                        buffer[initializedCount] = Float(Float16(bitPattern: bits))
                        initializedCount += 1
                    }
                }
            }
            var restored: [String: LoRAWeights] = [:]
            for target in targets {
                let a = gguf_find_tensor(header, target.key + ".lora_a")
                let b = gguf_find_tensor(header, target.key + ".lora_b")
                guard base.targetsByKey[target.key] == target, a >= 0, b >= 0,
                      gguf_get_tensor_ne(header, a)?[1] == Int64(rank) else {
                    throw StudioAdapter.Failure.incompatible
                }
                restored[target.key] = try LoRAWeights(a: weights(a), b: weights(b), previous: nil)
            }
            return restored
        }
    }

    static func writeAdapter(to url: URL, name: String, architecture: String, baseHash: String,
                             block: Int, rank: Int, a: [Float], b: [Float], projection: String = "ffn_down",
                             previous: (a: [Float], b: [Float])? = nil, replaceExisting: Bool = true) throws {
        guard projection == "ffn_down" || projection == "proj" && architecture == "gemma4",
              previous == nil || projection == "ffn_down" && (architecture == "lfm2" || architecture == "lfm3"),
              block >= 0, block <= Int(Int32.max), previous == nil || block > 0,
              [4, 8, 16, 32].contains(rank) else {
            throw SuperGemError("Некорректные данные для экспорта LoRA.")
        }

        var targets: [StudioAdapter.Target] = []
        var weights: [String: LoRAWeights] = [:]
        func appendPair(block: Int, a: [Float], b: [Float]) throws {
            guard a.count.isMultiple(of: rank), b.count.isMultiple(of: rank) else {
                throw SuperGemError("Некорректные данные для экспорта LoRA.")
            }
            let target = StudioAdapter.Target(layer: block, projection: projection, input: a.count / rank, output: b.count / rank)
            targets.append(target)
            weights[target.key] = LoRAWeights(a: a, b: b, previous: nil)
        }
        if let previous {
            guard previous.b.count == b.count else { throw SuperGemError("Размеры выходов слоёв LoRA не совпадают.") }
            try appendPair(block: block - 1, a: previous.a, b: previous.b)
        }
        try appendPair(block: block, a: a, b: b)
        try writeAdapter(to: url, name: name, architecture: architecture, baseHash: baseHash, rank: rank,
                         targets: targets, weights: weights, replaceExisting: replaceExisting)
    }

    static func writeAdapter(to url: URL, name: String, architecture: String, baseHash: String, rank: Int,
                             targets: [StudioAdapter.Target], weights: [String: LoRAWeights],
                             replaceExisting: Bool = true) throws {
        try Task.checkCancellation()
        let hash = baseHash.lowercased()
        let ordered = targets.sorted { ($0.layer, $0.projection) < ($1.layer, $1.projection) }
        guard url.isFileURL, ModelFamily.studioFamily(architecture: architecture) != nil,
              hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 256, name.rangeOfCharacter(from: .controlCharacters) == nil,
              [4, 8, 16, 32].contains(rank),
              (1...StudioAdapter.maximumTargets).contains(targets.count),
              targets.count == 1 || StudioAdapter.supportsMultipleTargets(architecture: architecture),
              Set(targets.map(\.key)) == Set(weights.keys), targets.count == weights.count,
              let first = ordered.first?.layer, let last = ordered.last?.layer,
              (0...Int(Int32.max)).contains(first), (0...Int(Int32.max)).contains(last),
              last - first < TrainingOptions.maximumBlocks else {
            throw SuperGemError("Некорректные данные для экспорта LoRA.")
        }

        var tensors: [(name: String, width: Int, height: Int, weights: [Float])] = []
        let allowedProjections = StudioAdapter.projections(for: architecture)
        for target in ordered {
            guard allowedProjections.contains(target.projection),
                  (1...65_536).contains(target.input), (1...65_536).contains(target.output),
                  let factors = weights[target.key], factors.previous == nil,
                  factors.a.count == target.input * rank, factors.b.count == target.output * rank else {
                throw SuperGemError("Некорректные данные для экспорта LoRA.")
            }
            tensors.append((target.key + ".lora_a", target.input, rank, factors.a))
            tensors.append((target.key + ".lora_b", rank, target.output, factors.b))
        }

        var header = Data()
        header.appendLE(UInt32(0x46554747))
        header.appendLE(UInt32(3))
        header.appendLE(UInt64(tensors.count))
        header.appendLE(UInt64(6))
        for (key, value) in [("general.name", name), ("general.architecture", architecture), ("general.type", "adapter"),
                             ("adapter.type", "lora"), ("supergem.base_sha256", hash)] {
            header.appendGGUFString(key)
            header.appendLE(UInt32(8))
            header.appendGGUFString(value)
        }
        header.appendGGUFString("adapter.lora.alpha")
        header.appendLE(UInt32(6))
        header.appendLE(Float(rank).bitPattern)

        var offset = 0
        let padding = try tensors.map { tensor in
            header.appendGGUFString(tensor.name)
            header.appendLE(UInt32(2))
            header.appendLE(UInt64(tensor.width))
            header.appendLE(UInt64(tensor.height))
            header.appendLE(GGML_TYPE_F16.rawValue)
            header.appendLE(UInt64(offset))
            let byteCount = try checkedProduct(tensor.weights.count, 2)
            let paddedBytes = try padded(byteCount, to: 32)
            offset += paddedBytes
            return paddedBytes - byteCount
        }
        header.append(Data(count: try padded(header.count, to: 32) - header.count))
        guard offset <= TrainingOptions.maximumBytes - header.count else {
            throw SuperGemError("Файл адаптера превышает 16 МБ.")
        }

        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).gguf")
        let fd = temporary.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) } ?? -1
        }
        guard fd >= 0 else { throw SuperGemError("Не удалось создать файл адаптера GGUF.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: header)
        for (tensor, paddingBytes) in zip(tensors, padding) {
            try writeWeights(tensor.weights, to: handle)
            try handle.write(contentsOf: Data(count: paddingBytes))
        }
        try handle.close()
        try Task.checkCancellation()
        let status = temporary.withUnsafeFileSystemRepresentation { temporaryPath in
            url.withUnsafeFileSystemRepresentation { destinationPath in
                guard let temporaryPath, let destinationPath else { return Int32(-1) }
                return replaceExisting ? Darwin.rename(temporaryPath, destinationPath)
                    : Darwin.renamex_np(temporaryPath, destinationPath, UInt32(RENAME_EXCL))
            }
        }
        guard status == 0 else { throw SuperGemError("Не удалось сохранить адаптер GGUF.") }
    }

    private static func writeWeights(_ weights: [Float], to handle: FileHandle) throws {
        let chunkSize = 32_768
        var buffer = [UInt16](repeating: 0, count: chunkSize)
        for start in stride(from: 0, to: weights.count, by: chunkSize) {
            try Task.checkCancellation()
            let count = min(chunkSize, weights.count - start)
            for i in 0..<count {
                let value = Float16(weights[start + i])
                guard value.isFinite else { throw SuperGemError("Веса адаптера выходят за допустимый диапазон F16.") }
                buffer[i] = value.bitPattern.littleEndian
            }
            try buffer.withUnsafeBytes { bytes in
                try handle.write(contentsOf: Data(bytes.prefix(count * 2)))
            }
        }
    }

    #endif

    private struct Tensor: Sendable {
        let shape: [Int]
        let type: ggml_type
        let rowBytes: Int
        let offset: Int

        var canDecode: Bool { type == GGML_TYPE_F32 || ggml_get_type_traits(type).pointee.to_float != nil }

        func decode(from file: GGUFFile, dataOffset: Int, rows requested: Range<Int>? = nil) throws -> [Float] {
            let convert = ggml_get_type_traits(type).pointee.to_float
            guard canDecode else {
                throw SuperGemError("В GGUF используется неподдерживаемый тип весов для обучения.")
            }
            let width = shape[0]
            let rowCount = shape.count == 1 ? 1 : shape[1]
            let rows = requested ?? 0..<rowCount
            guard !rows.isEmpty, rows.lowerBound >= 0, rows.upperBound <= rowCount else { throw headerError() }
            let rowsPerChunk = max(1, (4 * 1_024 * 1_024) / (width * MemoryLayout<Float>.size))
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: min(rows.count, rowsPerChunk) * rowBytes, alignment: 64)
            defer { bytes.deallocate() }

            return try Array(unsafeUninitializedCapacity: width * rows.count) { output, initializedCount in
                for row in stride(from: rows.lowerBound, to: rows.upperBound, by: rowsPerChunk) {
                    try Task.checkCancellation()
                    let count = min(rowsPerChunk, rows.upperBound - row)
                    let byteCount = count * rowBytes
                    let elements = count * width
                    try file.read(into: bytes, count: byteCount, at: dataOffset + offset + row * rowBytes)
                    let destination = output.baseAddress!.advanced(by: initializedCount)
                    if type == GGML_TYPE_F32 {
                        UnsafeMutableRawPointer(destination).copyMemory(from: bytes, byteCount: byteCount)
                    } else {
                        convert?(bytes, destination, Int64(elements))
                    }
                    initializedCount += elements
                    guard UnsafeBufferPointer(start: destination, count: elements).allSatisfy(\.isFinite) else {
                        throw SuperGemError("GGUF содержит некорректные числовые веса.")
                    }
                }
            }
        }
    }
}

private func headerError() -> SuperGemError {
    SuperGemError("Повреждённый или неподдерживаемый заголовок GGUF.")
}

private func checkedProduct(_ a: Int, _ b: Int) throws -> Int {
    let (value, overflow) = a.multipliedReportingOverflow(by: b)
    guard !overflow else { throw headerError() }
    return value
}

private func padded(_ size: Int, to alignment: Int) throws -> Int {
    let (end, overflow) = size.addingReportingOverflow(alignment - 1)
    guard !overflow else { throw headerError() }
    return end & ~(alignment - 1)
}

// The descriptor and stat snapshot are immutable. pread does not share a seek position.
private final class GGUFFile: @unchecked Sendable {
    static let changedError = SuperGemError("Файл GGUF изменился во время чтения. Выберите его заново.")

    let status: stat
    var size: Int { Int(status.st_size) }
    private let fd: Int32

    init(_ url: URL) throws {
        // A path may point at a FIFO or device instead of a regular file.
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw SuperGemError("Не удалось открыть файл GGUF.") }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0 else {
            Darwin.close(descriptor)
            throw SuperGemError("Для GGUF нужен обычный файл.")
        }
        fd = descriptor
        self.status = status
    }

    deinit { Darwin.close(fd) }

    func matches(_ previous: stat) -> Bool {
        status.st_dev == previous.st_dev && status.st_ino == previous.st_ino && status.st_size == previous.st_size
            && status.st_mtimespec.tv_sec == previous.st_mtimespec.tv_sec
            && status.st_mtimespec.tv_nsec == previous.st_mtimespec.tv_nsec
            && status.st_ctimespec.tv_sec == previous.st_ctimespec.tv_sec
            && status.st_ctimespec.tv_nsec == previous.st_ctimespec.tv_nsec
    }

    func checkUnchanged() throws {
        var current = stat()
        guard fstat(fd, &current) == 0, matches(current) else { throw Self.changedError }
    }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, at offset: Int) throws {
        var read = 0
        while read < count {
            try Task.checkCancellation()
            let n = pread(fd, buffer.advanced(by: read), count - read, off_t(offset + read))
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw SuperGemError("Не удалось полностью прочитать файл GGUF.") }
            read += n
        }
    }
}

private final class GGUFHeader {
    private let file: GGUFFile
    let limit: Int
    private(set) var position = 0
    private var buffer = Data()
    private var bufferOffset = 0

    init(_ file: GGUFFile) {
        self.file = file
        limit = min(file.size, 64 * 1_024 * 1_024)
    }

    func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let index = try take(MemoryLayout<T>.size)
        return buffer.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: type)) }
    }

    func count(upTo bound: Int) throws -> Int {
        let value = try integer(UInt64.self)
        guard value <= UInt64(bound) else { throw headerError() }
        return Int(value)
    }

    func string(upTo bound: Int) throws -> String {
        let length = try count(upTo: bound)
        if length == 0 { return "" }
        let index = try take(length)
        guard let value = String(bytes: buffer[index..<(index + length)], encoding: .utf8),
              !value.utf8.contains(0) else { throw headerError() }
        return value
    }

    func skipValue(_ type: UInt32) throws {
        if type == 8 {
            try skip(count(upTo: limit - position))
        } else if type == 9 {
            let element = try integer(UInt32.self)
            let count = try count(upTo: 2_097_152)
            if let width = Self.scalarSize(element) {
                try skip(checkedProduct(count, width))
            } else if element == 8 {
                guard count <= (limit - position) / 8 else { throw headerError() }
                for index in 0..<count {
                    if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    try skipValue(element)
                }
            } else {
                throw headerError()
            }
        } else if let size = Self.scalarSize(type) {
            try skip(size)
        } else {
            throw headerError()
        }
    }

    private static func scalarSize(_ type: UInt32) -> Int? {
        switch type {
        case 0, 1, 7: return 1
        case 2, 3: return 2
        case 4, 5, 6: return 4
        case 10, 11, 12: return 8
        default: return nil
        }
    }

    private func skip(_ count: Int) throws {
        guard count <= limit - position else { throw headerError() }
        position += count
    }

    private func take(_ count: Int) throws -> Int {
        let start = position
        try skip(count)
        if position > bufferOffset + buffer.count {
            bufferOffset = start
            buffer = Data(count: min(limit - start, max(count, 256 * 1_024)))
            try buffer.withUnsafeMutableBytes { bytes in
                try file.read(into: bytes.baseAddress!, count: bytes.count, at: start)
            }
        }
        return start - bufferOffset
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var bytes = value.littleEndian
        Swift.withUnsafeBytes(of: &bytes) { append(contentsOf: $0) }
    }

    mutating func appendGGUFString(_ value: String) {
        appendLE(UInt64(value.utf8.count))
        append(contentsOf: value.utf8)
    }
}
