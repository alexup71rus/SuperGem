import Foundation

enum TrainingControlTests {
    @MainActor static func run() throws {
        try schedules()
        try targetSettings()
        try selection()
        try menus()
        try isolation()
        print("PASS learning schedule, projection settings, epoch selection, training-only menu variants and held-out groups.")
    }

    private static func schedules() throws {
        let old = Data(#"{"rank":8,"epochs":3,"rate":0.0001,"context":4096,"batch":128}"#.utf8)
        var settings = try JSONDecoder().decode(TrainingSettings.self, from: old)
        struct Recipe: Decodable { let settings: TrainingSettings }
        let legacy = try JSONDecoder().decode(Recipe.self, from: Data("{\"settings\":".utf8) + old + Data("}".utf8))
        guard !legacy.settings.decayRate, !legacy.settings.varyTools, legacy.settings.projections.isEmpty,
              legacy.settings.resolvedProjections(default: "proj") == ["proj"] else {
            throw SuperGemError("A historical adapter must keep its original training settings")
        }
        let plan = TrainingSchedule(settings: settings, tokens: 129)
        guard settings.decayRate, settings.varyTools, plan.stepsPerEpoch == 2,
              abs(plan.rate(step: 0) - 0.0001) < 1e-10,
              abs(plan.rate(step: 5) - 0.00001) < 1e-10,
              (1...5).allSatisfy({ plan.rate(step: $0 - 1) > plan.rate(step: $0) }) else {
            throw SuperGemError("Schedule must include the final partial batch of each epoch")
        }
        settings.epochs = 1
        guard TrainingSchedule(settings: settings, tokens: 1).rate(step: 0) == Float(settings.rate) else {
            throw SuperGemError("Single step rate")
        }
        settings.decayRate = false
        settings.varyTools = false
        let saved = try JSONEncoder().encode(settings)
        let constant = TrainingSchedule(settings: settings, tokens: 256)
        guard try JSONDecoder().decode(TrainingSettings.self, from: saved) == settings,
              constant.rate(step: 1) == constant.rate(step: 0) else { throw SuperGemError("Constant rate or saved settings") }
    }

    @MainActor private static func targetSettings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio-targets-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = StudioState(root: root)
        let base = root.appendingPathComponent("fixture.gguf")
        try GGUFTests.modelFixture(penultimateWidth: 6, addTail: true).write(to: base)
        let reference = try ModelReference(base)
        // Strip the new capability cache to exercise reopening a pre-multi-target index.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference)) as? [String: Any] ?? [:]
        old.removeValue(forKey: "trainingOptions")
        let legacy = try JSONDecoder().decode(ModelReference.self, from: JSONSerialization.data(withJSONObject: old))
        try state.update { index in index.models = [legacy]; index.currentModel = legacy.id }
        let reopened = StudioState(root: root)
        guard reopened.trainingModel?.trainingOptions?.maxBlocks == 2,
              reopened.effectiveTrainingSettings.projections == ["ffn_down"] else {
            throw SuperGemError("Legacy model references must recover capabilities and the default projection")
        }
        let options = TrainingOptions(defaultProjection: "ffn_down", layers: [
            [.init(layer: 1, projection: "ffn_down", input: 4, output: 32),
             .init(layer: 1, projection: "ffn_gate", input: 32, output: 4),
             .init(layer: 1, projection: "shortconv.in_proj", input: 32, output: 96)],
            [.init(layer: 0, projection: "ffn_down", input: 6, output: 32)]
        ])
        old["trainingOptions"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(options))
        let model = try JSONDecoder().decode(ModelReference.self, from: JSONSerialization.data(withJSONObject: old))
        try reopened.update { $0.models = [model] }
        reopened.setTrainingProjection("ffn_down", enabled: false)
        guard reopened.effectiveTrainingSettings.projections == ["ffn_down"] else {
            throw SuperGemError("Cannot clear the last projection")
        }
        reopened.train.blocks = 2
        reopened.setTrainingProjection("ffn_gate", enabled: true)
        reopened.setTrainingProjection("not_in_gguf", enabled: true)
        let settings = reopened.effectiveTrainingSettings
        guard settings.projections == ["ffn_down", "ffn_gate"], settings.rank == 8,
              let targets = try model.trainingOptions?.targets(blocks: settings.blocks, projections: settings.projections),
              targets.count == 3 else {
            throw SuperGemError("Target selection must count only matrices present in the selected blocks")
        }
        try reopened.saveSettings()
        let restored = StudioState(root: root)
        guard restored.effectiveTrainingSettings == settings else {
            throw SuperGemError("Block and projection choices were lost when reopening")
        }
        let parent = AdapterVersion(id: UUID(), name: "source", created: Date(), dataset: restored.index.active,
            datasetName: restored.index.current.name, model: model, settings: settings, count: 0,
            result: .init(sha256: "", tokens: 1, steps: 1, before: 1, after: 1, perEpoch: [1]),
            validationCount: 0)
        var oldParent = parent
        oldParent.settings.projections = []
        oldParent.validationCount = nil
        try restored.update { $0.versions = [oldParent] }
        let legacyContinuation = StudioState(root: root)
        legacyContinuation.startFrom(oldParent.id)
        guard legacyContinuation.effectiveTrainingSettings.blocks == 2,
              legacyContinuation.effectiveTrainingSettings.projections == ["ffn_down"] else {
            throw SuperGemError("Opening a legacy recipe must keep its recorded block count")
        }
        try restored.update { $0.models = [model]; $0.versions = [parent] }
        restored.train = TrainingSettings(rank: 16, projections: ["shortconv.in_proj"])
        restored.startFrom(parent.id)
        restored.setTrainingProjection("ffn_gate", enabled: false)
        guard restored.effectiveTrainingSettings.rank == settings.rank,
              restored.effectiveTrainingSettings.blocks == settings.blocks,
              restored.effectiveTrainingSettings.projections == settings.projections,
              restored.train.projections == ["shortconv.in_proj"] else {
            throw SuperGemError("Continuation must preserve the parent structure without changing editable settings")
        }
        restored.startFrom(nil)
        guard restored.effectiveTrainingSettings.projections == ["shortconv.in_proj"],
              restored.effectiveTrainingSettings.rank == 16 else {
            throw SuperGemError("Starting from the base must restore editable settings")
        }
    }

    private static func selection() throws {
        var selection = EpochSelection()
        for value: Float in [3, 4, 2, 2] {
            try selection.record(value)
            guard !selection.shouldStop else { throw SuperGemError("Patience must reset on improvement") }
        }
        try selection.record(2.1)
        guard selection.best == 3, selection.shouldStop else { throw SuperGemError("Restore first minimum") }
        do {
            try selection.record(.nan)
            throw CancellationError()
        } catch is SuperGemError {}
        guard selection.validation.count == 5 else { throw SuperGemError("Invalid loss changed selection") }
    }

    private static func menus() throws {
        let samples = [
            TrainingSequence(sourceIndex: 0, prefix: [1, 2], target: [7]),
            TrainingSequence(sourceIndex: 0, prefix: [2, 1], target: [7], isVariant: true),
            TrainingSequence(sourceIndex: 1, prefix: [3, 4], target: [8, 9]),
            TrainingSequence(sourceIndex: 1, prefix: [4, 3], target: [8, 9], isVariant: true),
            TrainingSequence(sourceIndex: 1, prefix: [5], target: [10])
        ]
        let plan = try TrainingOrder(samples)
        let a = plan.indices(epoch: 1), b = plan.indices(epoch: 2)
        guard plan.originals == [0, 2, 4], plan.variantCount == 2, a == plan.indices(epoch: 1),
              a.sorted() == [0, 3, 4], b.sorted() == [1, 2, 4],
              [a, b].allSatisfy({ $0.flatMap { samples[$0].target }.sorted() == [7, 8, 9, 10] }) else {
            throw SuperGemError("A menu permutation must neither duplicate nor omit supervised tokens")
        }
        guard (try? TrainingOrder([samples[0], samples[3]])) == nil else {
            throw SuperGemError("A variant from a different conversation was accepted")
        }
        let tools = ["a","b","c","d"].map { StudioTool(name: $0, summary: "", parameters: #"{"type":"object"}"#) }
        let specs = try tools.map { try $0.spec() }
        for index in 0..<32 {
            let question = StudioMessage(role: .user, text: String(index))
            let calls = [StudioCall(name: "a"), StudioCall(name: "c")]
            var record = StudioRecord(messages: [question, .init(role: .assistant, calls: calls,
                                                                 availableTools: ["a","b","c"])], tools: tools)
            let original = record
            let first = ToolVariation.menu(for: record, tools: specs)
            let second = ToolVariation.menu(for: record, tools: specs)
            guard let first, first.index == 1, record == original, first.tools.map(\.name) == second?.tools.map(\.name) else {
                throw SuperGemError("Variants must be repeatable without editing the dialog")
            }
            let names = first.tools.map(\.name)
            guard names.sorted() == ["a","b","c"], names != ["a","b","c"] else {
                throw SuperGemError("Shuffling changed the set of available functions or kept the same order")
            }
            record.messages[1] = .init(role: .assistant, text: "ok", availableTools: ["a","b","c"])
            guard ToolVariation.menu(for: record, tools: specs)?.tools.map(\.name) == names else {
                throw SuperGemError("The reference answer influenced the permutation")
            }
            record.messages[1] = .init(role: .assistant, text: "ok", availableTools: ["d","a"])
            guard ToolVariation.menu(for: record, tools: specs)?.tools.map(\.name) == ["a","d"] else {
                throw SuperGemError("Do not remove tools when the reference is text")
            }
            record.messages[1].availableTools = []
            guard ToolVariation.menu(for: record, tools: specs) == nil else { throw SuperGemError("Empty tool menu changed") }
        }
    }

    private static func isolation() throws {
        func dialog(_ question: String) -> StudioRecord {
            StudioRecord(messages: [.init(role: .user, text: question), .init(role: .assistant, text: "ok")])
        }
        let first = dialog("Где ёлка?"), second = dialog("где елка.")
        let independent = dialog("Что принести")
        let split = QualitySplit.partition([first, second, independent], percent: 40)
        guard !split.test.isEmpty, Set(split.train.flatMap(QualitySplit.keys)).isDisjoint(with: split.test.flatMap(QualitySplit.keys))
        else { throw SuperGemError("Punctuation must not leak a prompt across partitions") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let job = TrainingJob(settings: .init(), records: [first], target: url, name: "test", validation: [second])
        var copy = try JSONDecoder().decode(TrainingJob.self, from: JSONEncoder().encode(job))
        guard copy.validation == [second] else { throw SuperGemError("Lost held-out rows in worker job") }
        do {
            _ = try StudioTrainer.checkedPartitions(copy)
            throw CancellationError()
        } catch let error as SuperGemError where error.localizedDescription.contains("отложенные диалоги") {}
        copy.validation = [independent]
        let valid = try StudioTrainer.checkedPartitions(copy)
        guard valid.train == [first], valid.validation == [independent] else {
            throw SuperGemError("Worker must keep independent validation separate")
        }
    }
}
