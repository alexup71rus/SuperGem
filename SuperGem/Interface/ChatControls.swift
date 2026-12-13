import SwiftUI

struct ModelTuning: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @Environment(\.dismiss) private var dismiss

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
                    Label(catalog.current?.title ?? RemoteProfile.load().model, systemImage: catalog.isRemote ? "network" : "iphone")
                        .font(.headline)
                    if chat.capabilities.thinking == .toggle {
                        Toggle(isOn: $chat.settings.thinking) { Label("Рассуждения", systemImage: "brain.head.profile") }
                    } else if chat.capabilities.thinking == .effort {
                        Picker("Усилие", selection: $chat.settings.effort) {
                            ForEach(RemoteProfile.Reasoning.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    } else if chat.capabilities.thinking == .always {
                        LabeledContent("Рассуждения", value: "Всегда")
                    }
                    LabeledContent("Изображения", value: imageSupport)
                } footer: {
                    Text("Параметры сохраняются для этой модели и применяются со следующего запроса.")
                }
                Section {
                    Picker("Окно контекста", selection: $chat.settings.contextLimit) {
                        ForEach(GenerationSettings.windows, id: \.self) { amount in
                            Text("\(amount / 1024)K").tag(amount)
                                .disabled(amount > (chat.capabilities.maxContext ?? 16384))
                        }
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
                        }
                    }
                } header: { Text("Контекст") }
                footer: {
                    Text(chat.settings.autoCompact
                         ? "При заполнении окна на 80% модель сожмёт старые реплики в резюме. Переписка останется на экране. Детали могут потеряться."
                         : "Когда окно заполнится, приложение предложит увеличить его или включить сжатие.")
                    if catalog.isRemote { Text("Для внешнего сервера объём запроса оценивается приблизительно.") }
                }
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
                        Text("В файле модели указана температура \(suggested.formatted()). Выключите ручную настройку, чтобы использовать автоматический режим.")
                    } else {
                        Text("Низкая температура делает ответы предсказуемее, высокая даёт больше разнообразия.")
                    }
                }
                Button("Сбросить параметры модели") { chat.settings = .init() }
            }
            .navigationTitle("Параметры модели").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}

struct SkillPicker: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var library: SkillLibrary
    @State private var creating = false
    @Environment(\.dismiss) private var dismiss

    private func focus(_ id: String? = nil, group: ToolGroup? = nil) {
        chat.toolsEnabled = true
        chat.selectedSkill = id
        chat.selectedGroup = group
        dismiss()
    }

    var body: some View {
        NavigationStack {
            List {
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
                    }
                } footer: {
                    if chat.toolsEnabled {
                        Text("В режиме «Автовыбор» модель сама решает, когда вызвать инструмент. Ей видны описания включённых навыков. Полные инструкции загружаются при выборе навыка.")
                        Text("Нажмите на название, чтобы выбрать навык или источник на один запрос.")
                    }
                }
                Section("Доступные навыки") {
                    Button("Создать навык", systemImage: "plus.circle") { creating = true }
                        .disabled(chat.busy)
                    ForEach(library.skills) { skill in
                        let enabled = library.isEnabled(skill.id)
                        let blocked = skill.id == "weather" && !chat.hub.weatherEnabled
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
                                        Text(blocked ? "Погода выключена в инструментах" : skill.summary)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: chat.selectedSkill == skill.id ? "pin.fill" : "arrow.up.left")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }.disabled(!enabled || blocked || !chat.toolsEnabled)
                        }.buttonStyle(.plain)
                    }
                    NavigationLink { SkillsSettingsView(library: library, improve: chat.skillImprover, remote: chat.catalog.isRemote) } label: {
                        Label("Управление навыками", systemImage: "folder")
                    }
                }
                Section("Инструменты на один запрос") {
                    ForEach(ToolGroup.allCases, id: \.self) { group in
                        if chat.availableTools.contains(where: group.includes) {
                            Button { focus(group: group) } label: {
                                HStack {
                                    Text(group.rawValue)
                                    Spacer()
                                    if group == chat.selectedGroup { Image(systemName: "pin.fill") }
                                }
                            }.disabled(!chat.toolsEnabled)
                        }
                    }
                }
            }
            .navigationTitle("Навыки").navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $creating) {
                SkillEditorView(library: library, draft: SkillDraft(), improve: chat.skillImprover, remote: chat.catalog.isRemote)
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}
