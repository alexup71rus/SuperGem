import Foundation

/// Keep dialog assembly and hashing off the render path while the progress UI updates.
@MainActor final class TrainingCache {
    struct Key: Equatable {
        let datasets: [Dataset]
        let parent: UUID?
        let replay: Int
        let validation: Int
        let mode: ContinuationMode
    }

    private var sources = [UUID: TrainingSource]()
    private var result: (Key, TrainingMix)?
    private var previous: (UUID, TrainingHistory)?

    func clear() {
        sources.removeAll()
        previous = nil
        result = nil
    }

    func prepare(_ key: Key, store: StudioLibrary, active: UUID, rows: [StudioRecord],
                 version: AdapterVersion?) throws -> TrainingMix {
        if let result, result.0 == key { return result.1 }
        sources = sources.filter { id, _ in key.datasets.contains { $0.id == id } }
        let selected = try key.datasets.map { dataset in
            if let source = sources[dataset.id], source.dataset == dataset { return source }
            let data = try dataset.id == active ? rows : store.rows(dataset.id)
            let source = try TrainingSource(dataset, rows: data)
            sources[dataset.id] = source
            return source
        }
        var history = TrainingHistory()
        if let id = key.parent {
            guard let version, version.id == id else { throw SuperGemError("Выберите исходную LoRA заново.") }
            if version.recipe != nil {
                if let previous, previous.0 == id {
                    history = previous.1
                } else {
                    guard let saved = try store.history(id) else {
                        throw SuperGemError("Нет истории обучения этой версии. Выберите другую LoRA или начните с базовой модели.")
                    }
                    previous = (id, saved)
                    history = saved
                }
            } else if let source = selected.first(where: { $0.dataset.id == version.dataset }) {
                // Pre-0.5 adapters have no fingerprints. A matching count is only
                // an estimate. Never guess which subset was used after additions.
                let split = QualitySplit.partition(source.dialogs, percent: version.settings.validationPercent,
                                                   includeEquivalentPrompts: false)
                guard version.count == split.train.count, (version.validationCount ?? 0) == split.test.count else {
                    throw SuperGemError("Старый набор изменился. Для этой LoRA нет точной истории. Снимите галочку с прежнего набора и выберите новые данные.")
                }
                history.record(split.train, test: split.test, hashes: source.hashes)
            }
        }
        let mix = TrainingMix.assemble(sources: selected, parent: key.parent, previous: history,
                                       replayPercent: key.replay, validationPercent: key.validation,
                                       mode: key.mode)
        result = (key, mix)
        return mix
    }
}

extension StudioState {
    var startingVersion: AdapterVersion? {
        guard let startingVersionID else { return nil }
        return index.versions.first { $0.id == startingVersionID }
    }

    var trainingModel: ModelReference? {
        guard let version = startingVersion else { return index.selectedModel }
        if version.model.available && version.model.canTrain { return version.model }
        return index.models.first {
            ($0.source?.id ?? knownHashes[$0.id]) == version.result.sha256 && $0.available && $0.canTrain
        }
    }

    var effectiveTrainingSettings: TrainingSettings {
        var settings = train
        if let version = startingVersion {
            settings.rank = version.settings.rank
            settings.blocks = version.settings.blocks
            settings.projections = version.settings.resolvedProjections(
                default: trainingModel?.defaultTrainingProjection ?? version.model.defaultTrainingProjection
            )
            if trainingMix.replayOnly { settings.epochs = extraEpochs }
        } else if let model = trainingModel {
            settings.projections = train.resolvedProjections(default: model.defaultTrainingProjection)
        }
        return settings
    }

    func setTrainingProjection(_ projection: String, enabled: Bool) {
        guard !run.busy, startingVersionID == nil, let options = trainingModel?.trainingOptions else { return }
        var selected = train.resolvedProjections(default: options.defaultProjection)
        if enabled {
            guard !selected.contains(projection), options.available(blocks: train.blocks).contains(projection) else { return }
            selected.append(projection)
        } else {
            guard selected.count > 1 else { return }
            selected.removeAll { $0 == projection }
        }
        train.projections = selected
    }

    func startFrom(_ id: UUID?) {
        guard !run.busy, id == nil || index.versions.contains(where: { $0.id == id }) else { return }
        if id != startingVersionID {
            continuationMode = .automatic
            extraEpochs = 1
            startingVersionID = id
            run.reset()
        }
        if let version = startingVersion { selectedVersion = version.id }
    }

    func markForTraining(_ datasets: [Dataset], included: Bool) {
        guard !run.busy else { return }
        // Keep the implicit first check when the user later opens another set to edit it.
        if trainingMarks.isEmpty { trainingMarks[index.active] = true }
        for dataset in datasets { trainingMarks[dataset.id] = included }
    }

    func includeActiveDataset() {
        // Pin even the implicit selection. Importing the next chat changes index.active.
        guard !isStarter(index.current), trainingMarks[index.active] != true else { return }
        markForTraining([index.current], included: true)
    }

    var trainingDatasets: [Dataset] {
        var ids: Set<UUID> = trainingMarks.isEmpty ? [index.active] : []
        if let version = startingVersion {
            ids.formUnion(version.recipe?.sources.map(\.id) ?? [version.dataset])
        }
        return index.datasets.reversed().filter { !isStarter($0) && (trainingMarks[$0.id] ?? ids.contains($0.id)) }
    }

    var trainingMix: TrainingMix {
        do {
            let key = TrainingCache.Key(datasets: trainingDatasets, parent: startingVersionID,
                                        replay: startingVersionID == nil ? 0 : replayPercent,
                                        validation: train.validationPercent,
                                        mode: startingVersionID == nil ? .newDialogs : continuationMode)
            return try trainingCache.prepare(key, store: database(), active: index.active, rows: rows,
                                             version: startingVersion)
        } catch { return TrainingMix(error: error.localizedDescription) }
    }

    func trainingBlocker(_ mix: TrainingMix) -> TrainingBlocker? {
        if run.busy { return .init("Дождитесь окончания вычисления.") }
        if let error = mix.error { return .init(error) }
        if let parent = startingVersion {
            guard let url = try? database().adapter(parent.id), FileManager.default.isReadableFile(atPath: url.path) else {
                return .init("Файл исходной LoRA недоступен. Верните его или выберите другую версию.")
            }
        }
        guard let model = trainingModel, model.available, let options = model.trainingOptions else {
            if let parent = startingVersion {
                return .init("Нужна исходная модель «\(parent.model.label)».", .base)
            }
            return .init("Выберите доступную модель GGUF для обучения.", .models)
        }
        let settings = effectiveTrainingSettings
        do {
            try options.validate(blocks: settings.blocks, projections: settings.projections, rank: settings.rank)
        } catch {
            return .init(error.localizedDescription, startingVersionID == nil ? .parameters : nil)
        }
        guard (1...100).contains(mix.replayOnly ? extraEpochs : train.epochs) else {
            return .init("Укажите от 1 до 100 эпох.")
        }
        guard !mix.ready else { return nil }
        if !isStarter(index.current), !rows.isEmpty, !mix.sources.contains(where: { $0.dataset.id == index.active }) {
            return .init("Текущий набор «\(index.current.name)» не выбран.", .addCurrent)
        }
        if mix.sources.isEmpty { return .init("Выберите хотя бы один набор с диалогами.", .records) }
        if mix.replayOnly {
            return .init("Прежние диалоги не найдены среди отмеченных. Выберите исходные наборы или перейдите к новым диалогам.", .newDialogs)
        }
        if let source = mix.sources.first(where: { $0.excluded > 0 }) {
            return .init("В «\(source.dataset.name)» есть неотмеченные записи (\(source.excluded)). Проверьте ответы и отметьте нужные для обучения.",
                         .review(source.dataset.id, .skipped))
        }
        if let source = mix.sources.first(where: { $0.issues > 0 }) {
            return .init("В «\(source.dataset.name)» есть записи с ошибками или неполной историей.",
                         .review(source.dataset.id, .all))
        }
        if mix.canRepeat {
            return .init("Все выбранные обучающие диалоги уже использованы. Можно добавить эпохи на тех же данных.", .extraEpochs)
        }
        if !mix.test.isEmpty {
            return .init("Все выбранные диалоги отложены для проверки. Добавьте независимый чат или отключите проверку, чтобы обучаться на этих данных.")
        }
        return .init("В выбранных наборах нет подходящих диалогов.", .records)
    }
}

struct TrainingBlocker {
    enum Action {
        case addCurrent, review(UUID, RecordFilter), records, models, base, extraEpochs, newDialogs, parameters
    }
    let message: String
    let action: Action?

    init(_ message: String, _ action: Action? = nil) {
        self.message = message
        self.action = action
    }
}

func trainingProjectionLabel(_ projection: String) -> String {
    switch projection {
    case "ffn_down": "Выход FFN"
    case "ffn_gate": "Затвор FFN"
    case "ffn_up": "Расширение FFN"
    case "attn_q": "Запросы (Q)"
    case "attn_k": "Ключи (K)"
    case "attn_v": "Значения (V)"
    case "attn_output": "Выход внимания"
    case "attn_qkv": "Вход QKV"
    case "ssm_out": "Выход SSM"
    case "shortconv.in_proj": "Вход свёртки"
    case "shortconv.out_proj": "Выход свёртки"
    case "proj": "Послойные эмбеддинги"
    default: projection
    }
}
