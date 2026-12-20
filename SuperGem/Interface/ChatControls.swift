import SwiftUI

struct ModelTuning: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @Environment(\.dismiss) private var dismiss
    @State private var removingAdapter: ModelStudioAdapter?

    private var imageSupport: String {
        if catalog.checkingModel { return "Проверяю…" }
        if chat.capabilities.vision { return "Анализ моделью" }
        if catalog.current?.projector != nil { return "Нужен модуль зрения" }
        return "OCR на iPhone"
    }

    private var temperature: Binding<Float> {
        Binding(get: { chat.settings.temperature ?? chat.capabilities.defaultTemperature ?? 0.7 },
                set: { chat.settings.temperature = ($0 * 20).rounded() / 20 })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(catalog.current?.displayName ?? catalog.remoteProfile.displayName, systemImage: catalog.isRemote ? "cloud" : "iphone")
                        .font(.headline)
                    if chat.capabilities.thinking == .toggle {
                        Toggle(isOn: $chat.settings.thinking) { Label("Рассуждения", systemImage: "brain.head.profile") }
                    } else if chat.capabilities.thinking == .effort {
                        Picker("Усилие", selection: $chat.settings.effort) {
                            ForEach(catalog.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                        }
                    } else if chat.capabilities.thinking == .always {
                        LabeledContent("Рассуждения", value: "Всегда")
                    }
                    LabeledContent("Изображения", value: imageSupport)
                } footer: {
                    Text("Параметры сохраняются для этой модели и применяются со следующего запроса.")
                }
                if !chat.studioAdapters.isEmpty {
                    adapterSection
                }
                Section {
                    Picker("Окно контекста", selection: $chat.settings.contextLimit) {
                        ForEach(GenerationSettings.windows, id: \.self) { amount in
                            Text("\(amount / 1024)K").tag(amount)
                                .disabled(amount > (chat.capabilities.maxContext ?? 16384))
                        }
                    }
                    if !catalog.isRemote {
                        LabeledContent("В памяти после ответа", value: "до \(LocalOptions.idleMinutes(for: chat.contextLimit)) мин")
                    }
                    Toggle("Автосжатие", isOn: $chat.settings.autoCompact)
                    if chat.usage > 0 {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(catalog.isRemote ? "Оценка запроса" : "Запрос и ответ")
                                Spacer()
                                Text((catalog.isRemote ? "≈ " : "") + "\(chat.usage) / \(chat.contextLimit)").monospacedDigit()
                            }.font(.footnote).foregroundStyle(.secondary)
                            ProgressView(value: min(Double(chat.usage) / Double(max(1, chat.contextLimit)), 1))
                        }.padding(.vertical, 4)
                    }
                    if !chat.memory.summary.isEmpty {
                        DisclosureGroup("Резюме диалога") {
                            Text(chat.memory.summary).font(.subheadline).textSelection(.enabled)
                            if !chat.memory.earlierRequests.isEmpty {
                                Text("Из прежних сообщений").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                ForEach(chat.memory.earlierRequests.indices, id: \.self) { i in
                                    Text(chat.memory.earlierRequests[i]).font(.footnote).textSelection(.enabled)
                                }
                            }
                        }
                    }
                } header: { Text("Контекст") }
                footer: {
                    Text(chat.settings.autoCompact
                         ? "При заполнении окна на 80% сначала сокращаются результаты поиска и других инструментов. Если места всё ещё мало, модель сожмёт старые реплики. Чат и источники останутся на экране."
                         : "Когда окно заполнится, приложение предложит увеличить его или включить сжатие.")
                    if catalog.isRemote {
                        Text("Для внешнего сервера объём запроса оценивается приблизительно.")
                    } else {
                        Text("При смене модели или нехватке памяти загрузка может потребоваться раньше.")
                    }
                }
                if chat.supportsTemperature {
                    Section {
                        Toggle(isOn: Binding(get: { chat.settings.temperature != nil }, set: {
                            chat.settings.temperature = $0 ? temperature.wrappedValue : nil
                        })) {
                            HStack {
                                Text("Температура")
                                Spacer()
                                if chat.settings.temperature != nil {
                                    Text(temperature.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                                        .foregroundStyle(.indigo).monospacedDigit()
                                } else {
                                    Text(chat.capabilities.defaultTemperature.map { "Авто · " + $0.formatted() } ?? "Авто")
                                        .foregroundStyle(.secondary).font(.subheadline)
                                }
                            }
                        }
                        if chat.settings.temperature != nil {
                            Slider(value: temperature, in: 0...2, step: 0.05) {
                                Text("Температура")
                            } minimumValueLabel: { Text("0") } maximumValueLabel: { Text("2") }
                        }
                    } footer: {
                        if let suggested = chat.capabilities.defaultTemperature, !catalog.isRemote {
                            Text("По умолчанию для этой модели используется температура \(suggested.formatted()). Включите ручную настройку, чтобы изменить её.")
                        } else {
                            Text("Низкая температура делает ответы предсказуемее, высокая даёт больше разнообразия.")
                        }
                    }
                }
                Button("Сбросить параметры модели") {
                    chat.settings = .init(effort: catalog.isRemote ? catalog.remoteProfile.reasoning : .automatic)
                }
            }
            .navigationTitle("Параметры модели").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .modifier(AdapterRemoval(chat: chat, target: $removingAdapter))
        }
    }

    private var adapterSection: some View {
        Section {
            ForEach(chat.studioAdapters) { adapter in
                DisclosureGroup(adapter.title) {
                    let strength = Binding(get: { chat.studioAdapterStrength(adapter.id) },
                                           set: { chat.updateStudioAdapter(adapter.id, strength: $0) })
                    LabeledContent("Сила", value: strength.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                    Slider(value: strength, in: 0...2, step: 0.05) {
                        Text("Сила адаптера")
                    } minimumValueLabel: { Text("0") } maximumValueLabel: { Text("2") }
                    Button("Удалить LoRA с iPhone…", role: .destructive) { removingAdapter = adapter }
                }
            }
        } header: {
            Text("LoRA")
        }
        .disabled(chat.studioAdapterControlsDisabled)
    }
}

private struct AdapterRemoval: ViewModifier {
    @ObservedObject var chat: ChatSession
    @Binding var target: ModelStudioAdapter?
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .alert("Удалить LoRA с iPhone?", isPresented: Binding(
                get: { target != nil }, set: { if !$0 { target = nil } }
            ), presenting: target) { adapter in
                Button("Удалить с iPhone", role: .destructive) {
                    do { try chat.removeStudioAdapter(adapter) }
                    catch { self.error = error.localizedDescription }
                }.disabled(chat.studioAdapterControlsDisabled)
                Button("Отмена", role: .cancel) {}
            } message: { adapter in
                Text("«\(adapter.title)» будет удалена только с этого iPhone. Копия на Mac и базовая модель сохранятся.")
            }
            .alert("Не удалось удалить LoRA", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(error ?? "") }
    }
}

struct SkillPicker: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var library: SkillLibrary
    @State private var creating = false
    @State private var openCardID: String?
    @State private var query = ""

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var groups: [ToolGroup] {
        let tools = chat.availableTools
        return ToolGroup.allCases.filter { tools.contains(where: $0.includes) }
    }

    private var results: [SkillInfo] {
        library.skills.filter {
            term.isEmpty || ($0.title + " " + $0.summary + " " + $0.id).localizedStandardContains(term)
        }
    }

    @Environment(\.dismiss) private var dismiss

    private func focus(_ id: String? = nil, group: ToolGroup? = nil) {
        chat.toolsEnabled = true
        chat.selectedSkill = id
        chat.selectedGroup = group
        dismiss()
    }

    private var selection: some View {
        Section {
            Toggle("Разрешить инструменты", isOn: $chat.toolsEnabled)
            if chat.toolsEnabled {
                Button { focus() } label: {
                    HStack {
                        Label("Автовыбор", systemImage: "wand.and.stars")
                        Spacer()
                        if chat.selectedSkill == nil && chat.selectedGroup == nil { Image(systemName: "checkmark") }
                    }
                }
                if !groups.isEmpty {
                    Menu {
                        ForEach(groups, id: \.self) { group in
                            Button { focus(group: group) } label: {
                                if chat.selectedGroup == group {
                                    Label(group.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(group.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Label(chat.selectedGroup?.rawValue ?? "Инструмент на один запрос", systemImage: "wrench.and.screwdriver")
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.medium))
                        }
                    }
                }
            }
        } footer: {
            Text(chat.toolsEnabled
                 ? "Нажмите на название, чтобы выбрать навык на один запрос. «Открыть» покажет карточку без модели."
                 : "Карточки можно открывать вручную без модели.")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if term.isEmpty || !chat.toolsEnabled { selection }
                Section("Доступные навыки") {
                    if term.isEmpty {
                        Button("Создать навык", systemImage: "plus.circle") { creating = true }
                            .disabled(chat.busy)
                    } else if results.isEmpty {
                        Text("Навык не найден").foregroundStyle(.secondary)
                    }
                    ForEach(results) { skill in
                        let enabled = library.isEnabled(skill.id)
                        HStack(spacing: 10) {
                            Button { library.setEnabled(!enabled, for: skill.id) } label: {
                                Image(systemName: enabled ? "checkmark.circle.fill" : "circle")
                                    .font(.title2).foregroundStyle(enabled ? Color.indigo : .secondary)
                                    .frame(width: 38, height: 44).contentShape(Rectangle())
                            }.accessibilityLabel(skill.title).accessibilityValue(enabled ? "Включено" : "Выключено")
                            Button { focus(skill.id) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(skill.title).foregroundStyle(.primary)
                                        if enabled && !chat.isSkillAvailable(skill.id) {
                                            Text(skill.servers.isEmpty ? "Проверьте инструменты навыка" : "Разрешите сервер в настройках MCP")
                                                .font(.caption).foregroundStyle(.orange)
                                        } else {
                                            Text(skill.summary)
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if chat.selectedSkill == skill.id {
                                        Image(systemName: "pin.fill").font(.subheadline).foregroundStyle(.tint)
                                    }
                                }.contentShape(Rectangle())
                            }.disabled(!chat.isSkillAvailable(skill.id) || !chat.toolsEnabled)
                            if library.canOpenCard(skill.id) {
                                Button {
                                    openCardID = skill.id
                                } label: {
                                    Text("Открыть").font(.subheadline.weight(.medium)).foregroundStyle(.tint)
                                        .frame(minHeight: 44).contentShape(Rectangle())
                                }
                                .accessibilityLabel("Открыть «" + skill.title + "» без модели")
                            }
                        }.buttonStyle(.plain)
                    }
                    if term.isEmpty {
                        NavigationLink {
                            SkillsSettingsView(library: library, improve: chat.skillImprover, remote: chat.catalog.isRemote)
                        } label: {
                            Label("Управление навыками", systemImage: "folder")
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Название или возможность")
            .navigationTitle("Навыки").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $openCardID) { id in
                StandaloneCard(chat: chat, skillID: id)
            }
            .sheet(isPresented: $creating) {
                SkillEditorView(library: library, draft: SkillDraft(), improve: chat.skillImprover, remote: chat.catalog.isRemote)
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}

private struct StandaloneCard: View {
    let chat: ChatSession
    let skillID: String
    @State private var artifact: Artifact?
    @State private var failure: String?

    var body: some View {
        Group {
            if let artifact {
                if let seed = artifact.qr {
                    ScrollView { QRCard(seed: seed, photo: nil) }
                } else {
                    GeometryReader { area in
                        ArtifactView(artifact: artifact, viewportHeight: area.size.height,
                                     expanded: true, toggleExpansion: nil)
                    }
                }
            } else if let failure {
                ContentUnavailableView("Не удалось открыть карточку", systemImage: "doc.text",
                                       description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .navigationTitle(artifact?.title ?? "").navigationBarTitleDisplayMode(.inline)
        .task(id: skillID) {
            guard artifact == nil else { return }
            do { artifact = try await chat.openCard(skillID) }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
