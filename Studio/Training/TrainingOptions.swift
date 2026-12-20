import Foundation

/// Header-only capabilities. Layers are stored from the output backwards, so a
/// user can choose the depth without inventing Q/K/V on a convolution block.
struct TrainingOptions: Codable, Hashable {
    static let maximumBlocks = 8
    static let maximumBytes = 16 * 1024 * 1024
    typealias Target = StudioAdapter.Target
    let defaultProjection: String
    let layers: [[Target]]
    var maxBlocks: Int { layers.count }

    init(defaultProjection: String, layers: [[Target]]) {
        self.defaultProjection = defaultProjection
        self.layers = layers
    }

    init(header: StudioGGUF, hidden: Int, width: Int) {
        let final = header.blockCount - 1
        let fallback = Target(layer: final, projection: header.projection, input: width, output: hidden)
        var choices = [[Target]]()
        if StudioAdapter.supportsMultipleTargets(architecture: header.architecture), header.hasExtendedRotarySupport {
            // The input of the first adapted block must have a frozen predecessor.
            for depth in 1...TrainingOptions.maximumBlocks where depth < header.blockCount {
                guard let block = try? DecoderLayout(header: header, index: header.blockCount - depth, hidden: hidden) else { break }
                choices.append(block.targets)
            }
        }
        if choices.isEmpty { choices = [[fallback]] }
        if choices.count == 1, header.supportsTwoBlocks,
           let previous = header.decodedShape("blk.\(final - 1).ffn_down.weight") {
            // Older LFM files can still use the two-projection fast path.
            choices = [[fallback], [Target(layer: final - 1, projection: "ffn_down", input: previous[0], output: hidden)]]
        }
        self.init(defaultProjection: header.projection, layers: choices)
    }

    func available(blocks: Int) -> [String] {
        guard blocks > 0, blocks <= maxBlocks else { return [] }
        let available = Set(layers.prefix(blocks).flatMap { $0.map(\.projection) })
        let order = ["ffn_down", "ffn_gate", "ffn_up", "attn_q", "attn_k", "attn_v",
                     "attn_output", "shortconv.in_proj", "shortconv.out_proj", "attn_qkv", "ssm_out", "proj"]
        return order.filter(available.contains)
    }

    func targets(blocks: Int, projections: [String]) throws -> [Target] {
        let names = projections.isEmpty ? [defaultProjection] : projections
        let enabled = Set(names)
        guard blocks > 0, blocks <= maxBlocks, blocks <= TrainingOptions.maximumBlocks,
              names.count == enabled.count, enabled.isSubset(of: available(blocks: blocks)) else {
            throw SuperGemError("Количество блоков или выбранные проекции недоступны для этой модели.")
        }
        let result = layers.prefix(blocks).reversed().flatMap { $0 }.filter { enabled.contains($0.projection) }
        guard !result.isEmpty, result.count <= StudioAdapter.maximumTargets,
              result.allSatisfy({ (1...65_536).contains($0.input) && (1...65_536).contains($0.output) }) else {
            throw SuperGemError("Проверьте размеры матриц и выбор проекций.")
        }
        return result
    }

    func validate(blocks: Int, projections: [String], rank: Int) throws {
        let selection = try targets(blocks: blocks, projections: projections)
        guard [4, 8, 16, 32].contains(rank) else { throw SuperGemError("Проверьте ранг LoRA.") }
        // F16 payload plus space for metadata, both tensor names and alignment.
        let bytes = selection.reduce(1024) { $0 + 256 + 2 * rank * ($1.input + $1.output) }
        guard bytes <= TrainingOptions.maximumBytes else {
            throw SuperGemError("LoRA превысит 16 МБ. Уменьшите ранг, число блоков или проекций.")
        }
    }
}

struct AttentionGeometry {
    let dimension: Int
    let rotated: Int
    let frequency: Float
    let window: Int
    let usesFactors: Bool
}

struct DecoderLayout {
    enum Mixer {
        case shortConv(kernel: Int)
        case attention(AttentionGeometry, heads: Int, kvHeads: Int, separateGate: Bool, jointGate: Bool)
        case delta(keys: Int, values: Int, dimension: Int, kernel: Int)
    }
    let index: Int
    let hidden: Int
    let width: Int
    let mixer: Mixer
    let targets: [StudioAdapter.Target]
    let names: [String]
    let weightBytes: Int
    let feedNorm: String
    let sandwich: Bool

    init(header: StudioGGUF, index: Int, hidden h: Int) throws {
        let prefix = "blk.\(index)."
        let arch = header.architecture
        let liquid = arch == "lfm2" || arch == "lfm3"
        let invalid = SuperGemError("Не удалось воспроизвести блок \(index + 1) этой модели. Проверьте формат GGUF.")
        var keys = [String]()
        var bytes = 0
        let projections = StudioAdapter.projections(for: arch)
        var matrices = [String: StudioAdapter.Target]()
        func check(_ name: String, _ shape: [Int], suffix: String = ".weight") throws {
            let key = prefix + name + suffix
            guard shape.allSatisfy({ (1...65_536).contains($0) }),
                  header.decodedShape(key) == shape, suffix != ".weight" || !header.hasTensor(prefix + name + ".bias"),
                  !header.hasTensor(prefix + name + ".scale"), !header.hasTensor(prefix + name + ".input_scale") else {
                throw invalid
            }
            bytes += shape.reduce(4, *)
            keys.append(key)
            if shape.count == 2, projections.contains(name) {
                matrices[name] = .init(layer: index, projection: name, input: shape[0], output: shape[1])
            }
        }
        func length(_ name: String, _ axis: Int = 0) throws -> Int {
            guard let shape = header.decodedShape(prefix + name + ".weight"),
                  shape.indices.contains(axis), (1...65_536).contains(shape[axis]) else { throw invalid }
            return shape[axis]
        }
        guard index > 0, index < header.blockCount, StudioAdapter.supportsMultipleTargets(architecture: arch),
              (1...16_384).contains(h) else { throw invalid }
        let ffn = try length("ffn_down")
        let feed = arch == "qwen35" ? "post_attention_norm" : "ffn_norm"
        let sandwich = liquid && header.hasTensor(prefix + "post_attention_norm.weight")
        try check("attn_norm", [h])
        try check(feed, [h])
        try check("ffn_down", [ffn, h])
        try check("ffn_up", [h, ffn])
        try check("ffn_gate", [h, ffn])
        if sandwich {
            try check("post_attention_norm", [h])
            try check("post_ffw_norm", [h])
        } else if header.hasTensor(prefix + "post_ffw_norm.weight") { throw invalid }
        if liquid, header.hasTensor(prefix + "shortconv.conv.weight") {
            let k = try length("shortconv.conv")
            guard (2...32).contains(k) else { throw invalid }
            try check("shortconv.in_proj", [h, 3 * h])
            try check("shortconv.out_proj", [h, h])
            try check("shortconv.conv", [k, h])
            mixer = .shortConv(kernel: k)
        } else if arch == "qwen35", header.hasTensor(prefix + "ssm_out.weight") {
            guard !header.hasTensor(prefix + "attn_qkv_gate.weight"),
                  !header.hasTensor(prefix + "ssm_beta_alpha.weight") else { throw invalid }
            let dim = try length("ssm_norm")
            let k = try length("ssm_conv1d")
            let values = try length("ssm_beta", 1)
            let combined = try length("attn_qkv", 1)
            let keysCount = (combined - values * dim) / (2 * dim)
            guard (1...256).contains(dim), (1...32).contains(k), (1...256).contains(values),
                  keysCount > 0, values.isMultiple(of: keysCount), (2 * keysCount + values) * dim == combined else { throw invalid }
            try check("attn_qkv", [h, combined])
            try check("attn_gate", [h, values * dim])
            try check("ssm_out", [values * dim, h])
            try check("ssm_alpha", [h, values])
            try check("ssm_beta", [h, values])
            try check("ssm_dt", [values], suffix: ".bias")
            try check("ssm_a", [values], suffix: "")
            try check("ssm_conv1d", [k, combined])
            try check("ssm_norm", [dim])
            mixer = .delta(keys: keysCount, values: values, dimension: dim, kernel: k)
        } else {
            guard !header.hasTensor(prefix + "attn_qkv.weight") else { throw invalid }
            let dim = try length("attn_q_norm")
            let geometry = try header.attentionGeometry(layer: index, dimension: dim)
            let heads = try length("attn_output") / dim
            let kv = try length("attn_k", 1) / dim
            guard dim <= 512, (1...256).contains(heads), kv > 0, heads.isMultiple(of: kv) else { throw invalid }
            try check("attn_q", [h, heads * dim * (arch == "qwen35" ? 2 : 1)])
            try check("attn_k", [h, kv * dim])
            try check("attn_v", [h, kv * dim])
            try check("attn_output", [heads * dim, h])
            try check("attn_q_norm", [dim])
            try check("attn_k_norm", [dim])
            if arch == "lfm3" { try check("attn_gate", [h, heads]) }
            if geometry.usesFactors { keys.append("rope_freqs.weight") }
            mixer = .attention(geometry, heads: heads, kvHeads: kv, separateGate: arch == "lfm3", jointGate: arch == "qwen35")
        }
        guard bytes <= 1_500_000_000 else { throw invalid }
        self.index = index
        hidden = h
        width = ffn
        self.sandwich = sandwich
        feedNorm = feed
        targets = projections.compactMap { matrices[$0] }
        names = keys
        weightBytes = bytes
    }
}
