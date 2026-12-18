import Foundation

/// Exercise the editor, phone import, training preview and launch guard with the same store.
@MainActor enum TrainingSetupTests {
    static func run() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio-setup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = StudioState(root: root)
        let library = try state.database()
        let base = root.appendingPathComponent("fixture.gguf")
        try GGUFTests.modelFixture().write(to: base)
        let model = try ModelReference(base)
        try state.update { index in index.addModels([model]); index.currentModel = model.id }
        try state.nameSet("First", create: true)
        let original = state.index.current
        let initial = StudioRecord(messages: [.init(role: .user, text: "u0"), .init(role: .assistant, text: "a0")])
        try state.add([initial])
        state.markForTraining([original], included: true)
        let mix = state.trainingMix
        let version = AdapterVersion(id: UUID(), name: "test", created: Date(), dataset: original.id,
            datasetName: original.name, model: model, settings: state.train, count: 1,
            result: .init(sha256: "", tokens: 2, steps: 1, before: 1, after: 1, perEpoch: [1]),
            validationCount: 0, recipe: .init(sources: [.init(id: original.id, name: original.name)],
                parent: nil, replayPercent: 0, replayCount: 0, replaySources: []))
        try Data([1]).write(to: library.adapter(version.id))
        try state.publish(version, history: mix.history)
        state.openTraining(from: version)
        guard state.trainingMix.replayOnly, state.trainingBlocker(state.trainingMix) == nil,
              state.effectiveTrainingSettings.epochs == 1 else {
            throw SuperGemError("A single extra epoch should be available on the same set")
        }
        state.extraEpochs = 2
        guard state.effectiveTrainingSettings.epochs == 2, state.train.epochs == 3 else {
            throw SuperGemError("Extra epochs must not overwrite the dataset defaults")
        }
        let chat = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 1, startPair: 5), catalog: state.catalog)
        try state.importPhone(PhoneImport(chat, library: library), name: "Second", target: nil, include: true)
        let added = state.index.current
        state.openTraining(from: version)
        guard !state.trainingMix.replayOnly, state.trainingMix.fresh == 1, state.trainingMix.repeats == 1,
              state.trainingBlocker(state.trainingMix) == nil, state.trainingDatasets.map(\.id) == [added.id, original.id] else {
            throw SuperGemError("An included phone import was missed after manually choosing sets")
        }
        state.continuationMode = .extraEpochs
        guard state.trainingMix.train == [initial], state.effectiveTrainingSettings.epochs == 2 else {
            throw SuperGemError("Explicit extra epochs included a new chat")
        }
        state.continuationMode = .newDialogs
        state.markForTraining([added], included: false)
        guard !state.trainingMix.ready, case .addCurrent = state.trainingBlocker(state.trainingMix)?.action else {
            throw SuperGemError("Missing explanation for a deselected set")
        }
        state.openTraining()
        guard state.trainingMix.ready else { throw SuperGemError("Training from an open set lost that set") }
        state.include(state.rows, value: false)
        state.continuationMode = .newDialogs
        guard !state.trainingMix.ready, case .review(added.id, .skipped) = state.trainingBlocker(state.trainingMix)?.action else {
            throw SuperGemError("Excluded examples must remain excluded")
        }
        state.markForTraining([added], included: false)
        state.include(state.rows, value: true)
        guard state.trainingMix.fresh == 1 else { throw SuperGemError("Explicit record selection did not restore its set") }
        state.train.epochs = 0
        guard state.trainingBlocker(state.trainingMix) != nil else { throw SuperGemError("Invalid epoch count allowed") }
        state.train.epochs = 2
        state.continuationMode = .extraEpochs
        let next = AdapterVersion(id: UUID(), name: "child", created: Date(), dataset: original.id,
            datasetName: original.name, model: model, settings: state.effectiveTrainingSettings,
            count: 1, result: version.result, validationCount: 0,
            recipe: .init(sources: [.init(id: original.id, name: original.name)],
                parent: .init(id: version.id, name: version.name), replayPercent: 100,
                replayCount: 1, replaySources: [original.name]))
        try Data([2]).write(to: library.adapter(next.id))
        try state.publish(next, history: state.trainingMix.history)
        guard state.startingVersionID == next.id, state.trainingMix.replayOnly, state.extraEpochs == 1,
              state.trainingBlocker(state.trainingMix) == nil else {
            throw SuperGemError("A second extension would have restarted from the parent")
        }
        try FileManager.default.removeItem(at: library.adapter(next.id))
        guard state.trainingBlocker(state.trainingMix) != nil else { throw SuperGemError("Missing adapter allowed") }
        state.startFrom(nil)
        state.trainingMarks = [:]
        for pair in 6...7 {
            let phone = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 1, startPair: pair), catalog: state.catalog)
            try state.importPhone(PhoneImport(phone, library: library), name: "Set \(pair)", target: nil, include: true)
        }
        guard state.trainingDatasets.map(\.name) == ["Set 7", "Set 6"] else {
            throw SuperGemError("A later phone import dropped a previously included set")
        }
        let unchecked = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 1, startPair: 8), catalog: state.catalog)
        try state.importPhone(PhoneImport(unchecked, library: library), name: "Review", target: nil, include: false)
        guard !state.rows.contains(where: \.suitable), state.trainingDatasets.map(\.name) == ["Set 7", "Set 6"] else {
            throw SuperGemError("An unchecked import changed the training selection")
        }
        let review = state.index.active
        state.selectSet(original.id)
        state.datasetQuery = original.name
        state.page = .training
        state.showRecords(in: review, filter: .skipped)
        guard state.page == .records, state.index.active == review,
              state.datasets.contains(where: { $0.id == review }), state.displayed.count == 1 else {
            throw SuperGemError("Dataset search hid the requested review")
        }
        let exact = StudioRecord(messages: [.init(role: .assistant, calls: [.init(name: "fact_search")])])
        let other = StudioRecord(messages: [
            .init(role: .user, text: "fact_search"),
            .init(role: .assistant, calls: [.init(name: "fact_search_all", arguments: #"{"query":"fact_search"}"#)])
        ])
        try state.add([exact, other])
        state.datasetQuery = original.name
        state.search = "old query"
        state.page = .tools
        state.showRecords(in: review, filter: .tool("fact_search"))
        guard state.page == .records, state.datasetQuery.isEmpty, state.search.isEmpty,
              state.displayed.map(\.id) == [exact.id] else {
            throw SuperGemError("Tool examples must match the exact call name only")
        }
        state.filter = .calls
        state.search = "fact_search"
        guard state.displayed.map(\.id) == [exact.id, other.id] else {
            throw SuperGemError("Ordinary text search must still match partial names and messages")
        }
        print("PASS Studio training controls, manual selection, iPhone import and explicit replay.")
    }
}
