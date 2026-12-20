import SwiftUI

struct AdaptersPage: View {
    @Environment(StudioState.self) private var state
    @State private var marked = Set<UUID>()
    @State private var transfer: Transfer?

    private struct Transfer: Identifiable {
        let id = UUID()
        let adapters: [PhoneTransfer.Adapter]
    }

    var body: some View {
        VStack(spacing: 0) {
            BlockHeader("Адаптеры", "Версии LoRA на этом Mac") {
                if let version = state.version {
                    Button { sendToPhone() } label: { Label("Отправить на iPhone…", systemImage: "iphone") }.mainAction()
                        .disabled(!state.index.versions.contains { marked.contains($0.id) })
                        .help("Отметьте адаптеры для отправки по USB")
                    Menu {
                        Button("Показать в Finder") { reveal(version) }
                        Button("Удалить с Mac…", role: .destructive) { state.removeVersion(version) }.disabled(state.run.busy)
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuIndicator(.hidden).fixedSize().accessibilityLabel("Действия с адаптером")
                }
            }
            if let current = state.version {
                Divider()
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(state.index.versions) { version in
                                HStack(alignment: .top, spacing: 2) {
                                    Toggle("Отправить «\(version.name)»", isOn: markedForPhone(version.id))
                                        .toggleStyle(.checkbox).labelsHidden().padding(.top, 10)
                                    ListItem(active: version.id == current.id) {
                                        guard !state.run.busy, state.selectedVersion != version.id else { return }
                                        state.selectedVersion = version.id
                                        state.run.reset()
                                    } content: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(version.name).fontWeight(.semibold).lineLimit(2)
                                            Text(version.model.name).font(.callout).lineLimit(2).foregroundStyle(.secondary)
                                            if let epoch = version.result.selectedEpoch {
                                                Text("Выбрана эпоха \(epoch)").font(.caption).foregroundStyle(.secondary)
                                            }
                                            Text(version.created, format: .dateTime.day().month().year().hour().minute())
                                                .font(.caption).foregroundStyle(.secondary)
                                        }.multilineTextAlignment(.leading)
                                    }
                                }
                            }
                        }.padding(10)
                    }.frame(width: 220).background(Color.paper.opacity(0.58))
                    Divider()
                    VersionDetail(item: current).id(current.id)
                }
            } else {
                EmptyPanel("square.3.layers.3d", "Пока нет адаптеров", "После обучения здесь можно сравнить LoRA с базовой моделью и отправить адаптер на iPhone по USB.") {
                    if state.isStarter(state.index.current) {
                        Button("Открыть наборы") { state.page = .records }.mainAction()
                    } else {
                        Button("Перейти к обучению") { state.page = .training }.mainAction()
                    }
                }
            }
        }
        .sheet(item: $transfer) { batch in
            PhoneAdapterSheet(adapters: batch.adapters)
        }
    }

    private func markedForPhone(_ id: UUID) -> Binding<Bool> {
        Binding(get: { marked.contains(id) }, set: { selected in
            if selected { marked.insert(id) }
            else { marked.remove(id) }
        })
    }

    private func reveal(_ item: AdapterVersion) {
        state.attempt {
            let url = try state.database().adapter(item.id)
            guard FileManager.default.fileExists(atPath: url.path) else { throw SuperGemError("Файл адаптера был перемещён или удалён.") }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
    private func sendToPhone() {
        state.attempt {
            let library = try state.database()
            let adapters = state.index.versions.filter { marked.contains($0.id) }.map { version in
                PhoneTransfer.Adapter(id: version.id, name: version.name, url: library.adapter(version.id),
                                      baseChecksum: version.result.sha256)
            }
            if !adapters.isEmpty { transfer = Transfer(adapters: adapters) }
        }
    }
}

private struct VersionDetail: View {
    @Environment(StudioState.self) private var state
    var item: AdapterVersion
    @State private var showingOptions = false
    @State private var search = ""
    @State private var showDetails = false
    @State private var showCompare = false
    @State private var pickingRecord = false
    @State private var recordSearch = ""
    @State private var verifying = false

    private var picked: StudioRecord? { state.rows.first { $0.id == state.probe.rowID } }
    private var comparisonTarget: (dialog: StudioRecord, index: Int)? {
        guard let row = picked, let messageID = state.probe.messageID,
              row.targets.contains(where: { row.messages[$0].id == messageID }),
              let dialog = state.dialogForComparison(row),
              let index = dialog.targets.first(where: { dialog.messages[$0].id == messageID }) else { return nil }
        return (dialog, index)
    }

    private var base: ModelReference? {
        item.model.available ? item.model : nil
    }

    private var epochs: Int {
        item.result.selectedEpoch == nil ? item.settings.epochs : item.result.perEpoch.count
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.name).font(.title2.bold()).textSelection(.enabled)
                            Text(item.model.label).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        Button("Дообучить…") { state.openTraining(from: item) }
                            .disabled(state.run.busy || verifying)
                            .help(verifying ? "Идёт проверка базовой модели" : state.run.busy
                                  ? "Дождитесь окончания вычисления" : "Открыть обучение с весами этой LoRA")
                        if verifying {
                            ProgressView().controlSize(.small).accessibilityLabel("Проверка базовой модели")
                        } else if base == nil {
                            Button("Найти GGUF…") { relink() }.buttonStyle(.link).disabled(state.run.busy)
                        } else {
                            Button { relink() } label: { Image(systemName: "link") }
                                .smallIcon("Указать новый путь к базовой модели").disabled(state.run.busy)
                        }
                    }
                    if base == nil {
                        Text("Для сравнения нужен GGUF, на котором обучен этот адаптер.").muted()
                    }
                    QualityView(version: item)
                    DisclosureGroup(isExpanded: $showDetails) {
                        metadata.padding(.top, 11)
                    } label: {
                        Text("Диалогов \(item.count)   ·   Эпох \(epochs)   ·   Ранг \(item.settings.rank)")
                            .fontWeight(.medium)
                    }.panel(14)
                    DisclosureGroup("Ручное сравнение", isExpanded: $showCompare) {
                        comparisonForm.padding(.top, 12)
                    }.panel(14)
                    if state.run.phase == .testing {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(state.run.status)
                            Spacer()
                            StopButton().frame(width: 152)
                        }
                    }
                    if state.run.lastPhase == .testing {
                        HStack(alignment: .top, spacing: 13) {
                            output("Базовая модель", text: state.run.baseline, color: .secondary, error: state.run.responseErrors[false])
                            output("С LoRA", text: state.run.adapted, color: .brand, error: state.run.responseErrors[true])
                        }.id("answers")
                    }
                }.padding(22).frame(maxWidth: 740).frame(maxWidth: .infinity)
            }
            .onChange(of: state.run.phase) { _, mode in if mode == .testing { scroll.scrollTo("answers", anchor: .bottom) } }
        }
        .onChange(of: state.probe) { _, _ in if !state.run.busy && state.run.lastPhase == .testing { state.run.reset() } }
    }

    private var comparisonForm: some View {
        @Bindable var state = state
        let usingExample = state.probe.rowID != nil
        let canCompare = usingExample ? comparisonTarget != nil : !state.probe.text.clean.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                if usingExample {
                    Text(picked?.title ?? "Пример недоступен").lineLimit(2)
                    Spacer()
                    Button("Свой запрос") {
                        state.probe.rowID = nil
                        state.probe.messageID = nil
                    }.buttonStyle(.link)
                } else { Spacer() }
                Button(usingExample ? "Другой пример…" : "Выбрать пример…") { pickingRecord = true }
                    .disabled(!state.rows.contains(where: isComparisonExample))
                    .popover(isPresented: $pickingRecord, arrowEdge: .bottom) { chooseExample }
            }
            if let row = picked {
                let targets = row.targets.map { row.messages[$0] }
                if targets.count > 1 {
                    Picker("Что проверить", selection: $state.probe.messageID) {
                        ForEach(Array(targets.enumerated()), id: \.element.id) { idx, turn in
                            Text("\(idx + 1) · " + (turn.calls.isEmpty ? "Ответ" : turn.calls.map(\.name).joined(separator: ", ")))
                                .tag(Optional(turn.id))
                        }
                    }.help("Модели получат историю до выбранного ответа.")
                }
            } else if !usingExample {
                TextArea(text: $state.probe.text, prompt: "Введите новый запрос для обеих моделей", minHeight: 72)
                    .frame(height: 84)
            }
            if usingExample && !canCompare {
                Text("Для сравнения выберите доступный ответ с полной историей.").muted()
            }
            HStack {
                Button("Параметры сравнения…") { showingOptions = true }
                    .popover(isPresented: $showingOptions) { comparisonOptions }
                Spacer()
                Button("Сравнить") { compare() }.mainAction()
                    .disabled(verifying || base == nil || !canCompare)
                    .help("Studio покажет вызовы функций без выполнения.")
            }
        }.disabled(state.run.busy)
    }

    private var comparisonOptions: some View {
        @Bindable var state = state
        return VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Сила LoRA", value: state.probe.scale.formatted(.number.precision(.fractionLength(2))))
                .monospacedDigit()
            Slider(value: $state.probe.scale, in: 0.05...2, step: 0.05) { Text("Сила LoRA") }.labelsHidden()
            if state.probe.rowID == nil {
                Divider()
                Text("Инструменты").heading()
                ToolChecklist(selected: $state.probe.tools, search: $search)
                    .environment(state).frame(height: 340)
            }
        }.padding(14).frame(width: 310)
    }

    private var metadata: some View {
        VStack(spacing: 12) {
            if let recipe = item.recipe {
                if let parent = recipe.parent {
                    LabeledContent("Исходная LoRA", value: parent.name)
                    LabeledContent("Новых диалогов", value: "\(item.count - recipe.replayCount)")
                    LabeledContent("Повторено", value: "\(recipe.replayCount)")
                    if !recipe.replaySources.isEmpty {
                        LabeledContent("Для повтора", value: recipe.replaySources.joined(separator: ", "))
                    }
                }
                LabeledContent("Наборы", value: recipe.sources.map(\.name).joined(separator: ", "))
            } else {
                LabeledContent("Набор", value: item.datasetName)
            }
            if let variants = item.result.toolVariants, variants > 0 {
                LabeledContent("Вариантов меню", value: "\(variants)")
                    .help("Подготовленные варианты порядка функций для тех же реплик.")
            }
            LabeledContent("Шагов", value: "\(item.result.steps)")
            LabeledContent("Токенов за эпоху", value: "\(item.result.tokens)")
            LabeledContent(item.settings.decayRate ? "Начальная скорость" : "Скорость", value: String(item.settings.rate))
            if item.settings.decayRate {
                LabeledContent("Снижение скорости", value: "Линейно до 10 %")
            }
            LabeledContent("Контекст", value: "\(item.settings.context)")
            LabeledContent("Последних блоков", value: "\(item.settings.blocks)")
            let projections = item.settings.resolvedProjections(default: item.model.defaultTrainingProjection)
            LabeledContent("Проекции", value: projections.map(trainingProjectionLabel).joined(separator: ", "))
            if let targets = try? item.model.trainingOptions?.targets(blocks: item.settings.blocks, projections: projections) {
                LabeledContent("Обучаемых матриц", value: "\(targets.count)")
            }
            LabeledContent("Токенов на шаг", value: "\(item.settings.batch)")
            LabeledContent("SHA-256 модели") {
                Text(item.result.sha256).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                    .truncationMode(.middle).textSelection(.enabled).help(item.result.sha256)
            }
            Divider()
            LossSummary(result: item.result, plannedEpochs: item.settings.epochs)
            if let validation = item.result.validationPerEpoch, validation.count > 1 {
                LossChart(values: validation, horizontalLabel: "Эпоха")
                Text("Ошибка на отложенных диалогах после каждой эпохи").muted()
            }
            if item.result.perEpoch.count > 1 {
                LossChart(values: item.result.perEpoch, horizontalLabel: "Эпоха")
                Text("Средняя ошибка во время каждой эпохи").muted()
            }
        }
    }

    private var chooseExample: some View {
        let query = recordSearch.clean
        let examples = state.rows.filter { row in
            isComparisonExample(row) && (query.isEmpty || row.title.localizedStandardContains(query))
        }
        return VStack {
            StudioSearch(text: $recordSearch)
            if examples.isEmpty {
                Text("Нет подходящих примеров").muted().frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack {
                        ForEach(examples) { row in
                            ListItem(active: row.id == state.probe.rowID) {
                                state.probe.rowID = row.id
                                state.probe.messageID = row.targets.last.map { row.messages[$0].id }
                                pickingRecord = false
                            } content: {
                                Text(row.title).multilineTextAlignment(.leading).lineLimit(2)
                            }
                        }
                    }
                }
            }
        }.padding(14).frame(width: 325, height: 310)
    }

    private func isComparisonExample(_ row: StudioRecord) -> Bool {
        row.issue == nil && row.rawDraft == nil && !row.targets.isEmpty
    }

    private func output(_ caption: String, text: String, color: Color, error: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(caption).fontWeight(.semibold).foregroundStyle(color)
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if error == nil || !text.isEmpty { Text(text.isEmpty ? "…" : text).textSelection(.enabled).lineSpacing(2) }
        }.frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading).panel(13)
    }

    private func relink() {
        let dialog = NSOpenPanel()
        dialog.title = "Найти модель"
        dialog.message = item.model.label + " · Studio проверит контрольную сумму."
        dialog.allowedContentTypes = [.init(filenameExtension: "gguf") ?? .data]
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        let version = item
        verifying = true
        Task {
            defer { verifying = false }
            do {
                let model = try await Task.detached(priority: .userInitiated) {
                    let file = try ModelReference(url)
                    guard file.bytes == version.model.bytes,
                          try StudioAdapter.checksum(of: file.url, checkCancellation: { try Task.checkCancellation() }) == version.result.sha256 else {
                        throw StudioAdapter.Failure.incompatible
                    }
                    return file
                }.value
                try state.update { index in
                    guard let i = index.versions.firstIndex(where: { $0.id == version.id }) else { return }
                    let reference = index.models.first { $0.id == model.id && $0.managed } ?? model
                    index.versions[i].model = reference
                    index.addModels([reference])
                }
                state.inform("Базовая модель проверена")
            } catch { state.failure = error.localizedDescription }
        }
    }

    private func compare() {
        guard let base else { return }
        state.attempt {
            let trial: Trial
            let url = try state.database().adapter(item.id)
            let scale = Float(state.probe.scale)
            if state.probe.rowID != nil {
                guard let target = comparisonTarget else {
                    throw SuperGemError("Для сравнения выберите доступный ответ с полной историей.")
                }
                trial = try target.dialog.trial(before: target.index, adapter: url, scale: scale)
            } else {
                guard !state.probe.text.clean.isEmpty else { throw SuperGemError("Укажите запрос или выберите ответ для сравнения.") }
                let tools = state.catalog.filter { state.probe.tools.contains($0.name) }
                let system = try ChatGuidance().instruction(tools: tools.map { try $0.spec() })
                trial = Trial(messages: [.init(role: .system, text: system),
                                         .init(role: .user, text: state.probe.text, sentAt: Date())],
                              tools: tools, adapter: url, scale: scale)
            }
            state.run.compare(state, model: base.url, trial: trial)
        }
    }
}
