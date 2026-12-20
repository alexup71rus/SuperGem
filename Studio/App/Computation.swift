import Foundation
import Observation

@MainActor @Observable final class Computation {
    enum Phase: String { case learning = "Обучение", testing = "Сравнение", evaluating = "Проверка" }
    private(set) var phase: Phase?
    private(set) var cancelling = false
    private(set) var status = ""
    private(set) var progress: Double = 0
    private(set) var step = 0
    private(set) var losses: [Float] = []
    private(set) var baseline = ""
    private(set) var adapted = ""
    private(set) var responseErrors = [Bool: String]()
    private(set) var completion: UUID?
    private(set) var lastPhase: Phase?
    var busy: Bool { phase != nil }
    @ObservationIgnored private var active: WorkerConnection?
    @ObservationIgnored private var trained: TrainingSummary?
    @ObservationIgnored private var evaluated: QualityReport?
    @ObservationIgnored private var second = false

    func reset() {
        guard !busy else { return }
        status = ""
        progress = 0
        cancelling = false
        step = 0
        losses = []
        completion = nil
        trained = nil
        evaluated = nil
        baseline = ""
        adapted = ""
        responseErrors = [:]
        second = false
        lastPhase = nil
    }

    private func start(_ job: StudioJob, as mode: Phase, state: StudioState, directory: URL? = nil,
                       onTrained: ((TrainingSummary) throws -> Void)? = nil) throws {
        guard active == nil else { return }
        if mode != .evaluating {
            reset()
            lastPhase = mode
        }
        phase = mode
        progress = 0
        status = mode == .evaluating ? "Подготовка проверки…" : "Подготовка…"
        let worker = WorkerConnection()
        active = worker
        do {
            try worker.start(job) { [weak self, weak state] event in
                guard let self, let state else { return }
                switch event {
                case let .progress(message, fraction):
                    self.status = message
                    self.progress = fraction
                    self.second = mode == .testing && fraction >= 0.5
                case .token(let text):
                    if self.second { self.adapted += text } else { self.baseline += text }
                case let .loss(_, step, value):
                    self.step = step
                    self.losses.append(value)
                    if self.losses.count > 256 { self.losses.removeFirst(64) }
                case .trained(let report): self.trained = report
                case .evaluated(let report): self.evaluated = report
                case let .comparison(adapted, text):
                    if adapted { self.adapted = text } else { self.baseline = text }
                case let .rejected(adapted, reason):
                    self.responseErrors[adapted] = reason
                case .done, .failed:
                    let stopped = self.cancelling
                    // A successful training callback can immediately start a new worker.
                    // Retire the old worker first, keeping its file until publication finishes.
                    self.finish()
                    defer { if let directory { try? FileManager.default.removeItem(at: directory) } }
                    if mode == .evaluating {
                        var issue: String?
                        if stopped { issue = "Проверка остановлена." }
                        else if case let .failed(message) = event { issue = message }
                        else if self.evaluated == nil { issue = "Движок не вернул отчёт." }
                        self.saveEvaluation(state, issue: issue)
                    } else if stopped {
                        self.status = "Остановлено"
                    } else if case let .failed(message) = event {
                        self.status = "Операция прервана"
                        state.failure = message
                    } else {
                        do {
                            self.progress = 1
                            if mode == .learning {
                                guard let summary = self.trained, let onTrained else { throw SuperGemError("Движок не вернул данные обучения.") }
                                self.status = "Адаптер сохранён"
                                try onTrained(summary)
                            } else { self.status = "Сравнение готово" }
                        } catch {
                            self.status = "Ошибка сохранения"
                            state.failure = error.localizedDescription
                        }
                    }
                }
            }
        } catch {
            if let directory { try? FileManager.default.removeItem(at: directory) }
            finish()
            throw error
        }
    }

    private func saveEvaluation(_ state: StudioState, issue: String?) {
        guard let completion, let i = state.index.versions.firstIndex(where: { $0.id == completion }) else { return }
        do {
            try state.update {
                $0.versions[i].quality = issue == nil ? evaluated : nil
                $0.versions[i].qualityIssue = issue
            }
            status = issue == nil ? "Адаптер сохранён, проверка завершена" : "Адаптер сохранён без отчёта"
            if issue == nil { progress = 1 }
        } catch {
            status = "Адаптер сохранён, не удалось записать отчёт"
            state.failure = error.localizedDescription
        }
    }

    func learn(_ state: StudioState) {
        guard !busy else { return }
        state.attempt {
            let mix = state.trainingMix
            if let blocker = state.trainingBlocker(mix) { throw SuperGemError(blocker.message) }
            guard let model = state.trainingModel, let dataset = mix.sources.first?.dataset else {
                throw SuperGemError("Проверьте модель и выбранные наборы.")
            }
            let store = try state.database()
            let parent = state.startingVersion
            let startingURL = parent.map { store.adapter($0.id) }
            let data = mix.train, heldOut = mix.test
            let recipe = TrainingRecipe(
                sources: mix.sources.map { .init(id: $0.dataset.id, name: $0.dataset.name) },
                parent: parent.map { .init(id: $0.id, name: $0.name) },
                replayPercent: parent == nil ? 0 : (mix.replayOnly ? 100 : state.replayPercent), replayCount: mix.repeats,
                replaySources: mix.replaySources
            )
            try state.saveSettings()
            let name = state.adapterTitle.clean.isEmpty ? state.titleSuggestion : state.adapterTitle.clean
            let settings = state.effectiveTrainingSettings
            let count = data.count
            let history = mix.history
            let id = UUID()
            let output = store.adapter(id)
            let temp = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                   appropriateFor: store.root, create: true)
            let staging = temp.appendingPathComponent(id.uuidString + ".gguf")
            let job = TrainingJob(settings: settings, records: data, target: staging, name: name,
                                  startingAdapter: startingURL, startingDigest: parent?.result.adapterDigest,
                                  validation: heldOut.isEmpty ? nil : heldOut)
            try start(.train(model.url, job), as: .learning, state: state, directory: temp) { [weak self, weak state] stats in
                guard let self, let state else { throw CancellationError() }
                let version = AdapterVersion(id: id, name: name, created: Date(), dataset: dataset.id, datasetName: dataset.name,
                                             model: model, settings: settings, count: count, result: stats,
                                             validationCount: heldOut.count,
                                             qualityIssue: heldOut.isEmpty ? nil : "Проверка не была завершена.", recipe: recipe)
                try FileManager.default.moveItem(at: staging, to: output)
                do { try state.publish(version, history: history) }
                catch { try? FileManager.default.removeItem(at: output); throw error }
                self.completion = id
                state.selectedVersion = id
                state.adapterTitle = ""
                if state.page != .training { state.inform("Обучение завершено. Адаптер сохранён.") }
                if !heldOut.isEmpty {
                    do {
                        try self.start(.evaluate(model: model.url, adapter: output, records: heldOut), as: .evaluating, state: state)
                    } catch { self.saveEvaluation(state, issue: error.localizedDescription) }
                }
            }
        }
    }

    func compare(_ state: StudioState, model: URL, trial: Trial) {
        guard !busy else { return }
        state.attempt {
            guard FileManager.default.isReadableFile(atPath: model.path),
                  FileManager.default.isReadableFile(atPath: trial.adapter.path) else {
                throw SuperGemError("Нет доступа к весам модели или адаптеру.")
            }
            try start(.compare(model, trial), as: .testing, state: state)
        }
    }

    func stop() {
        guard let active else { return }
        cancelling = true
        active.stop()
    }

    private func finish() {
        active = nil
        phase = nil
        cancelling = false
    }
}
