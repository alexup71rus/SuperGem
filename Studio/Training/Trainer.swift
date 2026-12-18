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

enum StudioTrainer {
    static func run(model url: URL, job: TrainingJob, send: @escaping StudioSink) throws -> TrainingSummary {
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
        let data = job.records.filter(\.suitable)
        guard !data.isEmpty else { throw SuperGemError("Нет выбранных примеров.") }
        send(.progress("Проверка базовой модели", 0.01))
        let header = try StudioGGUF(url: url)
        try header.checkTrainingSupport()
        let hash = try StudioAdapter.checksum(of: url) { try Task.checkCancellation() }
        send(.progress("Подготовка выходного слоя", 0.03))
        let head = try header.trainingHead(blocks: cfg.blocks)
        let base = StudioAdapter.Base(checksum: hash, architecture: header.architecture,
                                      layer: header.blockCount - 1, input: head.inputSize, output: head.hiddenSize,
                                      projection: header.projection, previousInput: head.tail?.previousWidth)
        let startingWeights = try job.startingAdapter.map { source in
            send(.progress("Проверка исходного адаптера", 0.04))
            return try StudioGGUF.readAdapter(from: source, against: base, rank: cfg.rank,
                                               expectedDigest: job.startingDigest)
        }
        let width = head.tail?.previousWidth ?? head.inputSize
        let history = (head.tail?.kernel ?? 1) - 1
        let optimizer = try LoRAOptimizer(head: head, rank: cfg.rank, learningRate: Float(cfg.rate), seed: 23071,
                                          weights: startingWeights)
        send(.progress("Загрузка базовой модели", 0.05))
        let model = try FrozenTrainingModel(header: header, head: head, limit: cfg.context)
        let samples = try model.sequences(data)
        let tokens = samples.reduce(0) { $0 + $1.target.count }
        let cacheSize = min(512 * 1_048_576, Int(ProcessInfo.processInfo.physicalMemory / 32))
        var bytesAvailable = cacheSize
        var cache = [Int: [LoRAFeatures]]()
        var steps = 0
        var losses = [Float]()
        var lastSent: TimeInterval = 0
        var needsReplayCheck = header.architecture != "lfm2" && header.architecture != "lfm3"

        // Two independent passes measure mean token loss over the *same* training
        // set before the first and after the last update, never a quality score.
        func pass(_ epoch: Int) throws -> Float {
            let training = 1...cfg.epochs ~= epoch
            var batch = FeatureBatch(width: width, hidden: head.hiddenSize, limit: cfg.batch, history: history)
            var seen = 0
            var cumulative = Double(0)
            let phase = epoch == 0 ? "До обучения" : training ? "Эпоха \(epoch) из \(cfg.epochs)" : "После обучения"
            func report(force: Bool) {
                let now = ProcessInfo.processInfo.systemUptime
                if force || now - lastSent > 0.1 {
                    let part = (Double(epoch) + Double(seen) / Double(tokens)) / Double(cfg.epochs + 2)
                    send(.progress("\(phase)  ·  \(seen) из \(tokens) токенов", 0.07 + 0.90 * part))
                    lastSent = now
                }
            }
            func step(_ features: LoRAFeatures) throws {
                try Task.checkCancellation()
                let loss = try optimizer.step(features, training: training)
                cumulative += Double(loss) * Double(features.count)
                seen += features.count
                if training {
                    steps += 1
                    send(.loss(epoch: epoch, step: steps, value: loss))
                }
                report(force: false)
            }
            report(force: true)
            let order = training ? samples.indices.shuffled() : Array(samples.indices)
            for i in order {
                try Task.checkCancellation()
                if let blocks = cache[i] {
                    for block in blocks { try batch.add(block, consume: step) }
                    continue
                }
                var retained = [LoRAFeatures]()
                var size = 0
                var save = epoch == 0 && bytesAvailable > 0
                try model.features(samples[i]) { block, logits in
                    if needsReplayCheck {
                        guard let logits else { throw LocalEngineError.generation }
                        let first = LoRAFeatures(count: 1, inputs: Array(block.inputs.prefix(head.inputSize)),
                                                 projected: Array(block.projected.prefix(head.hiddenSize)),
                                                 residuals: Array(block.residuals.prefix(head.hiddenSize)),
                                                 targets: Array(block.targets.prefix(1)))
                        try optimizer.checkFrozenLogits(first, referenceLogits: UnsafePointer(logits))
                        needsReplayCheck = false
                    }
                    if save {
                        size += block.byteCount
                        if size <= bytesAvailable { retained.append(block) }
                        else { save = false; retained.removeAll() }
                    }
                    try batch.add(block, consume: step)
                }
                if save {
                    cache[i] = retained
                    bytesAvailable -= size
                }
            }
            try batch.flush(consume: step)
            guard seen == tokens else { throw SuperGemError("Не все токены ответа обработаны.") }
            return Float(cumulative / Double(tokens))
        }

        let before = try pass(0)
        for epoch in 1...cfg.epochs { losses.append(try pass(epoch)) }
        let after = try pass(cfg.epochs + 1)
        send(.progress("Проверка и сохранение LoRA", 0.98))
        try Task.checkCancellation()
        let previous = optimizer.previous
        let changed: Bool
        if let startingWeights {
            func differs(_ trained: [Float], from saved: [Float]) -> Bool {
                zip(trained, saved).contains { Float16($0.0) != Float16($0.1) }
            }
            let finalChanged = differs(optimizer.a, from: startingWeights.a) || differs(optimizer.b, from: startingWeights.b)
            if let previous, let saved = startingWeights.previous {
                changed = finalChanged || differs(previous.a, from: saved.a) || differs(previous.b, from: saved.b)
            } else {
                changed = finalChanged
            }
        } else {
            changed = optimizer.b.contains { Float16($0) != 0 } && (previous?.b.contains { Float16($0) != 0 } ?? true)
        }
        guard changed else {
            throw SuperGemError("Параметры LoRA не изменились после округления до F16. Проверьте шаг обучения.")
        }
        try StudioGGUF.writeAdapter(to: job.target, name: job.name, architecture: header.architecture,
                                    baseHash: hash, block: base.layer, rank: cfg.rank, a: optimizer.a, b: optimizer.b,
                                    projection: header.projection, previous: previous, replaceExisting: false)
        do {
            let saved = try StudioAdapter.read(from: job.target)
            _ = try StudioAdapter.validate(saved, against: base)
            return TrainingSummary(sha256: hash, tokens: tokens, steps: steps, before: before, after: after,
                                   perEpoch: losses, adapterDigest: Data(SHA256.hash(data: saved)))
        } catch {
            try? FileManager.default.removeItem(at: job.target)
            throw error
        }
    }
}
