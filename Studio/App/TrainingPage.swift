import SwiftUI
import Charts

struct TrainingPage: View {
    @Environment(StudioState.self) private var state
    @State private var expanded = false
    @State private var lastValidationPercent = 20

    var body: some View {
        @Bindable var state = state
        let mix = state.trainingMix
        let parent = state.startingVersion
        let model = state.trainingModel
        let available = model?.canTrain == true && model?.available == true
        VStack(spacing: 0) {
            BlockHeader("Обучение", "Каждый запуск сохраняет отдельную версию LoRA")
            ScrollView {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 15) {
                        TrainingSources(mix: mix).panel()
                        VStack(alignment: .leading, spacing: 13) {
                            if !state.index.versions.isEmpty {
                                Picker("Начать с", selection: Binding(get: { state.startingVersionID }, set: state.startFrom)) {
                                    Text("Базовая модель").tag(UUID?.none)
                                    Section("Дообучить LoRA") {
                                        ForEach(state.index.versions) { item in
                                            Text(item.name + " · " + item.model.label).tag(Optional(item.id))
                                        }
                                    }
                                }.controlSize(.large).lineLimit(1)
                            }
                            if let parent {
                                Label(parent.model.label, systemImage: "lock").lineLimit(2)
                                    .font(.callout).foregroundStyle(.secondary)
                                if parent.recipe == nil {
                                    Text("У этой старой версии нет истории примеров. Состав повтора и проверки восстанавливается приблизительно по исходному набору.").muted()
                                }
                                Picker("Дообучение", selection: Binding(
                                    get: { mix.replayOnly ? ContinuationMode.extraEpochs : .newDialogs },
                                    set: { state.continuationMode = $0 }
                                )) {
                                    Text("Добавить эпохи").tag(ContinuationMode.extraEpochs)
                                    Text("Новые диалоги").tag(ContinuationMode.newDialogs)
                                }
                                .pickerStyle(.segmented).labelsHidden()
                                .accessibilityIdentifier("training.continuation")
                                if mix.replayOnly {
                                    Text(mix.approximateReplay
                                         ? "Точный состав последнего запуска не сохранён. Берём отмеченные диалоги из истории обучения этой LoRA."
                                         : "Повторяем отмеченные диалоги последнего запуска. Новые и изменённые ответы останутся за пределами этого прохода.").muted()
                                } else if mix.fresh > 0 {
                                    replaySettings(mix)
                                }
                            } else {
                                HStack {
                                    Text("Базовая модель").heading()
                                    Spacer()
                                    if available {
                                        Button("Каталог моделей") { state.page = .models }.buttonStyle(.link)
                                    }
                                }
                                if !trainingModels.isEmpty { modelPicker }
                                if !available {
                                    Text("Для обучения подходят модели LFM, Qwen и Gemma в формате GGUF.").muted()
                                } else if mix.sources.contains(where: {
                                    $0.dataset.modelPath != nil && $0.dataset.modelPath != state.index.currentModel
                                }) {
                                    Label("Для части данных указана другая базовая модель.", systemImage: "info.circle").muted()
                                }
                            }
                            if model?.isExperimental == true {
                                Label("Экспериментальная поддержка. Перед обучением Studio сверит расчёт с движком модели.", systemImage: "info.circle").muted()
                            }
                            Divider()
                            VStack(alignment: .leading, spacing: 7) {
                                Text("Название адаптера").fontWeight(.medium)
                                TextField(state.titleSuggestion, text: $state.adapterTitle).controlSize(.large)
                                    .accessibilityLabel("Название адаптера")
                            }
                            LabeledContent(mix.replayOnly ? "Дополнительные эпохи" : "Эпохи") {
                                NumberEntry(value: mix.replayOnly ? $state.extraEpochs : $state.train.epochs, range: 1...100)
                                    .accessibilityLabel(mix.replayOnly ? "Дополнительные эпохи" : "Эпохи")
                            }.help("За одну эпоху модель проходит все обучающие диалоги один раз.")
                            Divider()
                            DisclosureGroup("Дополнительные параметры", isExpanded: $expanded) {
                                advanced.padding(.top, 13)
                            }.fontWeight(.medium)
                        }.panel()
                    }.frame(minWidth: 340, maxWidth: .infinity, alignment: .topLeading).disabled(state.run.busy)
                    VStack(alignment: .leading, spacing: 15) {
                        overview(mix)
                        if state.run.lastPhase == .learning { progressCard }
                    }.frame(minWidth: 282, idealWidth: 322, maxWidth: 354)
                }.frame(maxWidth: 960).padding(.horizontal, 24).padding(.bottom, 22).frame(maxWidth: .infinity)
            }
        }
        .onDisappear { if !state.run.busy && (1...100).contains(state.train.epochs) { state.attempt { try state.saveSettings() } } }
    }

    private func replaySettings(_ mix: TrainingMix) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            LabeledContent("Повтор прошлых диалогов", value: state.replayPercent == 0 ? "Выкл." : "\(state.replayPercent) %")
                .monospacedDigit()
            Slider(value: Binding(get: { Double(state.replayPercent) }, set: { state.replayPercent = Int($0) }),
                   in: 0...50, step: 5) { Text("Доля повтора в обучении") }.labelsHidden()
            if state.replayPercent > 0 {
                Text(mix.available == 0
                     ? "Для повтора нет прежних диалогов. Проверьте галочки у наборов и записей."
                     : "Доступно для повтора · \(mix.available). Доля округляется до целых диалогов, минимум один при наличии новых.").muted()
            } else {
                Text("Только новые и изменённые диалоги. Прежние навыки могут ухудшиться.").muted()
            }
        }
    }

    @ViewBuilder private func resolve(_ action: TrainingBlocker.Action) -> some View {
        switch action {
        case .addCurrent:
            Button("Добавить текущий набор") { state.includeActiveDataset() }
        case .review(let id, let filter):
            Button("Проверить записи") { state.showRecords(in: id, filter: filter) }
        case .records:
            if !state.isStarter(state.index.current) {
                Button("Открыть наборы") { state.page = .records }
            }
        case .base:
            Button("Найти GGUF в «Адаптерах»") {
                state.selectedVersion = state.startingVersionID
                state.page = .adapters
            }
        case .models:
            Button("Открыть каталог моделей") { state.page = .models }
        case .extraEpochs:
            Button("Добавить эпохи") { state.continuationMode = .extraEpochs }
        case .newDialogs:
            Button("Перейти к новым диалогам") { state.continuationMode = .newDialogs }
        }
    }

    private func metric(_ title: String, _ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(count)").font(.title2.weight(.semibold)).monospacedDigit()
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(count)")
    }

    private func overview(_ mix: TrainingMix) -> some View {
        let continuing = state.startingVersionID != nil
        let blocker = state.trainingBlocker(mix)
        let calls = mix.train.reduce(0) { $0 + $1.callCount }
        let answers = mix.train.reduce(0) { $0 + $1.messages.filter { $0.role == .assistant }.count }
        let issues = mix.sources.reduce(0) { $0 + $1.issues }
        return VStack(alignment: .leading, spacing: 12) {
            Text("Что войдёт в обучение").heading()
            HStack(spacing: 10) {
                metric("Диалогов", mix.train.count)
                metric("Ответов", answers)
                metric("Вызовов", calls)
            }
            if mix.replayOnly {
                Text("Дополнительных эпох · \(state.extraEpochs)").muted()
            } else if continuing {
                Text("Новых или изменённых · \(mix.fresh)   Повтор · \(mix.repeats)").muted()
            }
            if mix.duplicates > 0 { Text("Исключено дублей · \(mix.duplicates)").muted() }
            let excluded = mix.sources.reduce(0) { $0 + $1.excluded }
            if excluded > 0 {
                Text("Не отмечено для обучения · \(excluded)").muted()
                if blocker == nil, let source = mix.sources.first(where: { $0.excluded > 0 }) {
                    resolve(.review(source.dataset.id, .skipped)).buttonStyle(.link).disabled(state.run.busy)
                }
            }
            if issues > 0 {
                Text("Пропущено с ошибками · \(issues)").font(.callout).foregroundStyle(.orange)
            }
            Divider()
            validationSettings(replayOnly: mix.replayOnly).disabled(state.run.busy)
            if state.train.validationPercent > 0 {
                Text(mix.test.isEmpty ? (mix.replayOnly ? "В выбранных наборах нет прежних проверочных диалогов." : "Для проверки нужен независимый диалог.") :
                        "Отложено для проверки · \(mix.test.count). В обучение эти диалоги не попадут.").muted()
            }
            Divider()
            if state.run.phase == .evaluating {
                StopButton(title: "Остановить проверку")
            } else if state.run.phase == .learning {
                StopButton()
            } else {
                if let blocker {
                    Label(blocker.message, systemImage: "info.circle")
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("training.blocker")
                    if let action = blocker.action { resolve(action).buttonStyle(.link) }
                }
                Button { state.run.learn(state) } label: {
                    Label(mix.replayOnly ? "Добавить эпохи" : continuing ? "Дообучить LoRA" : "Обучить LoRA",
                          systemImage: "play.fill").frame(maxWidth: .infinity)
                }.mainAction().keyboardShortcut(.return, modifiers: [.command])
                    .accessibilityIdentifier("training.start")
                    .help(blocker?.message ?? "Запустить обучение")
                    .disabled(blocker != nil)
            }
        }.panel()
    }

    private var blockPicker: some View {
        let supportsTwoBlocks = state.trainingModel?.supportsTwoBlocks != false
        return VStack(alignment: .leading, spacing: 7) {
            LabeledContent("Последних блоков") {
                Picker("Последних блоков", selection: Binding(
                    get: { state.effectiveTrainingSettings.blocks },
                    set: { state.train.blocks = $0 }
                )) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 92).disabled(!supportsTwoBlocks || state.startingVersionID != nil)
            }.help("Studio обучает одну проекцию в каждом из выбранных блоков.")
            if let model = state.trainingModel {
                LabeledContent("Проекция", value: model.projectionLabel)
            }
            if state.startingVersionID != nil {
                Text("Ранг и блоки определяются исходной LoRA.").muted()
            } else if !supportsTwoBlocks {
                Text("Для выбранной модели доступен только один блок.").muted()
            } else {
                Text("Начните с одного блока. Второй добавляет обучаемые параметры. Сравните результат на отложенных диалогах.").muted()
            }
        }
    }

    private func validationSettings(replayOnly: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Toggle("Проверка качества", isOn: Binding(get: { state.train.validationPercent > 0 }, set: { enabled in
                    if !enabled { lastValidationPercent = max(1, state.train.validationPercent) }
                    state.train.validationPercent = enabled ? lastValidationPercent : 0
                })).toggleStyle(.checkbox)
                Spacer()
                if !replayOnly && state.train.validationPercent > 0 { Text("\(state.train.validationPercent) %").monospacedDigit() }
            }
            if !replayOnly && state.train.validationPercent > 0 {
                Slider(value: Binding(
                    get: { Double(state.train.validationPercent) },
                    set: { state.train.validationPercent = Int($0) }
                ), in: 1...50, step: 1) {
                    Text("Доля диалогов для проверки")
                }.labelsHidden().accessibilityValue("\(state.train.validationPercent) %")
                    .help("Один чат целиком попадает в обучение или проверку. При дообучении прежняя проверка сохраняется, поэтому доля приблизительна.")
            }
        }
    }

    private var trainingModels: [ModelReference] { state.index.models.filter(\.canTrain) }

    private var modelPicker: some View {
        Picker("Модель", selection: Binding(get: { state.index.selectedModel?.canTrain == true ? state.index.currentModel ?? "" : "" }, set: { path in
            if let model = trainingModels.first(where: { $0.id == path && $0.available }) { state.chooseModel(model) }
        })) {
            if state.index.selectedModel?.canTrain != true { Text("Выберите модель").tag("") }
            ForEach(trainingModels) { model in
                Text(model.label + (model.available ? "" : " · недоступна")).tag(model.id).disabled(!model.available)
            }
        }.labelsHidden().controlSize(.large)
    }

    private var advanced: some View {
        @Bindable var state = state
        return VStack(spacing: 12) {
            blockPicker
            Divider()
            LabeledContent("Ранг LoRA") {
                Picker("Ранг", selection: Binding(get: { state.effectiveTrainingSettings.rank }, set: { state.train.rank = $0 })) {
                    ForEach([4, 8, 16, 32], id: \.self) { Text("\($0)").tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 176).disabled(state.startingVersionID != nil)
            }.help("Более высокий ранг добавляет обучаемые параметры и увеличивает файл.")
            LabeledContent("Скорость обучения") {
                Picker("Скорость обучения", selection: $state.train.rate) {
                    ForEach([0.000001, 0.00001, 0.00005, 0.0001, 0.0002, 0.0005, 0.001, 0.002, 0.005, 0.01], id: \.self) {
                        Text($0.formatted(.number.precision(.fractionLength(0...6)))).tag($0)
                    }
                }.labelsHidden().frame(width: 126)
            }
            LabeledContent("Токенов на шаг") {
                Picker("Токенов на шаг", selection: $state.train.batch) {
                    ForEach([8, 16, 32, 64, 128, 256], id: \.self) { Text("\($0)").tag($0) }
                }.labelsHidden().frame(width: 126)
            }.help("Столько токенов ответа участвует в одном обновлении параметров.")
            LabeledContent("Контекст") {
                Picker("Контекст", selection: $state.train.context) {
                    ForEach([512, 1024, 2048, 4096, 8192, 16_384], id: \.self) { Text("\($0)").tag($0) }
                }.labelsHidden().frame(width: 126)
            }.help("Максимальная длина одного запроса с историей, функциями и ответом.")
            Button("Восстановить настройки по умолчанию") { state.train = .init() }
                .buttonStyle(.link).frame(maxWidth: .infinity, alignment: .leading)
        }.fontWeight(.regular)
    }

    private var progressCard: some View {
        let run = state.run
        return VStack(alignment: .leading, spacing: 12) {
            Text(run.status).fontWeight(.medium).lineLimit(2)
            if run.phase == .learning || run.phase == .evaluating {
                ProgressView(value: run.progress).accessibilityLabel(run.phase == .evaluating ? "Ход проверки" : "Ход обучения")
                HStack {
                    if run.phase == .learning { Text("Шаг \(run.step)") }
                    Spacer()
                    Text(run.progress, format: .percent.precision(.fractionLength(0)))
                }.foregroundStyle(.secondary).monospacedDigit()
            }
            if let id = run.completion, let version = state.index.versions.first(where: { $0.id == id }) {
                LossSummary(result: version.result)
                if state.startingVersionID != id, !run.busy {
                    Button("Добавить эпохи к этой версии…") {
                        state.startFrom(id)
                        state.continuationMode = .extraEpochs
                    }.buttonStyle(.link)
                }
                Button {
                    state.selectedVersion = id
                    state.page = .adapters
                } label: {
                    Label(version.quality == nil ? "Открыть адаптер" : "Открыть отчёт", systemImage: "arrow.right.circle")
                }.buttonStyle(.link)
            } else if !run.losses.isEmpty {
                LossChart(values: run.losses)
                Text("Ошибка по последним шагам").muted()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).panel()
    }
}

private struct TrainingSources: View {
    @Environment(StudioState.self) private var state
    let mix: TrainingMix
    @State private var query = ""

    var body: some View {
        let all = state.index.datasets.reversed().filter { !state.isStarter($0) }
        let shown = all.filter { all.count <= 5 || query.clean.isEmpty || $0.name.localizedStandardContains(query.clean) }
        let ids = Set(state.trainingDatasets.map(\.id))
        let heldOut = Set(mix.test.map(\.id))
        let training = Set(mix.train.map(\.id))
        let selectAll = !shown.allSatisfy { ids.contains($0.id) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Наборы").heading()
                if !all.isEmpty { Text("\(ids.count) из \(all.count)").muted() }
                Spacer()
                if all.count > 1, !shown.isEmpty {
                    Button(selectAll ? "Выбрать все" : "Снять все") {
                        state.markForTraining(shown, included: selectAll)
                    }.buttonStyle(.link)
                }
            }
            if all.count > 5 {
                StudioSearch(text: $query, placeholder: "По названию набора")
            }
            if all.isEmpty {
                Text("Добавьте диалоги и отметьте примеры для обучения.").muted()
                Button("Открыть наборы") { state.page = .records }.buttonStyle(.link)
            } else if shown.isEmpty {
                Text("Набор не найден").muted()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(shown) { data in
                            HStack {
                                Toggle(isOn: Binding(get: { ids.contains(data.id) },
                                                     set: { state.markForTraining([data], included: $0) })) {
                                    Text(data.name).lineLimit(1).truncationMode(.middle)
                                }
                                .toggleStyle(.checkbox).help(data.name)
                                Spacer(minLength: 4)
                                if let src = mix.sources.first(where: { $0.dataset.id == data.id }) {
                                    if src.dialogs.contains(where: { heldOut.contains($0.id) }) &&
                                        !src.dialogs.contains(where: { training.contains($0.id) }) {
                                        Text("Проверка").chip(.brand)
                                    }
                                    Text("\(src.selected) из \(src.records)").foregroundStyle(src.selected == 0 ? Color.orange : .secondary)
                                        .help("Столько записей отмечено для обучения")
                                } else {
                                    Text(exampleCount(state.datasetCounts[data.id] ?? 0)).foregroundStyle(.secondary)
                                }
                            }.frame(height: 27)
                        }
                    }
                }.frame(height: CGFloat(min(4, shown.count)) * 30)
                Text("Учитываются отмеченные записи. Связанные реплики одного чата образуют диалог.").muted()
            }
        }
    }
}

struct LossSummary: View {
    var result: TrainingSummary
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            LabeledContent("Ошибка на обучении") {
                Text(result.before, format: .number.precision(.fractionLength(4)))
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Text(result.after, format: .number.precision(.fractionLength(4)))
            }.monospacedDigit()
            Text("Меньшее значение означает лучшее совпадение с ответами из обучающих примеров.").muted()
        }
    }
}

struct LossChart: View {
    let values: [Float]
    var body: some View {
        Chart(Array(values.enumerated()), id: \.offset) { item in
            LineMark(x: .value("Шаг", item.offset), y: .value("Ошибка", item.element)).foregroundStyle(Color.brand)
            if values.count < 20 { PointMark(x: .value("Шаг", item.offset), y: .value("Ошибка", item.element)).foregroundStyle(Color.brand) }
        }
        .chartXAxis(.hidden).chartYScale(domain: .automatic(includesZero: false)).frame(height: 74)
    }
}

struct StopButton: View {
    @Environment(StudioState.self) private var state
    var title = "Остановить"
    var body: some View {
        Button { state.run.stop() } label: {
            Label(state.run.cancelling ? "Остановка…" : title, systemImage: "stop.fill").frame(maxWidth: .infinity)
        }.controlSize(.large).disabled(state.run.cancelling)
    }
}
