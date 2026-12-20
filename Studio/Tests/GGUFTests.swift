import Foundation
import llama

enum GGUFTests {
    static func run() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let modelURL = directory.appendingPathComponent("model.gguf")
        let fixture = modelFixture()
        try fixture.write(to: modelURL)
        let model = try StudioGGUF(url: modelURL)
        try expect(model.architecture == "lfm2" && model.kind == "model" && model.blockCount == 1, "model metadata")
        let reference = try ModelReference(modelURL)
        try expect(!reference.supportsTwoBlocks, "one-block model must not offer two-block training")
        try rejected("missing convolution for two-block training") { _ = try model.trainingHead(blocks: 2) }
        try verifyMigration(in: directory, model: reference)
        try expect(model.name == "model" && model.template.isEmpty, "metadata defaults")
        let head = try model.trainingHead()
        try expect(head.inputSize == 4 && head.hiddenSize == 32 && head.vocabularySize == 2, "model dimensions")
        try expect(head.epsilon == 0.00001 && head.postNorm == nil && head.finalNorm == Array(repeating: 0.5, count: 32),
                   "LFM2 final norm alias")
        try expect(head.output == Array(repeating: 2, count: 32) + Array(repeating: -1, count: 32),
                   "tied Q8_0 output row order and values")

        let lfm3 = modelFixture(lfm3: true)
        try lfm3.write(to: modelURL, options: .atomic)
        try rejected("changed model during selection") { _ = try model.trainingHead() }
        let lfm3Head = try StudioGGUF(url: modelURL).trainingHead()
        try expect(lfm3Head.postNorm == Array(repeating: 0.25, count: 32), "LFM3 post-FFN norm")
        try expect(lfm3Head.output == Array(repeating: 3, count: 64), "explicit F16 output takes precedence")

        let adapterURL = directory.appendingPathComponent("adapter.gguf")
        let hash = String(repeating: "AB", count: 32)
        let a: [Float] = [1, 2, 3, 4, -1, -2, -3, -4, 0.1, 0.2, 0.3, 0.4, -0.1, -0.2, -0.3, -0.4]
        let b: [Float] = [0.5, -0.5, 0.25, -0.25, 1, -1, 2, -2, 0.1, -0.1, 0.3, -0.3]
        try StudioGGUF.writeAdapter(to: adapterURL, name: "Adapter", architecture: "lfm2", baseHash: hash,
                                    block: 15, rank: 4, a: a, b: b)
        let adapter = try StudioGGUF(url: adapterURL)
        try expect(adapter.kind == "adapter" && adapter.architecture == "lfm2" && adapter.name == "Adapter"
                   && adapter.baseHash == hash.lowercased(), "adapter round trip metadata")
        try verifyNativeAdapter(adapterURL, rank: 4, pairs: [(15, a, b)])
        let adapterBytes = try Data(contentsOf: adapterURL)
        let singleBlock = StudioAdapter.Base(checksum: hash.lowercased(), architecture: "lfm2", layer: 15, input: 4, output: 3)
        let rounded = try StudioGGUF.readAdapter(from: adapterURL, against: singleBlock, rank: 4)
        try expect(rounded.a == a.map { Float(Float16($0)) } && rounded.b == b.map { Float(Float16($0)) },
                   "warm-start restores the F16-rounded factors used by inference")
        try rejected("nonfinite adapter weight") {
            try StudioGGUF.writeAdapter(to: adapterURL, name: "Adapter", architecture: "lfm2", baseHash: hash,
                                        block: 15, rank: 4, a: [.infinity, 0, 0, 0], b: b)
        }
        try rejected("nonrectangular adapter matrix") {
            try StudioGGUF.writeAdapter(to: adapterURL, name: "Adapter", architecture: "lfm2", baseHash: hash,
                                        block: 15, rank: 4, a: [0], b: b)
        }
        try rejected("rank unsupported by the adapter loader") {
            try StudioGGUF.writeAdapter(to: adapterURL, name: "Adapter", architecture: "lfm2", baseHash: hash,
                                        block: 15, rank: 2, a: a, b: b)
        }
        for name in ["  ", "Adapter\nname", String(repeating: "я", count: 129)] {
            try rejected("name rejected by the adapter loader") {
                try StudioGGUF.writeAdapter(to: adapterURL, name: name, architecture: "lfm2", baseHash: hash,
                                            block: 15, rank: 4, a: a, b: b)
            }
        }
        try expect(try Data(contentsOf: adapterURL) == adapterBytes, "failed exports preserve the previous adapter")

        try denseHeads(modelURL: modelURL, adapterURL: adapterURL, hash: hash)

        let pairModelURL = directory.appendingPathComponent("two-blocks.gguf")
        try modelFixture(lfm3: true, penultimateWidth: 6, addTail: true).write(to: pairModelURL)
        let twoBlockModel = try StudioGGUF(url: pairModelURL)
        let tail = try twoBlockModel.trainingHead(blocks: 2).tail
        try expect(twoBlockModel.supportsTwoBlocks && tail?.kernel == 3 && tail?.previousWidth == 6,
                   "causal convolution supports both projections")
        try modelFixture(lfm3: true, penultimateWidth: 6, addTail: true, scaledTail: true).write(to: pairModelURL)
        let scaledModel = try StudioGGUF(url: pairModelURL)
        try expect(!scaledModel.supportsTwoBlocks, "two-block replay cannot omit a convolution projection scale")
        try scaledModel.checkTrainingSupport()
        try modelFixture(lfm3: true, penultimateWidth: 6).write(to: pairModelURL)
        let checksum = try StudioAdapter.checksum(of: pairModelURL, checkCancellation: {})
        let base = try StudioAdapter.inspectBase(at: pairModelURL, checksum: checksum)
        try expect(base.layer == 1 && base.previousInput == 6 && base.input == 4 && base.output == 32,
                   "native base tensor shapes")
        let previousA = (0..<24).map(Float.init)
        let previousB = Array(repeating: Float(0.5), count: 32 * 4)
        let finalA = (0..<16).map { -Float($0) }
        let finalB = Array(repeating: Float(-1), count: 32 * 4)
        try StudioGGUF.writeAdapter(to: adapterURL, name: "Two blocks", architecture: "lfm3", baseHash: checksum,
                                    block: 1, rank: 4, a: finalA, b: finalB, previous: (previousA, previousB))
        try verifyNativeAdapter(adapterURL, rank: 4, pairs: [(0, previousA, previousB), (1, finalA, finalB)])
        let combined = try StudioAdapter.read(from: adapterURL)
        try expect(try StudioAdapter.validate(combined, against: base) == "Two blocks", "two-block validation")
        let restored = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: 4)
        try expect(restored.a == finalA && restored.b == finalB
                   && restored.previous?.a == previousA && restored.previous?.b == previousB, "restore both LoRA projections")
        try rejected("different adapter with the same base and shape") {
            _ = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: 4, expectedDigest: Data(count: 32))
        }
        try rejected("wrong warm-start rank") {
            _ = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: 8)
        }
        try rejected("two-block adapter with one-block training") {
            let lastOnly = StudioAdapter.Base(checksum: checksum, architecture: "lfm3", layer: 1, input: 4, output: 32)
            _ = try StudioGGUF.readAdapter(from: adapterURL, against: lastOnly, rank: 4)
        }
        try rejected("warm-start base checksum mismatch") {
            let wrongBase = StudioAdapter.Base(checksum: hash.lowercased(), architecture: base.architecture,
                                               layer: base.layer, input: base.input, output: base.output,
                                               previousInput: base.previousInput)
            _ = try StudioGGUF.readAdapter(from: adapterURL, against: wrongBase, rank: 4)
        }
        try rejected("keep the destination if it appeared during training") {
            try StudioGGUF.writeAdapter(to: adapterURL, name: "Different", architecture: "lfm3", baseHash: checksum,
                                        block: 1, rank: 4, a: finalA, b: finalB, replaceExisting: false)
        }
        try expect(try StudioAdapter.read(from: adapterURL) == combined, "exclusive write preserves an existing destination")

        guard let alphaKey = combined.range(of: Data("adapter.lora.alpha".utf8)) else {
            throw SuperGemError("GGUF test failed. Missing adapter alpha.")
        }
        var wrongAlpha = combined
        let alphaOffset = alphaKey.upperBound + MemoryLayout<UInt32>.size
        var alphaBits = Float(2).bitPattern.littleEndian
        withUnsafeBytes(of: &alphaBits) { wrongAlpha.replaceSubrange(alphaOffset..<(alphaOffset + $0.count), with: $0) }
        try wrongAlpha.write(to: adapterURL)
        try rejected("warm-start alpha differs from rank") {
            _ = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: 4)
        }
        var wrongWeights = combined
        // Final matrix occupies the end of the aligned payload.
        wrongWeights[wrongWeights.count - 2] = 0x00
        wrongWeights[wrongWeights.count - 1] = 0x7c
        try wrongWeights.write(to: adapterURL)
        try rejected("nonfinite F16 warm-start weight") {
            _ = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: 4)
        }

        try multipleProjections(modelURL: pairModelURL, adapterURL: adapterURL)

        let broken = [
            ("truncated prefix", Data(fixture.prefix(10))),
            ("truncated tensor", Data(fixture.dropLast(63))),
            ("nested metadata array", modelFixture(arrayType: 9)),
            ("unbounded metadata array count", modelFixture(arrayCount: UInt64.max)),
            ("zero-width tensor", modelFixture(firstWidth: 0)),
            ("invalid tensor type", modelFixture(firstType: UInt32.max)),
            ("overflowing relative tensor offset", modelFixture(firstOffset: UInt64.max)),
            ("unexpected tensor offset", modelFixture(firstOffset: 64))
        ]
        for (description, bytes) in broken {
            try bytes.write(to: modelURL)
            try rejected(description) { _ = try StudioGGUF(url: modelURL) }
        }
    }

    private static func multipleProjections(modelURL: URL, adapterURL: URL) throws {
        try modelFixture(lfm3: true, penultimateWidth: 6, addTail: true).write(to: modelURL)
        let checksum = try StudioAdapter.checksum(of: modelURL, checkCancellation: {})
        let base = try StudioAdapter.inspectBase(at: modelURL, checksum: checksum)
        let targets = [
            StudioAdapter.Target(layer: 1, projection: "shortconv.in_proj", input: 32, output: 96),
            StudioAdapter.Target(layer: 0, projection: "ffn_down", input: 6, output: 32),
            StudioAdapter.Target(layer: 1, projection: "ffn_up", input: 32, output: 4)
        ]
        let rank = 4
        let weights = Dictionary(uniqueKeysWithValues: targets.enumerated().map { index, target in
            let a = Array(repeating: Float(index + 1), count: target.input * rank)
            let b = Array(repeating: Float(-index - 1), count: target.output * rank)
            return (target.key, LoRAWeights(a: a, b: b, previous: nil))
        })
        try StudioGGUF.writeAdapter(to: adapterURL, name: "Mixed", architecture: "lfm3", baseHash: checksum, rank: rank,
                                    targets: targets, weights: weights)
        let bytes = try StudioAdapter.read(from: adapterURL)
        try expect(try StudioAdapter.inspect(bytes, baseChecksum: checksum) == "Mixed", "mixed adapter transfer validation")
        try expect(try StudioAdapter.validate(bytes, against: base) == "Mixed", "mixed adapter base validation")
        let restored = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: rank, targets: targets)
        for target in targets {
            try expect(restored[target.key]?.a == weights[target.key]?.a &&
                       restored[target.key]?.b == weights[target.key]?.b, "factors keyed by the exact target")
        }
        try rejected("warm-start target set mismatch") {
            _ = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: rank, targets: Array(targets.dropLast()))
        }
        let wrongShape = StudioAdapter.Target(layer: 1, projection: "shortconv.in_proj", input: 32, output: 32)
        try rejected("base target tensor shape mismatch") {
            let wrongBase = StudioAdapter.Base(checksum: checksum, architecture: "lfm3", layer: 1, input: 4, output: 32,
                                               targets: [wrongShape] + targets.dropFirst())
            _ = try StudioAdapter.validate(bytes, against: wrongBase)
        }
        try rejected("duplicate target keys in export") {
            try StudioGGUF.writeAdapter(to: adapterURL, name: "Duplicate", architecture: "lfm3", baseHash: checksum,
                                        rank: rank, targets: targets + [targets[0]], weights: weights)
        }
    }

    private static func denseHeads(modelURL: URL, adapterURL: URL, hash: String) throws {
        let rank = 4
        let a = (0..<(4 * rank)).map(Float.init)
        let b = Array(repeating: Float(0.5), count: 32 * rank)
        for (architecture, nextLayers, layerWidth) in [
            ("qwen3", 0, 0), ("qwen35", 1, 0), ("gemma3", 0, 0), ("gemma4", 0, 0), ("gemma4", 0, 4)
        ] {
            let ple = layerWidth > 0
            let gemma = architecture.hasPrefix("gemma")
            try denseFixture(architecture, nextLayers: nextLayers, layerWidth: layerWidth).write(to: modelURL)
            let gguf = try StudioGGUF(url: modelURL)
            try gguf.checkTrainingSupport()
            try expect(gguf.blockCount == 1 && !gguf.supportsTwoBlocks && gguf.projection == (ple ? "proj" : "ffn_down"),
                       "dense projection and trunk selection")
            let head = try gguf.trainingHead()
            try expect(head.inputSize == 4 && head.hiddenSize == 32 && head.vocabularySize == 2, "dense head dimensions")
            try expect(head.output.isEmpty && head.outputReader != nil, "stream output matrix by vocabulary rows")
            try expect(head.logitSoftcap == (gemma ? 30 : 0) && head.layerScale == (architecture == "gemma4" ? 0.75 : 1)
                       && head.postNorm?.first == (gemma ? 0.25 : nil), "family-specific head and normalization")
            let row = try head.withOutput(1..<2) { Array(UnsafeBufferPointer(start: $0, count: 32)) }
            try expect(row == Array(repeating: -1, count: 32), "stream a selected quantized output row")
            try StudioGGUF.writeAdapter(to: adapterURL, name: "Dense", architecture: architecture, baseHash: hash,
                                        block: 0, rank: rank, a: a, b: b, projection: gguf.projection)
            try verifyNativeAdapter(adapterURL, rank: rank, projection: gguf.projection, pairs: [(0, a, b)])
            let base = try StudioAdapter.inspectBase(at: modelURL, checksum: hash.lowercased())
            let adapter = try StudioAdapter.read(from: adapterURL)
            try expect(try StudioAdapter.validate(adapter, against: base) == "Dense", "dense adapter validation")
            let restored = try StudioGGUF.readAdapter(from: adapterURL, against: base, rank: rank)
            try expect(restored.a == a && restored.b == b && restored.previous == nil, "restore one LoRA projection")
            if ple {
                try rejected("Gemma warm-start projection mismatch") {
                    let ffn = StudioAdapter.Base(checksum: base.checksum, architecture: architecture,
                                                  layer: base.layer, input: base.input, output: base.output)
                    _ = try StudioGGUF.readAdapter(from: adapterURL, against: ffn, rank: rank)
                }
            }
        }
        try denseFixture("gemma4", experts: 8).write(to: modelURL)
        try rejected("Gemma 4 MoE") { try StudioGGUF(url: modelURL).checkTrainingSupport() }
        try denseFixture("gemma3", causal: false).write(to: modelURL)
        try rejected("noncausal Gemma") { try StudioGGUF(url: modelURL).checkTrainingSupport() }
    }

    private static func denseFixture(_ arch: String, experts: Int = 0, nextLayers: Int = 0, layerWidth: Int = 0,
                                     causal: Bool = true) -> Data {
        var header = Data()
        var payload = Data()
        let gemma = arch.hasPrefix("gemma")
        var tensors: [(String, [UInt64], UInt32, Data)] = []
        func floatTensor(_ name: String, _ shape: [UInt64], _ value: Float) {
            tensors.append((name, shape, GGML_TYPE_F32.rawValue, floatData(value, count: Int(shape.reduce(1, *)))))
        }
        floatTensor("output_norm.weight", [32], 0.5)
        floatTensor("blk.0.ffn_gate.weight", [32, 4], 0)
        floatTensor("blk.0.ffn_up.weight", [32, 4], 0)
        floatTensor("blk.0.ffn_down.weight", [4, 32], 0)
        if gemma { floatTensor("blk.0.post_ffw_norm.weight", [32], 0.25) }
        if arch == "gemma4" { floatTensor("blk.0.layer_output_scale.weight", [1], 0.75) }
        if layerWidth > 0 {
            floatTensor("per_layer_token_embd.weight", [4, 2], 0)
            floatTensor("blk.0.inp_gate.weight", [32, 4], 0)
            floatTensor("blk.0.proj.weight", [4, 32], 0)
            floatTensor("blk.0.post_norm.weight", [32], 0.25)
        }
        var quantizedRows = Data()
        for scale: Float16 in [2, -1] {
            put(scale.bitPattern, in: &quantizedRows)
            quantizedRows.append(Data(repeating: 1, count: 32))
        }
        tensors.append(("token_embd.weight", [32, 2], GGML_TYPE_Q8_0.rawValue, quantizedRows))

        put(UInt32(0x46554747), in: &header)
        put(UInt32(3), in: &header)
        put(UInt64(tensors.count), in: &header)
        put(UInt64(9), in: &header)
        put("general.architecture", in: &header)
        put(UInt32(8), in: &header)
        put(arch, in: &header)
        for (key, value) in [("general.alignment", 64), (arch + ".block_count", 1 + nextLayers),
                             (arch + ".nextn_predict_layers", nextLayers), (arch + ".expert_count", experts),
                             (arch + ".embedding_length_per_layer_input", layerWidth)] {
            put(key, in: &header)
            put(UInt32(4), in: &header)
            put(UInt32(value), in: &header)
        }
        for (key, value) in [("attention.layer_norm_rms_epsilon", Float(1e-5)), ("final_logit_softcapping", gemma ? 30 : 0)] {
            put(arch + "." + key, in: &header)
            put(UInt32(6), in: &header)
            put(value.bitPattern, in: &header)
        }
        put(arch + ".attention.causal", in: &header)
        put(UInt32(7), in: &header)
        put(UInt8(causal ? 1 : 0), in: &header)
        for (name, shape, type, data) in tensors {
            put(name, in: &header)
            put(UInt32(shape.count), in: &header)
            for dimension in shape { put(dimension, in: &header) }
            put(type, in: &header)
            put(UInt64(payload.count), in: &header)
            payload.append(data)
            pad(&payload)
        }
        pad(&header)
        header.append(payload)
        return header
    }

    private static func verifyMigration(in directory: URL, model: ModelReference) throws {
        let old = Data(#"{"rank":4,"epochs":7,"rate":0.0002,"context":4096,"batch":16}"#.utf8)
        let settings = try JSONDecoder().decode(TrainingSettings.self, from: old)
        try expect(settings.blocks == 1 && settings.validationPercent == 20 && settings.epochs == 7, "existing dataset settings")
        try expect(TrainingSettings().blocks == 1, "start with a single projection")
        let store = try StudioLibrary(root: directory)
        var index = try store.index()
        index.datasets[0].configuration = settings
        index.datasets += [
            Dataset(name: "old defaults", configuration: .init(blocks: 2), usesSingleBlockDefaults: nil),
            Dataset(name: "custom", configuration: .init(epochs: 6, blocks: 2), usesSingleBlockDefaults: nil),
            Dataset(name: "explicit", configuration: .init(blocks: 2))
        ]
        let version = AdapterVersion(id: UUID(), name: "1", created: Date(), dataset: index.active,
                                     datasetName: index.current.name, model: model, settings: settings, count: 1,
                                     result: .init(sha256: "", tokens: 1, steps: 1, before: 1, after: 1, perEpoch: [1]))
        index.versions = [version]
        try store.save(index)
        let restored = try store.index()
        try expect(restored.datasets.map(\.configuration.blocks) == [1, 1, 2, 2], "only migrate legacy defaults")
        var saved = restored
        saved.datasets[1].configuration.blocks = 2
        try store.save(saved)
        let reopened = try store.index()
        try expect(reopened.datasets[1].configuration.blocks == 2, "respect the later choice of two blocks")
        try expect(restored.current.configuration == settings && restored.versions.first?.settings.blocks == 1
                   && restored.versions.first?.settings.validationPercent == 0, "legacy adapter training recipe")
    }

    private static func verifyNativeAdapter(_ url: URL, rank: Int, projection: String = "ffn_down",
                                            pairs: [(block: Int, a: [Float], b: [Float])]) throws {
        guard let context = gguf_init_from_file(url.path, gguf_init_params(no_alloc: true, ctx: nil)) else {
            throw SuperGemError("GGUF test failed. llama.cpp could not read the adapter.")
        }
        defer { gguf_free(context) }

        try expect(gguf_get_version(context) == 3 && gguf_get_n_kv(context) == 6
                   && gguf_get_n_tensors(context) == 2 * pairs.count && gguf_get_alignment(context) == 32, "native header")
        let alpha = gguf_find_key(context, "adapter.lora.alpha")
        try expect(alpha >= 0 && gguf_get_kv_type(context, alpha) == GGUF_TYPE_FLOAT32
                   && gguf_get_val_f32(context, alpha) == Float(rank), "native alpha")
        let adapterType = gguf_find_key(context, "adapter.type")
        try expect(adapterType >= 0 && gguf_get_kv_type(context, adapterType) == GGUF_TYPE_STRING
                   && String(cString: gguf_get_val_str(context, adapterType)) == "lora", "native adapter type")

        let bytes = try Data(contentsOf: url)
        var id: Int64 = 0
        var expectedOffset = 0
        for pair in pairs {
            for (suffix, width, height, values) in [("a", pair.a.count / rank, rank, pair.a),
                                                    ("b", rank, pair.b.count / rank, pair.b)] {
                let shape = gguf_get_tensor_ne(context, id)!
                let name = "blk.\(pair.block).\(projection).weight.lora_\(suffix)"
                try expect(gguf_get_tensor_type(context, id) == GGML_TYPE_F16
                           && String(cString: gguf_get_tensor_name(context, id)) == name
                           && shape[0] == width && shape[1] == height, "native matrix layout")
                let offset = gguf_get_tensor_offset(context, id)
                try expect(offset == expectedOffset, "native relative matrix offset")
                let start = gguf_get_data_offset(context) + offset
                for (element, value) in values.enumerated() {
                    let bits = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start + 2 * element, as: UInt16.self) }
                    try expect(Float16(bitPattern: UInt16(littleEndian: bits)) == Float16(value), "native matrix values")
                }
                id += 1
                expectedOffset += (values.count * 2 + 31) & ~31
            }
        }
    }

    static func modelFixture(lfm3: Bool = false, arrayType: UInt32 = 8, arrayCount: UInt64 = 2,
                                     firstWidth: UInt64 = 4, firstType: UInt32 = 0, firstOffset: UInt64 = 0,
                                     penultimateWidth: UInt64? = nil, addTail: Bool = false, scaledTail: Bool = false) -> Data {
        var header = Data()
        var payload = Data()
        let architecture = lfm3 ? "lfm3" : "lfm2"
        put(UInt32(0x46554747), in: &header)
        put(UInt32(3), in: &header)
        let tensorCount = (lfm3 ? 5 : 3) + (penultimateWidth == nil ? 0 : 1) + (addTail ? 8 : 0) + (scaledTail ? 1 : 0)
        put(UInt64(tensorCount), in: &header)
        put(UInt64(5), in: &header)

        put(architecture + ".attention.layer_norm_rms_epsilon", in: &header)
        put(UInt32(6), in: &header)
        put(Float(0.00001).bitPattern, in: &header)
        put("general.architecture", in: &header)
        put(UInt32(8), in: &header)
        put(architecture, in: &header)
        put(architecture + ".block_count", in: &header)
        put(UInt32(4), in: &header)
        put(UInt32(penultimateWidth == nil ? 1 : 2), in: &header)
        put("general.alignment", in: &header)
        put(UInt32(4), in: &header)
        put(UInt32(64), in: &header)
        put("general.tags", in: &header)
        put(UInt32(9), in: &header)
        put(arrayType, in: &header)
        put(arrayCount, in: &header)
        put("tag", in: &header)
        put("", in: &header)

        func tensor(_ name: String, _ shape: [UInt64], _ type: UInt32, _ data: Data, offset: UInt64? = nil) {
            put(name, in: &header)
            put(UInt32(shape.count), in: &header)
            for dimension in shape { put(dimension, in: &header) }
            put(type, in: &header)
            put(offset ?? UInt64(payload.count), in: &header)
            payload.append(data)
            pad(&payload)
        }

        if let penultimateWidth {
            tensor("blk.0.ffn_down.weight", [penultimateWidth, 32], 0, Data(count: Int(penultimateWidth) * 32 * 4),
                   offset: firstOffset)
        }
        let last = penultimateWidth == nil ? 0 : 1
        tensor("blk.\(last).ffn_down.weight", [firstWidth, 32], firstType, Data(count: 4 * 32 * 4),
               offset: penultimateWidth == nil ? firstOffset : nil)
        tensor(lfm3 ? "output_norm.weight" : "token_embd_norm.weight", [32], 0, floatData(0.5, count: 32))
        var quantizedRows = Data()
        for scale: Float16 in [2, -1] {
            put(scale.bitPattern, in: &quantizedRows)
            quantizedRows.append(Data(repeating: 1, count: 32))
        }
        tensor("token_embd.weight", [32, 2], GGML_TYPE_Q8_0.rawValue, quantizedRows)
        if lfm3 {
            tensor("blk.\(last).post_ffw_norm.weight", [32], 0, floatData(0.25, count: 32))
            var output = Data()
            for _ in 0..<64 { put(Float16(3).bitPattern, in: &output) }
            tensor("output.weight", [32, 2], GGML_TYPE_F16.rawValue, output)
        }
        if addTail {
            let prefix = "blk.\(last)."
            for (name, shape): (String, [UInt64]) in [
                ("attn_norm", [32]), ("shortconv.conv", [3, 32]), ("shortconv.in_proj", [32, 96]),
                ("shortconv.out_proj", [32, 32]), ("post_attention_norm", [32]),
                ("ffn_norm", [32]), ("ffn_gate", [32, 4]), ("ffn_up", [32, 4])
            ] {
                tensor(prefix + name + ".weight", shape, 0, floatData(0.125, count: Int(shape.reduce(1, *))))
            }
        }
        if scaledTail {
            tensor("blk.\(last).shortconv.in_proj.scale", [1], 0, floatData(0.5, count: 1))
        }

        pad(&header)
        header.append(payload)
        return header
    }

    private static func floatData(_ value: Float, count: Int) -> Data {
        var data = Data()
        for _ in 0..<count { put(value.bitPattern, in: &data) }
        return data
    }

    private static func put(_ string: String, in data: inout Data) {
        put(UInt64(string.utf8.count), in: &data)
        data.append(contentsOf: string.utf8)
    }

    private static func put<T: FixedWidthInteger>(_ value: T, in data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func pad(_ data: inout Data) {
        data.append(Data(count: (64 - data.count % 64) % 64))
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try condition() else { throw SuperGemError("GGUF test failed. \(description)") }
    }

    private static func rejected(_ description: String, _ operation: () throws -> Void) throws {
        do { try operation() }
        catch is SuperGemError { return }
        catch is StudioAdapter.Failure { return }
        throw SuperGemError("GGUF test failed. Expected rejection for \(description).")
    }
}
