import Foundation

enum TrainingMixTests {
    static func run() throws {
        try selection()
        try phoneCopy()
        try replay()
        try replayLegacySplit()
        try persistence()
        print("PASS multi-set training, replay and inherited quality history.")
    }

    private static func phoneCopy() throws {
        let chat = UUID()
        var original = row(["x01"])
        original.phone = .init(chatID: chat)
        var sibling = row(["x02"])
        sibling.phone = .init(chatID: chat)
        let copies = try TrainingSource(Dataset(name: "s01"), rows: [original.copy(), original])
        let later = try TrainingSource(Dataset(name: "s02"), rows: [sibling])
        let mix = TrainingMix.assemble(sources: [copies, later], parent: nil, previous: .init(),
                                       replayPercent: 0, validationPercent: 50)
        try expect(mix.duplicates == 1 && mix.train.count == 2 && mix.test.isEmpty,
                   "deduplication keeps phone chat grouping even if the first copy has no phone origin")
        let previous = TrainingMix.assemble(sources: [copies], parent: nil, previous: .init(),
                                            replayPercent: 0, validationPercent: 0)
        let independent = try TrainingSource(Dataset(name: "s03"), rows: [row(["x03"])])
        let continued = TrainingMix.assemble(sources: [later, independent], parent: UUID(), previous: previous.history,
                                             replayPercent: 0, validationPercent: 50)
        try expect(continued.train == [sibling] && continued.test == independent.dialogs,
                   "history keeps the phone grouping of a deduplicated training record")

        var saved = TrainingHistory()
        saved.record([], test: [original], hashes: [original.id: try TrainingHistory.fingerprint(original)])
        let held = TrainingMix.assemble(sources: [later, independent], parent: UUID(), previous: saved,
                                       replayPercent: 0, validationPercent: 20)
        try expect(held.train == independent.dialogs && held.test == [sibling],
                   "extending a held-out phone chat keeps it out of the training set")
        let oldData = Data(#"{"trained":[],"trainedKeys":[],"heldOut":[]}"#.utf8)
        let legacy = try JSONDecoder().decode(TrainingHistory.self, from: oldData)
        try expect(legacy.heldOutChats == nil, "old histories do not require a chat index")
    }

    private static func selection() throws {
        let tool = StudioTool(name: "f01", summary: "", parameters: #"{"type":"object"}"#)
        let call = StudioRecord(messages: [
            .init(role: .user, text: "x01"),
            .init(role: .assistant, calls: [.init(id: "c1", name: tool.name)]),
            .init(role: .tool, text: "1", resultFor: "c1"),
            .init(role: .assistant, text: "2")
        ], tools: [tool])
        var duplicate = call.copy()
        duplicate.messages[1].calls[0].id = "c2"
        duplicate.messages[2].resultFor = "c2"
        var head = row(["x02"])
        head.attempt = ChatAttempt(model: "m01", review: .approved)
        var crossSet = row(["x03"])
        crossSet.attempt = ChatAttempt(model: "m01", previousID: head.id, review: .approved)
        var excluded = row(["x04"])
        excluded.included = false
        var draft = row(["x05"])
        draft.issue = "e01"
        let independent = row(["x06"])
        let a = try TrainingSource(Dataset(name: "s01"), rows: [call, head, excluded])
        let b = try TrainingSource(Dataset(name: "s02"), rows: [duplicate, crossSet, draft, independent])
        let mix = TrainingMix.assemble(sources: [a, b], parent: nil, previous: .init(),
                                       replayPercent: 0, validationPercent: 0)
        try expect(a.records == 3 && a.selected == 2 && b.records == 4 && b.selected == 2 && b.issues == 2,
                   "source selection counts excluded, damaged and disconnected records")
        try expect(mix.ready && mix.duplicates == 1 && mix.fresh == 3 &&
                   Set(mix.train.map(\.id)) == Set([call.id, head.id, independent.id]),
                   "mix joins selected sets without joining conversations across them or duplicating calls")
        let empty = TrainingMix.assemble(sources: [], parent: nil, previous: .init(),
                                         replayPercent: 0, validationPercent: 0)
        try expect(!empty.ready && empty.train.isEmpty && empty.test.isEmpty, "an empty selection cannot train")
    }

    private static func replay() throws {
        let a = Dataset(name: "s01")
        let b = Dataset(name: "s02")
        let old = (1...4).map { row(["x0\($0)"]) }
        let past = try TrainingSource(a, rows: old)
        let base = TrainingMix.assemble(sources: [past], parent: nil, previous: .init(),
                                        replayPercent: 0, validationPercent: 25)
        try expect(base.ready && base.fresh == 3 && base.test.count == 1, "initial training keeps a quarter for quality")
        let holdout = base.test[0]
        let heldHash = try TrainingHistory.fingerprint(holdout)
        let new = try TrainingSource(b, rows: (5...7).map { row(["x0\($0)"]) })
        let parent = UUID()
        let oldOnly = TrainingMix.assemble(sources: [past], parent: parent, previous: base.history,
                                           replayPercent: 25, validationPercent: 25)
        try expect(!oldOnly.ready && oldOnly.available == 3, "no implicit training on old dialogs")
        let repeatOnly = TrainingMix.assemble(sources: [past], parent: parent, previous: base.history,
                                              replayPercent: 25, validationPercent: 25, mode: .extraEpochs)
        try expect(repeatOnly.replayOnly && repeatOnly.train == base.train && repeatOnly.test == base.test &&
                   repeatOnly.fresh == 0 && repeatOnly.repeats == 3 && repeatOnly.history == base.history,
                   "explicit extra pass preserves original validation and has no duplicates")
        for (percentage, count) in [(0, 0), (25, 1), (50, 3)] {
            let next = TrainingMix.assemble(sources: [past, new], parent: parent, previous: base.history,
                                            replayPercent: percentage, validationPercent: 25)
            let preview = TrainingMix.assemble(sources: [new, past], parent: parent, previous: base.history,
                                               replayPercent: percentage, validationPercent: 25)
            try expect(next.ready && next.available == 3 && next.fresh == 3 && next.repeats == count &&
                       next.train.count == 3 + count && next.replaySources == (count == 0 ? [] : [a.name]),
                       "replay percentage is based on the final training size")
            try expect(next.test.map(\.id) == [holdout.id] && next.history.heldOut == [heldHash] &&
                       !next.history.trained.contains(heldHash) &&
                       Set(next.train.flatMap(QualitySplit.keys)).isDisjoint(with: next.test.flatMap(QualitySplit.keys)),
                       "replay keeps prior holdout separate from training")
            try expect(Set(next.train.map(\.id)) == Set(preview.train.map(\.id)), "replay is deterministic for the same parent")
            let extra = TrainingMix.assemble(sources: [past, new], parent: UUID(), previous: next.history,
                                             replayPercent: 25, validationPercent: 25, mode: .automatic)
            try expect(extra.replayOnly && extra.ready && extra.test == next.test &&
                       Set(extra.train.map(\.id)) == Set(next.train.map(\.id)),
                       "extra epochs preserve the exact previous sample across mixed runs")
            let noValidation = TrainingMix.assemble(sources: [past, new], parent: UUID(), previous: next.history,
                                                    replayPercent: 50, validationPercent: 0, mode: .extraEpochs)
            try expect(noValidation.test.isEmpty && noValidation.train == extra.train,
                       "turning off evaluation during extra epochs does not add held-out examples")
        }

        var skipped = base.train[1]
        skipped.included = false
        let partial = try TrainingSource(a, rows: [base.train[0], skipped])
        let missing = TrainingMix.assemble(sources: [partial, new], parent: parent, previous: base.history,
                                           replayPercent: 50, validationPercent: 25)
        try expect(missing.available == 1 && missing.repeats == 1 && missing.train.contains(base.train[0]) &&
                   !missing.train.contains(where: { $0.id == skipped.id || $0.id == base.train[2].id }) &&
                   missing.history.heldOut.contains(heldHash),
                   "replay cannot recover removed or excluded examples from the history ledger")

        var edited = base.train[0]
        edited.messages[0].text = " " + edited.messages[0].text.uppercased() + "\n"
        edited.messages[1].text = "2"
        let review = try TrainingSource(b, rows: [edited, holdout, new.dialogs[0]])
        let child = TrainingMix.assemble(sources: [review], parent: parent, previous: base.history,
                                         replayPercent: 50, validationPercent: 50)
        let editedHash = try TrainingHistory.fingerprint(edited)
        try expect(child.ready && child.available == 0 && child.train.contains(edited) &&
                   child.history.trained.contains(editedHash) && child.test.contains(holdout),
                   "an edited answer is fresh and its normalized prompt keeps it out of quality")
        let grandchild = TrainingMix.assemble(sources: [partial, review, new], parent: UUID(), previous: child.history,
                                              replayPercent: 50, validationPercent: 25)
        try expect(grandchild.ready && grandchild.available == 2 && grandchild.history.heldOut.contains(heldHash) &&
                   base.history.trained.isSubset(of: grandchild.history.trained),
                   "the grandchild can replay the grandparent and parent while retaining holdout")

        let disabled = TrainingMix.assemble(sources: [past, new], parent: parent, previous: base.history,
                                            replayPercent: 0, validationPercent: 0)
        try expect(disabled.test.isEmpty && disabled.train.contains(holdout) &&
                   !disabled.history.heldOut.contains(heldHash) && disabled.history.trained.contains(heldHash),
                   "disabling validation trains the old holdout and marks it as used")
        let afterDisabled = TrainingMix.assemble(sources: [past, new], parent: UUID(), previous: disabled.history,
                                                 replayPercent: 0, validationPercent: 50)
        try expect(!afterDisabled.test.contains(holdout), "a trained holdout never returns to quality")

        let linked = row([base.train[0].messages[0].text, holdout.messages[0].text])
        let conflict = try TrainingSource(b, rows: [linked, holdout])
        let blocked = TrainingMix.assemble(sources: [conflict, new], parent: parent, previous: base.history,
                                           replayPercent: 0, validationPercent: 25)
        try expect(!blocked.ready && blocked.error != nil,
                   "a new multi-turn dialog cannot join training with a previously held-out probe")
    }

    private static func replayLegacySplit() throws {
        let trained = row(["Где ёлка?"])
        let equivalent = row(["где елка."])
        let independent = row(["Что принести?"])
        let source = try TrainingSource(Dataset(name: "s01"), rows: [trained, equivalent, independent])
        let legacy = try TrainingHistory(
            trained: [TrainingHistory.fingerprint(trained)],
            trainedKeys: [TrainingHistory.digest("prompt:где ёлка?")],
            heldOut: [TrainingHistory.fingerprint(equivalent), TrainingHistory.fingerprint(independent)]
        )
        let extra = TrainingMix.assemble(sources: [source], parent: UUID(), previous: legacy,
                                         replayPercent: 0, validationPercent: 50, mode: .extraEpochs)
        try expect(extra.ready && extra.train == [trained] && extra.test == [independent],
                   "extra epochs omit a legacy probe matching a prior training prompt")
    }

    private static func persistence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dataset = Dataset(name: "s01")
        let rows = [row(["x01"]), row(["x02"]), row(["x03"])]
        let modelURL = root.appendingPathComponent("m01.gguf")
        let encodedURL = try JSONSerialization.jsonObject(with: JSONEncoder().encode(modelURL), options: .fragmentsAllowed)
        let modelData = try JSONSerialization.data(withJSONObject: [
            "url": encodedURL, "name": "m01", "architecture": "lfm2", "bytes": 0
        ])
        let model = try JSONDecoder().decode(ModelReference.self, from: modelData)
        let summary = TrainingSummary(sha256: "", tokens: 0, steps: 0, before: 0, after: 0, perEpoch: [])
        let legacy = AdapterVersion(id: UUID(), name: "a01", created: Date(), dataset: dataset.id,
                                    datasetName: dataset.name, model: model, settings: .init(), count: 2, result: summary)
        let parent = AdapterVersion(id: UUID(), name: "a02", created: Date(), dataset: dataset.id,
                                    datasetName: dataset.name, model: model, settings: .init(), count: 1,
                                    result: summary, validationCount: 1)
        let recipe = TrainingRecipe(sources: [.init(id: dataset.id, name: dataset.name)],
                                    parent: .init(id: parent.id, name: parent.name),
                                    replayPercent: 0, replayCount: 0, replaySources: [])
        let child = AdapterVersion(id: UUID(), name: "a03", created: Date(), dataset: dataset.id,
                                   datasetName: dataset.name, model: model, settings: .init(), count: 1,
                                   result: summary, validationCount: 1, recipe: recipe)
        var index = LibraryIndex()
        index.active = dataset.id
        index.datasets = [dataset]
        let mix: TrainingMix
        do {
            let library = try StudioLibrary(root: root)
            index.versions = [legacy]
            try library.save(index)
            try library.save(Array(rows.prefix(2)), in: dataset.id)
            try expect(try library.history(legacy.id) == nil, "legacy adapters have no recorded history")
            let source = try TrainingSource(try library.index().current, rows: library.rows(dataset.id))
            let first = TrainingMix.assemble(sources: [source], parent: legacy.id, previous: .init(),
                                             replayPercent: 0, validationPercent: 50)
            index.versions.append(parent)
            try library.saveVersion(parent.id, history: first.history, updating: index)
            try library.save([rows[2]], in: dataset.id)
            let current = try TrainingSource(dataset, rows: library.rows(dataset.id))
            let inherited = try library.history(parent.id) ?? .init()
            mix = TrainingMix.assemble(sources: [current], parent: parent.id, previous: inherited,
                                       replayPercent: 0, validationPercent: 25)
            index.versions.append(child)
            try library.saveVersion(child.id, history: mix.history, updating: index)
        }
        let reopened = try StudioLibrary(root: root)
        index = try reopened.index()
        try expect(index.versions.first?.recipe == nil && index.versions.first?.settings.validationPercent == 0 &&
                   index.versions.last?.recipe == recipe, "legacy settings and the new recipe survive reopening")
        try expect(mix.history.trained.count == 2 && mix.history.heldOut.count == 1,
                   "the persisted ledger includes the parent's training and holdout")
        try expect(try reopened.history(child.id) == mix.history, "training history survives reopening")
        index.versions.removeAll { $0.id == parent.id }
        index.datasets[0].name = "s02"
        try reopened.saveVersion(parent.id, history: nil, updating: index)
        let saved = try reopened.index()
        try expect(saved.versions.last == child && saved.versions.last?.recipe?.sources[0].name == "s01",
                   "a recipe retains source and parent names after changes")
        try expect(try reopened.history(parent.id) == nil, "removing a version removes its own ledger")
        try expect(try reopened.history(child.id) == mix.history, "removing a parent keeps the child's ledger")
    }

    private static func row(_ prompts: [String]) -> StudioRecord {
        StudioRecord(messages: prompts.flatMap { [.init(role: .user, text: $0), .init(role: .assistant, text: "1")] })
    }

    private static func expect(_ condition: Bool, _ detail: String) throws {
        guard condition else { throw SuperGemError("Training mix failed: " + detail) }
    }
}
