#if STUDIO_PREVIEW
import SwiftUI

/// Test-only build. Exercise a real window and worker with a private, temporary library.
@MainActor enum PreviewRun {
    static let location = FileManager.default.temporaryDirectory.appendingPathComponent("studio-check-" + UUID().uuidString)
    private static var started = false
    private static let env = ProcessInfo.processInfo.environment

    static func launch(_ state: StudioState) async {
        guard !started else { return }
        started = true
        setlinebuf(stdout)
        defer { try? FileManager.default.removeItem(at: location) }
        do {
            try await Task.sleep(for: .milliseconds(700))
            guard let window = NSApp.windows.first(where: { $0.title == "SuperGem Studio" }) ?? NSApp.mainWindow else {
                throw SuperGemError("No window")
            }
            if let dark = env["STUDIO_DARK"] { NSApp.appearance = NSAppearance(named: dark == "1" ? .darkAqua : .aqua) }
            let small = env["STUDIO_SMALL"] == "1"
            window.setContentSize(small ? CGSize(width: 1020, height: 640) : CGSize(width: 1160, height: 750))
            window.center()
            guard let path = env["STUDIO_LFM"] else { throw SuperGemError("Set STUDIO_LFM to a full local LFM file") }
            state.addModels([URL(fileURLWithPath: path)])
            await pause()
            if env["STUDIO_STRUCTURE_ONLY"] == "1" {
                state.openTraining()
                state.train.blocks = 4
                for name in ["attn_q", "attn_v"] { state.setTrainingProjection(name, enabled: true) }
                await pause()
                let settings = state.effectiveTrainingSettings
                guard settings.projections == ["ffn_down", "attn_q", "attn_v"],
                      let options = state.trainingModel?.trainingOptions else { throw SuperGemError("Missing decoder options") }
                try options.validate(blocks: settings.blocks, projections: settings.projections, rank: settings.rank)
                try snapshot("structure", window)
                print("PASS structure preview")
                try? FileManager.default.removeItem(at: location)
                exit(0)
            }
            try snapshot("welcome", window)
            let original = state.index.active
            let settings = state.train
            state.train.epochs = 7
            try state.nameSet(UUID().uuidString, create: true)
            guard state.train == TrainingSettings() else { throw SuperGemError("Settings leaked between sets") }
            state.selectSet(original)
            guard state.train.epochs == 7 else { throw SuperGemError("Did not save settings before switching") }
            state.train = settings
            try state.saveSettings()
            if env["STUDIO_LIMIT"] == nil {
                UserDefaults.standard.set(false, forKey: "templateForModel")
                state.sheet = .template(nil)
                try await sheet("template", window: window, state: state)
                UserDefaults.standard.set(true, forKey: "templateForModel")
                state.sheet = .template(nil)
                try await sheet("model-template", window: window, state: state)
                UserDefaults.standard.removeObject(forKey: "templateForModel")
                state.sheet = .input(nil, [])
                try await sheet("import", window: window, state: state)
                state.page = .tools
                state.toolName = "reminder_add"
                await pause()
                try snapshot("tools", window)
                state.sheet = .tool(nil)
                try await sheet("tool", window: window, state: state)
            }
            let uuid = UUID().uuidString
            let tool = StudioTool(name: "fn", summary: "", parameters: #"{"type":"object","properties":{"n":{"type":"integer"}},"required":["n"],"additionalProperties":false}"#)
            try state.saveTool(tool)
            try await phoneFlow(state, window: window)
            state.selectSet(original)
            if env["STUDIO_PHONE_ONLY"] != nil {
                state.page = .models
                await pause()
                try snapshot("models", window)
                print("PASS phone and catalog")
                try? FileManager.default.removeItem(at: location)
                exit(0)
            }
            let source = "Запрос: \(uuid)\nФункция: fn\nАргументы: {\"n\":2}\nРезультат: 3\nОтвет: \(uuid)"
            var records = StudioExchange.imported(source, catalog: state.catalog)
            guard records.count == 1, records[0].suitable, records[0].callCount == 1 else { throw SuperGemError("Invalid imported example") }
            records += StudioExchange.imported(source.replacingOccurrences(of: uuid, with: UUID().uuidString), catalog: state.catalog)
            records.append(.scenario(tool, full: true))
            try state.add(records)
            records[0].messages[0].text = UUID().uuidString
            try state.save(records[0])
            await pause()
            try snapshot("records", window)
            if env["STUDIO_LIMIT"] == nil {
                state.sheet = .edit(records[0])
                try await sheet("editor", window: window, state: state)
            }
            state.page = .models
            await pause()
            try snapshot("models", window)
            state.openTraining()
            await pause()
            state.train.validationPercent = 0
            guard state.partition.train.count == 2, state.partition.test.isEmpty else { throw SuperGemError("Could not disable evaluation") }
            state.train.validationPercent = settings.validationPercent
            guard state.partition.train.count == 1, state.partition.test.count == 1 else { throw SuperGemError("Unexpected partition") }
            guard state.effectiveTrainingSettings.blocks == 1 else { throw SuperGemError("New training must start with one block") }
            try snapshot("training", window)
            let runner = state.run
            runner.learn(state)
            try await Task.sleep(for: .milliseconds(80))
            runner.stop()
            try await wait(state)
            guard state.index.versions.isEmpty, runner.status == "Остановлено" else { throw SuperGemError("Cancellation failed") }
            if env["STUDIO_LIMIT"] == nil {
                runner.learn(state)
                for _ in 0..<1200 where runner.phase == .learning { try await Task.sleep(for: .milliseconds(50)) }
                guard runner.phase == .evaluating else { throw SuperGemError(state.failure ?? "No evaluation worker") }
                runner.stop()
                try await wait(state)
                let stopped = StudioState(root: location)
                guard let saved = stopped.version, saved.settings.blocks == 1, saved.validationCount == 1,
                      saved.quality == nil, saved.qualityIssue == "Проверка остановлена.",
                      try !StudioAdapter.read(from: stopped.database().adapter(saved.id)).isEmpty else {
                    throw SuperGemError("Cancelled evaluation lost the adapter or recorded a partial score")
                }
                state.train.blocks = 2
            }
            runner.learn(state)
            try await wait(state)
            guard let item = state.version, item.count == 1, item.result.tokens > 0,
                  item.settings.blocks == (env["STUDIO_LIMIT"] == nil ? 2 : 1),
                  item.validationCount == 1, item.quality?.records == 1,
                  item.quality?.assistantTurns == 2, item.quality?.toolTurns == 1, item.qualityIssue == nil else {
                throw SuperGemError(state.version?.qualityIssue ?? "No trained version or evaluation")
            }
            await pause()
            try snapshot("trained", window)
            let reopened = StudioState(root: location)
            guard reopened.ready == records.filter(\.suitable), reopened.index.versions == state.index.versions,
                  reopened.index.customTools.contains(tool) else {
                throw SuperGemError("Edits or adapter did not survive relaunch")
            }
            let url = try reopened.database().adapter(item.id)
            let actual = try StudioAdapter.read(from: url)
            let base = try StudioAdapter.inspectBase(at: item.model.url, checksum: item.result.sha256)
            _ = try StudioAdapter.validate(actual, against: base)
            state.page = .adapters
            state.probe.text = uuid
            await pause()
            try snapshot("quality", window)
            let trial = Trial(messages: [.init(role: .user, text: uuid)], tools: [], adapter: url, scale: 1)
            runner.compare(state, model: item.model.url, trial: trial)
            try await wait(state)
            guard !runner.baseline.isEmpty, !runner.adapted.isEmpty else { throw SuperGemError("Missing answers") }
            await pause()
            try snapshot("adapters", window)
            print("PASS window · import, edit, cancel, train, evaluate, reopen, validate, compare")
            try? FileManager.default.removeItem(at: location)
            exit(0)
        } catch {
            print("FAIL", error.localizedDescription)
            state.run.stop()
            try? FileManager.default.removeItem(at: location)
            exit(1)
        }
    }

    private static func phoneFlow(_ state: StudioState, window: NSWindow) async throws {
        let first = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 1), catalog: state.catalog)
        let preview = try PhoneImport(first, library: state.database())
        let name = "iPhone · 42"
        try state.importPhone(preview, name: name, target: nil, include: false)
        guard var changed = state.rows.first, state.ready.isEmpty, changed.phone != nil else {
            throw SuperGemError("Imported without review")
        }
        state.sheet = .edit(changed, focus: changed.messages[0].id)
        try await sheet("phone-editor", window: window, state: state)
        changed.messages[0].text = "043"
        changed.messages[changed.messages.count - 1].text = "42"
        try state.save(changed)
        state.include([state.rows[0]], value: true)
        let all = try PhoneChat.decode(PhoneChatTests.snapshot(), catalog: state.catalog)
        let more = try PhoneImport(all, library: state.database())
        guard more.existingDataset == state.index.active, more.additions.count == 1 else {
            throw SuperGemError("Continuation not recognized")
        }
        try state.importPhone(more, name: "", target: nil, include: false)
        let duplicate = try PhoneImport(all, library: state.database())
        try state.importPhone(duplicate, name: "", target: nil, include: true)
        state.datasetQuery = "iphone"
        let restored = StudioState(root: location)
        guard restored.rows.count == 2, restored.rows == state.rows, restored.rows[0].messages == changed.messages,
              restored.rows[0].phone?.originalMessages == first[0].messages, restored.rows[0].suitable,
              !restored.rows[1].included, restored.ready.count == 1,
              restored.index.current.name == name, state.datasets.map(\.name) == [name] else {
            throw SuperGemError("Import lost edits or selection")
        }
        state.include([state.rows[1]], value: true)
        var expected = changed.messages + all[1].messages
        for i in changed.messages.indices where expected[i].role == .assistant {
            expected[i].availableTools = ["fact_search"]
        }
        expected[expected.count - 1].availableTools = []
        guard state.ready.count == 1, state.ready[0].messages == expected else {
            throw SuperGemError("Lost first question or tool results")
        }
        let fresh = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 1, startPair: 5), catalog: state.catalog)
        let another = try PhoneImport(fresh, library: state.database())
        guard another.existingDataset == nil else { throw SuperGemError("New phone chat is a duplicate") }
        try state.importPhone(another, name: "", target: state.index.active, include: true)
        let reopened = StudioState(root: location)
        guard reopened.ready.count == 2, reopened.selection.includedCount == 3,
              reopened.ready[0].messages == expected, reopened.ready[1].messages == fresh[0].messages,
              reopened.partition.train.count == 1, reopened.partition.test.count == 1 else {
            throw SuperGemError("Independent phone chats merged or selected messages lost")
        }
        await pause()
        try snapshot("dataset", window)
        if env["STUDIO_LIMIT"] == nil {
            state.openTraining()
            state.train.epochs = 1
            state.train.validationPercent = 0
            guard state.partition.train.count == 2 else { throw SuperGemError("Missing selected chat") }
            state.run.learn(state)
            try await wait(state)
            guard let item = state.version, item.count == 2, item.dataset == state.index.active else {
                throw SuperGemError("No training on both selected dialogs")
            }
            try await continuedTraining(state, from: item, window: window)
            try state.update { $0.versions.removeAll { $0.id == item.id } }
            try FileManager.default.removeItem(at: state.database().adapter(item.id))
        }
        try state.removeCurrentSet()
        guard !StudioState(root: location).index.datasets.contains(where: { $0.name == name }) else {
            throw SuperGemError("Deleted dataset survived relaunch")
        }
        print("PASS two phone chats, continuation, duplicate, edited request and reply, selection, restart, search and deletion")
    }

    private static func continuedTraining(_ state: StudioState, from parent: AdapterVersion, window: NSWindow) async throws {
        let store = try state.database()
        let original = try Data(contentsOf: store.adapter(parent.id))
        let previous = try store.history(parent.id)
        guard previous?.trained.count == 2 else { throw SuperGemError("Missing initial training history") }
        try state.nameSet("iPhone · 43", create: true)
        for n in 10...12 {
            let rows = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 1, startPair: n), catalog: state.catalog)
            try state.importPhone(PhoneImport(rows, library: store), name: "", target: state.index.active, include: true)
        }
        state.train.validationPercent = 0
        state.train.epochs = 1
        let selected = state.index.active
        let prior = state.index.datasets.filter { $0.id == parent.dataset }
        state.markForTraining(prior, included: true)
        state.selectSet(parent.dataset)
        guard state.trainingMix.train.count == 5 else { throw SuperGemError("Editing a set lost the selection") }
        state.selectSet(selected)
        guard state.trainingMix.train.count == 5 else { throw SuperGemError("Multi-set training dropped a source") }
        state.openTraining()
        state.train.validationPercent = 20
        await pause()
        try snapshot("multi", window)
        state.train.validationPercent = 0
        state.trainingMarks = [:]
        state.openTraining(from: parent)
        state.train.blocks = 1
        state.train.rank = 16
        state.markForTraining([state.index.current], included: false)
        guard state.trainingMix.replayOnly, state.trainingMix.train.count == 2 else {
            throw SuperGemError("The original set should allow additional epochs")
        }
        state.markForTraining([state.index.current], included: true)
        state.markForTraining(prior, included: false)
        guard state.trainingMix.train.count == 3, state.trainingMix.available == 0 else {
            throw SuperGemError("An excluded set was used for replay")
        }
        state.markForTraining(prior, included: true)
        state.selectSet(parent.dataset)
        state.selectSet(selected)
        guard state.startingVersionID == parent.id else { throw SuperGemError("Editing reset the starting adapter") }
        state.openTraining()
        let mix = state.trainingMix
        guard mix.ready, mix.sources.count == 2, mix.fresh == 3, mix.repeats == 1, mix.train.count == 4,
              state.effectiveTrainingSettings.rank == parent.settings.rank,
              state.effectiveTrainingSettings.blocks == parent.settings.blocks else {
            throw SuperGemError("Incorrect resume preview or locked parameters")
        }
        await pause()
        try snapshot("resume", window)
        state.run.learn(state)
        try await wait(state)
        let reopened = StudioState(root: location)
        guard let child = reopened.version, child.id != parent.id, child.count == 4,
              child.recipe?.parent?.id == parent.id, child.recipe?.replayCount == 1,
              child.recipe?.sources.count == 2, child.settings.blocks == parent.settings.blocks,
              try reopened.database().history(child.id) == mix.history,
              try Data(contentsOf: store.adapter(parent.id)) == original,
              try store.history(parent.id) == previous,
              try Data(contentsOf: store.adapter(child.id)) != original else {
            throw SuperGemError("Child publication did not preserve the parent or history")
        }
        reopened.openTraining(from: child)
        guard reopened.trainingMix.replayOnly, reopened.trainingMix.train.count == 4,
              reopened.trainingMix.history.trained.count == 5 else {
            throw SuperGemError("Reopening lost the last training sample or inherited training history")
        }
        state.page = .adapters
        await pause()
        try snapshot("child", window)
        try state.update { $0.versions.removeAll { $0.id == child.id } }
        try FileManager.default.removeItem(at: store.adapter(child.id))
        try state.removeCurrentSet()
        state.selectSet(parent.dataset)
        print("PASS multi-set selection, warm start, replay, locked parameters, original bytes and persisted history")
    }

    private static func pause() async { try? await Task.sleep(for: .milliseconds(440)) }

    private static func snapshot(_ name: String, _ window: NSWindow) throws {
        guard let directory = env["STUDIO_FRAMES"] else { return }
        guard let view = window.contentView else { throw SuperGemError("No content view") }
        let rect = view.bounds
        window.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: rect) else { throw SuperGemError("Cannot capture window") }
        view.cacheDisplay(in: rect, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw SuperGemError("Cannot encode PNG") }
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        print(name, Int(rect.width), Int(rect.height))
    }

    private static func sheet(_ name: String, window: NSWindow, state: StudioState) async throws {
        await pause()
        guard let sheet = window.attachedSheet else { throw SuperGemError("Missing sheet " + name) }
        try snapshot(name, sheet)
        state.sheet = nil
        await pause()
    }

    private static func wait(_ state: StudioState) async throws {
        for _ in 0..<1200 {
            if let problem = state.failure { throw SuperGemError(problem) }
            if !state.run.busy { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw SuperGemError("Worker timeout")
    }
}
#endif
