import CryptoKit
import Foundation

private struct FeatureBatch {
    let width: Int
    let hidden: Int
    let limit: Int
    let history: Int
    private(set) var positions: [Int] = []
    private(set) var x: [Float] = []
    private(set) var y: [Float] = []
    private(set) var r: [Float] = []
    private(set) var ids: [Int32] = []

    mutating func add(_ block: LoRAFeatures, consume: (LoRAFeatures) throws -> Void) throws {
        var offset = 0
        while offset < block.count {
            let end = offset + min(block.count - offset, limit - ids.count)
            if history > 0 {
                let start = history + r.count / hidden
                positions += start..<(start + end - offset)
            }
            x += block.inputs[(offset * width)..<((end + history) * width)]
            y += block.projected[(offset * hidden)..<((end + history) * hidden)]
            r += block.residuals[(offset * hidden)..<((end + history) * hidden)]
            ids += block.targets[offset..<end]
            offset = end
            if ids.count == limit { try flush(consume: consume) }
        }
    }

    mutating func flush(consume: (LoRAFeatures) throws -> Void) throws {
        guard !ids.isEmpty else { return }
        try consume(.init(count: ids.count, inputs: x, projected: y, residuals: r, targets: ids, positions: positions))
        positions.removeAll(keepingCapacity: true)
        x.removeAll(keepingCapacity: true)
        y.removeAll(keepingCapacity: true)
        r.removeAll(keepingCapacity: true)
        ids.removeAll(keepingCapacity: true)
    }
}

struct TrainingSchedule {
    let settings: TrainingSettings
    let tokens: Int

    var stepsPerEpoch: Int { (tokens + settings.batch - 1) / settings.batch }

    func rate(step: Int, totalSteps: Int? = nil) -> Float {
        let intervals = (totalSteps ?? (stepsPerEpoch * settings.epochs)) - 1
        guard settings.decayRate, intervals > 0 else { return Float(settings.rate) }
        let fraction = Double(min(step, intervals)) / Double(intervals)
        return Float(settings.rate * (1 - 0.9 * fraction))
    }
}

/// Epoch numbers are one-based. Equal validation losses keep the earlier snapshot.
struct EpochSelection {
    private(set) var validation = [Float]()
    private(set) var best = 0

    mutating func record(_ loss: Float) throws {
        guard loss.isFinite else { throw SuperGemError("Не удалось измерить ошибку на проверочных диалогах.") }
        validation.append(loss)
        if best == 0 || loss < validation[best - 1] { best = validation.count }
    }

    var shouldStop: Bool { best > 0 && validation.count - best >= 2 }
}

/// A local batch of experiments can reuse identical frozen features and collect
/// verified GGUF snapshots. The desktop worker has no disk cache of examples.
struct TrainingResources {
    var frozen: ((TrainingSequence) throws -> [LoRAFeatures])?
    var checkpoint: ((Int, URL) throws -> Void)?
    var useMetal = true
}

/// The two historical FFN-only configurations retain their fast streaming
/// implementation. All other layouts share the same epoch and snapshot policy.
private enum TrainingEngine {
    case compact(LoRAOptimizer)
    case decoder(DecoderSuffix, DecoderOptimizer)

    func factors(for targets: [StudioAdapter.Target]) -> DecoderPass.Factors {
        switch self {
        case .decoder(_, let optimizer): return optimizer.weights
        case .compact(let optimizer):
            var result = [targets[targets.count - 1].key: LoRAWeights(a: optimizer.a, b: optimizer.b)]
            if let previous = optimizer.previous {
                result[targets[0].key] = LoRAWeights(a: previous.a, b: previous.b)
            }
            return result
        }
    }
}

enum StudioTrainer {
    static func checkedPartitions(_ job: TrainingJob) throws -> (train: [StudioRecord], validation: [StudioRecord]) {
        let train = job.records.filter { $0.suitable && !$0.targets.isEmpty }
        guard !train.isEmpty else { throw SuperGemError("Нет выбранных примеров.") }
        let validation = job.validation ?? []
        guard validation.allSatisfy({ $0.suitable && !$0.targets.isEmpty }),
              Set(train.map(\.id)).isDisjoint(with: validation.map(\.id)),
              Set(train.flatMap(QualitySplit.keys)).isDisjoint(with: validation.flatMap(QualitySplit.keys)) else {
            throw SuperGemError("Проверьте отложенные диалоги. В них не должно быть обучающих примеров или черновиков.")
        }
        return (train, validation)
    }

    static func run(model url: URL, job: TrainingJob, resources: TrainingResources = .init(),
                    send: @escaping StudioSink) throws -> TrainingSummary {
        let cfg = job.settings
        guard [4, 8, 16, 32].contains(cfg.rank), (1...100).contains(cfg.epochs),
              (0.000001...0.01).contains(cfg.rate), (1...256).contains(cfg.batch),
              (512...16_384).contains(cfg.context) else { throw SuperGemError("Проверьте параметры обучения.") }
        guard !job.name.clean.isEmpty, job.name.utf8.count <= 256, job.name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SuperGemError("Укажите короткое имя адаптера в одну строку.")
        }
        guard job.target.isFileURL, !FileManager.default.fileExists(atPath: job.target.path) else {
            throw SuperGemError("Выберите новый файл для адаптера.")
        }
        let (data, validation) = try checkedPartitions(job)
        send(.progress("Проверка базовой модели", 0.01))
        let header = try StudioGGUF(url: url)
        try header.checkTrainingSupport()
        guard let options = header.trainingOptions else { throw StudioAdapter.Failure.incompatible }
        try options.validate(blocks: cfg.blocks, projections: cfg.projections, rank: cfg.rank)
        let targets = try options.targets(blocks: cfg.blocks, projections: cfg.projections)
        let compact = targets.allSatisfy { $0.projection == header.projection }
            && (cfg.blocks == 1 || cfg.blocks == 2 && header.supportsTwoBlocks)
        let hash = try StudioAdapter.checksum(of: url) { try Task.checkCancellation() }
        send(.progress("Подготовка выходного слоя", 0.03))
        let head = try header.trainingHead(blocks: compact ? cfg.blocks : 1)
        let base = StudioAdapter.Base(checksum: hash, architecture: header.architecture,
                                      layer: header.blockCount - 1, input: head.inputSize, output: head.hiddenSize,
                                      projection: header.projection, previousInput: head.tail?.previousWidth, targets: targets)
        let startingWeights = try job.startingAdapter.map { source in
            send(.progress("Проверка исходного адаптера", 0.04))
            return try StudioGGUF.readAdapter(from: source, against: base, rank: cfg.rank, targets: targets,
                                               expectedDigest: job.startingDigest)
        }
        let width = head.tail?.previousWidth ?? head.inputSize
        let history = (head.tail?.kernel ?? 1) - 1
        let suffix = compact ? nil : try DecoderSuffix(header: header, head: head, targets: targets, useMetal: resources.useMetal)
        let metal: MetalTraining?
        if compact && resources.useMetal {
            metal = try MetalTraining.compactEngine(header: header, head: head)
        } else { metal = suffix?.metal }
        func makeEngine(_ factors: DecoderPass.Factors?) throws -> TrainingEngine {
            if let suffix {
                return .decoder(suffix, try DecoderOptimizer(targets: targets, rank: cfg.rank, starting: factors))
            }
            var restored = factors?[targets[targets.count - 1].key]
            if targets.count == 2, let previous = factors?[targets[0].key] {
                restored?.previous = (previous.a, previous.b)
            }
            return .compact(try LoRAOptimizer(head: head, rank: cfg.rank, learningRate: Float(cfg.rate),
                                               seed: 23071, weights: restored, metal: metal, targets: targets))
        }
        let optimizer = try makeEngine(startingWeights)
        send(.progress("Загрузка базовой модели", 0.05))
        let model = try FrozenTrainingModel(header: header, head: head, limit: cfg.context)
        let training = try model.sequences(data, varyTools: cfg.varyTools)
        let control = validation.isEmpty ? [] : try model.sequences(validation)
        let samples = training + control
        let trainingOrder = try TrainingOrder(training)
        let tokens = trainingOrder.originals.reduce(0) { $0 + training[$1].target.count }
        let validationTokens = control.reduce(0) { $0 + $1.target.count }
        let schedule = TrainingSchedule(settings: cfg, tokens: tokens)
        // The partitions have distinct indices even when both start at conversation zero.
        let testRange = Array(training.count..<samples.count)
        let memory = ProcessInfo.processInfo.physicalMemory
        var bytesAvailable = min(3 * 1_024 * 1_048_576, Int(memory / 6))
        var cache = [Int: [LoRAFeatures]]()
        var steps = 0
        var losses = [Float]()
        var lastSent: TimeInterval = 0
        var needsReplayCheck = true
        var completed = 0
        let total = tokens * (cfg.epochs + 2) + validationTokens * (cfg.epochs + 1)

        // Completed replies are indivisible in the causal decoder. Count real
        // minibatches so that decay reaches its requested endpoint.
        let decoderSteps = compact ? 0 : (1...cfg.epochs).reduce(0) { total, epoch in
            var pending = 0, batches = 0
            for i in trainingOrder.indices(epoch: epoch) {
                pending += samples[i].target.count
                if pending >= cfg.batch { batches += 1; pending = 0 }
            }
            return total + batches + (pending > 0 ? 1 : 0)
        }
        var frozenInputs = [Int: DecoderInput]()
        if !compact { bytesAvailable = min(bytesAvailable / 4, 512 * 1_048_576) }

        func pass(_ engine: TrainingEngine, phase: String, epoch: Int? = nil, checking: Bool = false) throws -> Float {
            let count = checking ? validationTokens : tokens
            let order = epoch.map(trainingOrder.indices(epoch:)) ?? (checking ? testRange : trainingOrder.originals)
            var seen = 0
            var cumulative = Double(0)
            func report(force: Bool) {
                let now = ProcessInfo.processInfo.systemUptime
                if force || seen == count || now - lastSent > 0.1 {
                    let part = Double(completed + seen) / Double(total)
                    let backend: String
                    if let metal, metal.active, metal.passes > 0 || metal.fallbacks == 0 {
                        backend = metal.fallbacks == 0 ? "Metal" : "Metal + CPU"
                    } else { backend = "CPU" }
                    send(.progress("\(phase)  ·  \(seen) из \(count) токенов  ·  \(backend)", 0.07 + 0.90 * part))
                    lastSent = now
                }
            }
            report(force: true)
            switch engine {
            case let .decoder(suffix, adaptive):
                var batchLoss = Double(0)
                for i in order {
                    try Task.checkCancellation()
                    let input: DecoderInput
                    if let stored = frozenInputs[i] { input = stored }
                    else {
                        var fresh = try model.boundary(samples[i], before: suffix.first, reference: needsReplayCheck)
                        if needsReplayCheck {
                            _ = try suffix.checkBase(fresh)
                            needsReplayCheck = false
                            fresh.reference = []
                        }
                        input = fresh
                        let size = input.values.count * MemoryLayout<Float>.stride
                        if epoch == nil, size <= bytesAvailable {
                            frozenInputs[i] = input
                            bytesAvailable -= size
                        }
                    }
                    let result = try suffix.evaluate(input, adapters: adaptive.weights, derivatives: epoch != nil)
                    let loss = Double(result.loss) * Double(input.targets.count)
                    cumulative += loss
                    seen += input.targets.count
                    if let epoch {
                        try adaptive.accumulate(result.gradients, tokens: input.targets.count)
                        batchLoss += loss
                        if adaptive.pending >= cfg.batch || seen == count {
                            let mean = Float(batchLoss / Double(adaptive.pending))
                            try adaptive.flush(rate: schedule.rate(step: steps, totalSteps: decoderSteps), metal: metal)
                            steps += 1
                            send(.loss(epoch: epoch, step: steps, value: mean))
                            batchLoss = 0
                        }
                    }
                    report(force: false)
                }
            case .compact(let evaluator):
                var batch = FeatureBatch(width: width, hidden: head.hiddenSize, limit: cfg.batch, history: history)
                func step(_ features: LoRAFeatures) throws {
                    try Task.checkCancellation()
                    let loss = try evaluator.step(features, training: epoch != nil, rate: schedule.rate(step: steps))
                    cumulative += Double(loss) * Double(features.count)
                    seen += features.count
                    if let epoch {
                        steps += 1
                        send(.loss(epoch: epoch, step: steps, value: loss))
                    }
                    report(force: false)
                }
                for i in order {
                    try Task.checkCancellation()
                    if let blocks = cache[i] {
                        for block in blocks { try batch.add(block, consume: step) }
                        continue
                    }
                    var retained = [LoRAFeatures]()
                    var size = 0
                    var save = epoch == nil && bytesAvailable > 0
                    func checkReplay(_ block: LoRAFeatures, _ logits: UnsafeMutablePointer<Float>?) throws {
                        guard needsReplayCheck else { return }
                        guard let logits else { throw LocalEngineError.generation }
                        try evaluator.checkFrozenLogits(block, referenceLogits: UnsafePointer(logits))
                        needsReplayCheck = false
                    }
                    func feed(_ block: LoRAFeatures, _ logits: UnsafeMutablePointer<Float>?) throws {
                        try checkReplay(block, logits)
                        if save {
                            size += block.byteCount
                            if size <= bytesAvailable { retained.append(block) }
                            else { save = false; retained.removeAll() }
                        }
                        try batch.add(block, consume: step)
                    }
                    let sample = samples[i]
                    if let frozen = resources.frozen {
                        let blocks = try frozen(sample)
                        guard blocks.flatMap(\.targets) == sample.target else {
                            throw SuperGemError("Целевые токены изменились.")
                        }
                        if needsReplayCheck {
                            // Precomputed features carry no reference logits.
                            // Decode one target and compare against the cached features.
                            guard let target = sample.target.first, let firstBlock = blocks.first else {
                                throw LocalEngineError.generation
                            }
                            let first = TrainingSequence(sourceIndex: sample.sourceIndex, prefix: sample.prefix, target: [target])
                            try model.features(first) { _, logits in try checkReplay(firstBlock, logits) }
                            guard !needsReplayCheck else { throw LocalEngineError.generation }
                        }
                        for block in blocks { try feed(block, nil) }
                    } else {
                        try model.features(sample, consume: feed)
                    }
                    if save {
                        cache[i] = retained
                        bytesAvailable -= size
                    }
                }
                try batch.flush(consume: step)
            }
            guard seen == count, seen > 0, cumulative.isFinite else {
                throw SuperGemError("Не удалось обработать все токены ответа.")
            }
            completed += count
            return Float(cumulative / Double(count))
        }

        // Compare the actual rounded GGUF weights, keeping the optimizer and
        // its Adam state untouched between epochs. No copies enter the library.
        let folder = job.target.deletingLastPathComponent().appendingPathComponent(".epochs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        func snapshot(_ epoch: Int) -> URL { folder.appendingPathComponent("epoch-\(epoch).gguf") }
        func load(_ epoch: Int) throws -> TrainingEngine {
            let saved = try StudioGGUF.readAdapter(from: snapshot(epoch), against: base, rank: cfg.rank, targets: targets)
            return try makeEngine(saved)
        }

        let before = try pass(optimizer, phase: "До обучения")
        let validationBefore = control.isEmpty ? nil : try pass(optimizer, phase: "Исходная проверка", checking: true)
        var selection = EpochSelection()
        for epoch in 1...cfg.epochs {
            losses.append(try pass(optimizer, phase: "Эпоха \(epoch) из \(cfg.epochs)", epoch: epoch))
            guard !control.isEmpty || epoch == cfg.epochs || resources.checkpoint != nil else { continue }
            let path = snapshot(epoch)
            try StudioGGUF.writeAdapter(to: path, name: job.name, architecture: header.architecture,
                                        baseHash: hash, rank: cfg.rank, targets: targets,
                                        weights: optimizer.factors(for: targets), replaceExisting: false)
            let previousBest = selection.best
            if !control.isEmpty {
                let loss = try pass(load(epoch), phase: "Проверка эпохи \(epoch)", checking: true)
                try selection.record(loss)
            }
            if let checkpoint = resources.checkpoint {
                try checkpoint(epoch, path)
            } else if !control.isEmpty {
                // Only the winner is needed when no caller collects the other snapshots.
                let discarded = selection.best == epoch ? previousBest : epoch
                if discarded > 0 { try? FileManager.default.removeItem(at: snapshot(discarded)) }
            }
            if selection.shouldStop { break }
        }
        let chosen = control.isEmpty ? losses.count : selection.best
        let winner = try load(chosen)
        if losses.count < cfg.epochs { completed = total - tokens }
        let after = try pass(winner, phase: "После обучения · эпоха \(chosen)")
        send(.progress("Проверка и сохранение LoRA", 0.98))
        try Task.checkCancellation()
        let final = winner.factors(for: targets)
        let changed: Bool
        if let startingWeights {
            changed = final.contains { key, pair in
                pair.a != startingWeights[key]?.a || pair.b != startingWeights[key]?.b
            }
        } else {
            changed = final.values.allSatisfy { pair in pair.b.contains { $0 != 0 } }
        }
        guard changed else {
            throw SuperGemError("Параметры LoRA не изменились после округления до F16. Проверьте шаг обучения.")
        }
        try FileManager.default.moveItem(at: snapshot(chosen), to: job.target)
        do {
            try Task.checkCancellation()
            let saved = try StudioAdapter.read(from: job.target)
            _ = try StudioAdapter.validate(saved, against: base)
            return TrainingSummary(sha256: hash, tokens: tokens, steps: steps, before: before, after: after,
                                   perEpoch: losses, adapterDigest: Data(SHA256.hash(data: saved)),
                                   selectedEpoch: chosen, validationBefore: validationBefore,
                                   validationPerEpoch: control.isEmpty ? nil : selection.validation,
                                   toolVariants: trainingOrder.variantCount)
        } catch {
            try? FileManager.default.removeItem(at: job.target)
            throw error
        }
    }
}
