import Foundation

/// Opt-in, local LFM or Qwen3.5 weights, synthetic tokens only. A silent CPU fallback
/// cannot pass this audit. No dependency on Studio's library or preferences.
enum MetalTrainingTests {
    private static let rank = 8
    private static let projections = ["ffn_down", "attn_q", "attn_v"]

    static func run(_ url: URL) throws {
        let header = try StudioGGUF(url: url)
        guard let options = header.trainingOptions, options.maxBlocks >= 4 else {
            throw SuperGemError("Expected a supported model with at least four trainable blocks")
        }
        if header.architecture == "qwen35" { try autoreleasepool { try delta() } }
        try autoreleasepool { try decoder(header, options) }
        for blocks in 1...(header.supportsTwoBlocks ? 2 : 1) {
            try autoreleasepool { try compact(header, options, blocks: blocks) }
        }
        try autoreleasepool { try roundTrip(url, options) }
    }

    private static func relative(_ a: [Float], _ b: [Float]) throws -> Double {
        guard !a.isEmpty, a.count == b.count else { throw StudioAdapter.Failure.invalid }
        var error = 0.0, norm = 0.0
        for (x,y) in zip(a,b) {
            let d = Double(x) - Double(y)
            error += d * d
            norm += Double(x) * Double(x)
        }
        guard norm.isFinite, norm > 0, error.isFinite else { throw SuperGemError("Empty or invalid derivative") }
        return sqrt(error / norm)
    }

    private static func compare(_ a: LoRAWeights, _ b: LoRAWeights) throws -> Double {
        var error = try max(relative(a.a,b.a), relative(a.b,b.b))
        if let x = a.previous, let y = b.previous {
            error = try max(error, relative(x.a,y.a), relative(x.b,y.b))
        } else if a.previous != nil || b.previous != nil { throw StudioAdapter.Failure.invalid }
        return error
    }

    private static func check(_ cpu: Float, _ gpu: Float, _ worst: Double, _ metal: MetalTraining) throws {
        print("Loss", cpu, gpu, "max relative L2", worst, "Metal passes", metal.passes, "fallbacks", metal.fallbacks)
        guard metal.passes > 0, metal.fallbacks == 0, abs(cpu - gpu) < 0.0001, worst < 0.0001 else {
            throw SuperGemError("CPU and Metal diverged")
        }
    }

    private static func factors(_ targets: [StudioAdapter.Target]) throws -> DecoderPass.Factors {
        var fixed = try DecoderOptimizer(targets: targets, rank: rank, starting: nil).weights
        var random = SplitMix64(state: 122)
        // B is nonzero to exercise the derivatives of both A and B on the first step.
        for t in targets {
            let b = (0..<(rank * t.output)).map { _ in (random.unitFloat() - 0.5) * 0.02 }
            fixed[t.key] = LoRAWeights(a: fixed[t.key]!.a, b: b)
        }
        return fixed
    }

    // Compare every branch of the recurrence independently. A large
    // residual stream can hide errors in the small alpha and beta gradients.
    private static func delta() throws {
        guard let math = MetalMath(qwen: true) else { throw MetalTrainingError.device }
        let rows = 64, keys = 2, values = 4, dimension = 128, kernel = 4
        let channels = (2 * keys + values) * dimension, width = values * dimension
        let epsilon: Float = 0.000001
        var rng = SplitMix64(state: 184)
        func series(_ count: Int) -> [Float] { (0..<count).map { _ in rng.unitFloat() - 0.5 } }
        let x = series(rows * channels), gate = series(rows * width), dy = series(rows * width)
        let alpha = series(rows * values), beta = series(rows * values)
        let filter = series(channels * kernel), bias = series(values), norm = series(dimension)
        let decay: [Float] = [-0.31, -0.02, -0.17, -0.65]
        let cpu = try DeltaNet(qkv: x, gate: gate, alpha: alpha, beta: beta, rows: rows,
                               keyHeads: keys, valueHeads: values, dimension: dimension, kernel: kernel,
                               convolution: filter, decay: decay, bias: bias, norm: norm, epsilon: epsilon)
        let expected = try cpu.backward(dy)
        let batch = try MetalBatch(math)
        let gpu = MetalDelta(batch: batch, keys: keys, values: values, kernel: kernel, epsilon: epsilon)
        let (core, back) = try gpu.forward(math.upload(x, columns: channels),
            alpha: math.upload(alpha, columns: values), beta: math.upload(beta, columns: values),
            bias: math.upload(bias, columns: values), decay: math.upload(decay, columns: values),
            filter: math.upload(filter, columns: kernel), recording: true)
        let tape = MetalDecoder(batch: batch, epsilon: epsilon, adapters: [:])
        let (unit, undoNorm) = try tape.norm(core, math.upload(norm, columns: dimension))
        let g = try math.upload(gate, columns: width)
        let output = try batch.empty(rows, width)
        try batch.kernel("swiglu", [g,unit,output], count: unit.count)
        let dg = try batch.empty(rows, width), du = try batch.empty(rows, width)
        try batch.kernel("swigluGrad", [g,unit,math.upload(dy, columns: width),dg,du], count: unit.count)
        let actual = try back(undoNorm(du))
        try batch.finish()
        for (reference, result) in [(cpu.output,output), (expected.qkv,actual.qkv), (expected.gate,dg),
                                    (expected.alpha,actual.alpha), (expected.beta,actual.beta)] {
            let error = try relative(reference, result.read())
            print("DeltaNet relative L2", error)
            guard error < 0.0001 else { throw SuperGemError("DeltaNet mismatch") }
        }
    }

    private static func decoder(_ header: StudioGGUF, _ options: TrainingOptions) throws {
        let head = try header.trainingHead()
        let targets = try options.targets(blocks: 4, projections: projections)
        let model = try FrozenTrainingModel(header: header, head: head, limit: 4096)
        let cpu = try DecoderSuffix(header: header, head: head, targets: targets)
        let gpu = try DecoderSuffix(header: header, head: head, targets: targets, useMetal: true)
        guard let metal = gpu.metal else { throw SuperGemError("Metal decoder unavailable") }
        let fixed = try factors(targets)
        let phrase = try model.tokenize("Red mugs, green umbrellas. Да, проверка. ")
        let prompt = Array(repeating: phrase, count: 4096 / phrase.count + 1).joined()
        let reply = try model.tokenize(String(repeating: "A few blue chairs and two green cups.", count: 25))
        let qwen = header.architecture == "qwen35"
        let seq = TrainingSequence(sourceIndex: 0, prefix: Array(prompt.prefix(qwen ? 147 : 1024)), target: Array(reply.prefix(27)))
        let input = try model.boundary(seq, before: cpu.first, reference: true)
        _ = try gpu.checkBase(input)
        let a = try cpu.evaluate(input, adapters: fixed, derivatives: true)
        let b = try gpu.evaluate(input, adapters: fixed, derivatives: true)
        var worst = 0.0
        for t in targets {
            guard let x = a.gradients[t.key], let y = b.gradients[t.key] else { throw StudioAdapter.Failure.invalid }
            worst = try max(worst, compare(x, y))
        }
        print("Decoder", metal.math.device.name, targets.count, "targets")
        try check(a.loss, b.loss, worst, metal)
        // Time boundary extraction, forward, backward, accumulation and Adam.
        // Both runs start at the same weights and include the frozen prefix.
        func step(_ decoder: DecoderSuffix) throws -> (Double, DecoderPass.Factors) {
            let optimizer = try DecoderOptimizer(targets: targets, rank: rank, starting: fixed)
            let start = ProcessInfo.processInfo.systemUptime
            let sample = try model.boundary(seq, before: decoder.first, reference: false)
            let result = try decoder.evaluate(sample, adapters: optimizer.weights, derivatives: true)
            try optimizer.accumulate(result.gradients, tokens: sample.targets.count)
            try optimizer.flush(rate: 0.00005, metal: decoder.metal)
            return (ProcessInfo.processInfo.systemUptime - start, optimizer.weights)
        }
        var times = [Double](), accelerated = [Double]()
        let trials = qwen ? 1 : 3
        for i in 0..<trials {
            let x: (Double, DecoderPass.Factors), y: (Double, DecoderPass.Factors)
            if i == 1 { y = try step(gpu); x = try step(cpu) }
            else { x = try step(cpu); y = try step(gpu) }
            times.append(x.0)
            accelerated.append(y.0)
            for t in targets {
                guard let l = x.1[t.key], let r = y.1[t.key], r.b != fixed[t.key]?.b,
                      try compare(l,r) < 0.001 else { throw SuperGemError("Update mismatch for \(t.key)") }
            }
        }
        guard metal.fallbacks == 0, metal.passes == trials + 2 else { throw SuperGemError("Missing Metal passes") }
        print("Median step, seconds", seq.prefix.count, "+", seq.target.count,
              "CPU", times.sorted()[trials / 2], "Metal", accelerated.sorted()[trials / 2])
        // Exercise sliced KV groups and activation recomputation, including
        // an unaligned length so that the trailing padding has no labels.
        let long = TrainingSequence(sourceIndex: 0, prefix: Array(prompt.prefix(qwen ? 882 : 2427)), target: Array(reply.prefix(131)))
        guard long.target.count == 131 else { throw SuperGemError("Missing second vocabulary tile") }
        let boundary = try model.boundary(long, before: cpu.first, reference: false)
        let plain = try cpu.evaluate(boundary, adapters: fixed, derivatives: true)
        let grouped = try gpu.evaluate(boundary, adapters: fixed, derivatives: true)
        var maximum = 0.0
        for t in targets {
            guard let x = plain.gradients[t.key], let y = grouped.gradients[t.key] else { throw StudioAdapter.Failure.invalid }
            maximum = try max(maximum, compare(x, y))
        }
        try check(plain.loss, grouped.loss, maximum, metal)
        try fallback(metal)
    }

    private static func fallback(_ metal: MetalTraining) throws {
        let miss: MetalMatrix? = try metal.encode { try $0.empty(1, metal.math.scratchLimit / 4 + 1) }
        guard miss == nil, metal.active, metal.fallbacks == 1 else { throw SuperGemError("Broken capacity fallback") }
        let gradient: [Float] = [0.2, -0.5, 0.01]
        var cpu = AdamParameters([0.5, -0.4, 0.3]), gpu = cpu
        for i in 1...4 {
            if i == 3 {
                let _: Bool? = try metal.encode { _ in throw MetalTrainingError.device }
                guard !metal.active else { throw SuperGemError("Device failure ignored") }
            }
            let update = AdamUpdate(iteration: i, learningRate: 0.001)
            let g = i.isMultiple(of: 2) ? gradient.reversed().map { -$0 } : gradient
            cpu = try cpu.applying(g, update: update)
            gpu = try AdamParameters.applying([(gpu,g)], update: update, metal: metal)[0]
            guard try relative(cpu.values, gpu.values) < 1e-6 else { throw SuperGemError("Lost Adam state") }
        }
    }

    private static func compact(_ header: StudioGGUF, _ options: TrainingOptions, blocks: Int) throws {
        let head = try header.trainingHead(blocks: blocks)
        let model = try FrozenTrainingModel(header: header, head: head, limit: 1024)
        guard let metal = try MetalTraining.compactEngine(header: header, head: head) else {
            throw SuperGemError("Metal compact training unavailable")
        }
        let targets = try options.targets(blocks: blocks, projections: [])
        let fixed = try factors(targets)
        var weights = fixed[targets.last!.key]!
        if blocks == 2, let first = fixed[targets[0].key] { weights.previous = (first.a, first.b) }
        func make(_ engine: MetalTraining?) throws -> LoRAOptimizer {
            try LoRAOptimizer(head: head, rank: rank, learningRate: 0.00005, seed: 1, weights: weights,
                              metal: engine, targets: targets)
        }
        let cpu = try make(nil), gpu = try make(metal)
        let prompt = try model.tokenize(String(repeating: "Count the red cups and chairs. ", count: 40))
        let seq = TrainingSequence(sourceIndex: 0, prefix: Array(prompt.prefix(129)),
                                   target: try model.tokenize("A few green cups and two red chairs."))
        try model.features(seq) { batch, logits in
            guard let logits else { throw LocalEngineError.generation }
            try gpu.checkFrozenLogits(batch, referenceLogits: UnsafePointer(logits))
            // Pack two replies in a single batch, each with its own convolution history.
            let span = batch.residuals.count / head.hiddenSize
            let joined = LoRAFeatures(count: batch.count * 2, inputs: batch.inputs + batch.inputs,
                                      projected: batch.projected + batch.projected, residuals: batch.residuals + batch.residuals,
                                      targets: batch.targets + batch.targets, positions: batch.positions + batch.positions.map { span + $0 })
            let a = try cpu.lossAndGradients(joined), b = try gpu.lossAndGradients(joined)
            print("Compact blocks", blocks)
            try check(a.loss, b.loss, compare(a.gradient, b.gradient), metal)
            _ = try cpu.step(joined, training: true)
            _ = try gpu.step(joined, training: true)
            let x = LoRAWeights(a: cpu.a, b: cpu.b, previous: cpu.previous)
            let y = LoRAWeights(a: gpu.a, b: gpu.b, previous: gpu.previous)
            guard metal.fallbacks == 0, metal.passes == 3, try compare(x, y) < 0.001 else {
                throw SuperGemError("Compact step mismatch")
            }
        }
        guard metal.passes > 0 else { throw SuperGemError("No compact samples") }
    }

    private static func roundTrip(_ url: URL, _ options: TrainingOptions) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        defer { try? FileManager.default.removeItem(at: file) }
        let sample = StudioRecord(messages: [.init(role: .user, text: "One green cup. How many cups?"),
                                             .init(role: .assistant, text: "One green cup.")])
        let cfg = TrainingSettings(rank: rank, epochs: 1, rate: 0.00005, context: 1024, batch: 64,
                                   blocks: 4, projections: projections, varyTools: false)
        let job = TrainingJob(settings: cfg, records: [sample], target: file, name: "Synthetic")
        let result = try StudioTrainer.run(model: url, job: job) { event in
            if case let .progress(text, _) = event { print(text) }
        }
        let targets = try options.targets(blocks: 4, projections: projections)
        let base = try StudioAdapter.inspectBase(at: url, checksum: result.sha256)
        let saved = try StudioGGUF.readAdapter(from: file, against: base, rank: rank, targets: targets,
                                               expectedDigest: result.adapterDigest)
        guard result.steps == 1, saved.count == targets.count,
              saved.values.allSatisfy({ $0.b.contains { $0 != 0 } }) else { throw StudioAdapter.Failure.invalid }
        let header = try StudioGGUF(url: url)
        let head = try header.trainingHead()
        let model = try FrozenTrainingModel(header: header, head: head, limit: 1024)
        let decoder = try DecoderSuffix(header: header, head: head, targets: targets, useMetal: true)
        guard let seq = try model.sequences([sample]).first else { throw LocalEngineError.generation }
        let reference = try model.reference(seq, before: decoder.first, adapter: file)
        let loaded = try decoder.evaluate(reference, adapters: saved, derivatives: false, check: true)
        guard decoder.metal?.passes == 1, abs(loaded.loss - result.after) < 0.001 else {
            throw SuperGemError("Adapter reload mismatch")
        }
        print("PASS Metal round trip", result.before, "->", loaded.loss)
    }
}
