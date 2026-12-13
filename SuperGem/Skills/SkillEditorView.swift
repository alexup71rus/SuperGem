import SwiftUI

struct SkillEditorView: View {
    @ObservedObject private var library: SkillLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SkillDraft
    @State private var request = ""
    @State private var enteringRequest: Bool
    @State private var generation: Task<Void, Never>?
    @State private var problem: String?
    @State private var confirmDiscard = false
    @State private var confirmDelete = false

    private let original: SkillDraft
    private let improve: ((String) async throws -> SkillDraft)?
    private let remote: Bool
    private let onSave: ((String) -> Void)?

    init(library: SkillLibrary, draft: SkillDraft, improve: ((String) async throws -> SkillDraft)? = nil,
         remote: Bool = false, onSave: ((String) -> Void)? = nil) {
        self.library = library
        self.original = draft
        self.improve = improve
        self.remote = remote
        self.onSave = onSave
        _draft = State(initialValue: draft)
        _enteringRequest = State(initialValue: draft.skillID == nil && draft.instructions.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                if enteringRequest {
                    requestSection
                } else {
                    fields
                    cardPicker
                    preview
                    if let improve { generationSection(improve) }
                    if draft.skillID != nil {
                        Section {
                            Button("Удалить навык", role: .destructive) { confirmDelete = true }
                                .disabled(generation != nil)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(draft.skillID == nil ? "Новый навык" : "Редактирование")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        if hasChanges { confirmDiscard = true }
                        else { dismiss() }
                    }
                }
                if !enteringRequest {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Сохранить", action: save)
                            .fontWeight(.semibold)
                            .disabled(draft.validationMessage != nil || generation != nil)
                    }
                }
            }
            .alert("Не удалось выполнить действие", isPresented: Binding(
                get: { problem != nil }, set: { if !$0 { problem = nil } }
            )) {
                Button("ОК", role: .cancel) { problem = nil }
            } message: {
                Text(problem ?? "")
            }
            .alert("Закрыть черновик?", isPresented: $confirmDiscard) {
                Button("Продолжить редактирование", role: .cancel) {}
                Button("Закрыть", role: .destructive) { dismiss() }
            } message: {
                Text("Несохранённые изменения будут потеряны.")
            }
            .confirmationDialog("Удалить навык «\(original.title)»?", isPresented: $confirmDelete,
                                titleVisibility: .visible) {
                Button("Удалить навык", role: .destructive, action: delete)
            }
        }
        .interactiveDismissDisabled(hasChanges || generation != nil)
        .onDisappear { generation?.cancel() }
    }

    private var hasChanges: Bool {
        draft != original || !SkillDraft.clean(request).isEmpty
    }

    private var requestSection: some View {
        Section {
            TextEditor(text: $request)
                .frame(minHeight: 128)
                .accessibilityLabel("Что должен делать навык")
                .overlay(alignment: .topLeading) {
                    if request.isEmpty {
                        Text("Например, по фото чеков собери таблицу покупок и построй график расходов по категориям.")
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                            .padding(.horizontal, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            Button("Подготовить черновик", systemImage: "square.and.pencil") {
                draft = .from(request: request)
                enteringRequest = false
            }
            .disabled(SkillDraft.clean(request).isEmpty)
        } header: {
            Text("Что должен делать навык")
        } footer: {
            Text("Укажите, какие данные использовать и как должен выглядеть результат.")
        }
    }

    private var fields: some View {
        Group {
            Section("Название") {
                TextField("Например, разбор покупки", text: $draft.title)
                    .accessibilityLabel("Название")
            }
            Section("Описание в списке навыков") {
                TextField("Когда использовать этот навык", text: $draft.summary, axis: .vertical)
                    .lineLimit(1...4)
                    .accessibilityLabel("Краткое описание")
            }
            Section("Инструкции") {
                TextEditor(text: $draft.instructions)
                    .frame(minHeight: 112)
                    .accessibilityLabel("Инструкции навыка")
            }
        }
        .disabled(generation != nil)
    }

    private var cardPicker: some View {
        Section {
            Picker("Источник", selection: $draft.source) {
                Text("Текст и вложения").tag(nil as ToolGroup?)
                ForEach(ToolGroup.allCases, id: \.self) { source in
                    Text(source.rawValue).tag(Optional(source))
                }
            }
            .disabled(generation != nil)
            Picker("Карточка", selection: $draft.cardSkillID) {
                Text("Без карточки").tag(nil as String?)
                if let chart = library.chartCard {
                    Text(library.isEnabled(chart.id) ? chart.title : "\(chart.title) · выключена")
                        .tag(Optional(chart.id))
                } else if draft.cardSkillID != nil {
                    Text("График · недоступен").tag(Optional(SkillDraft.chartID))
                }
            }
            .disabled(generation != nil)
        } footer: {
            if draft.cardSkillID != nil && (library.chartCard == nil || !library.isEnabled(SkillDraft.chartID)) {
                Text("Карточка недоступна. Навык сможет ответить текстом.")
            } else if let source = draft.source {
                Text("Помимо сообщения и вложений, навыку доступны включённые инструменты из раздела «\(source.rawValue)».")
            } else {
                Text("Навык работает с сообщением и вложениями. Можно добавить один источник и готовую карточку графика.")
            }
        }
    }

    private var preview: some View {
        Section {
            if let message = draft.validationMessage {
                Label(message, systemImage: "info.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                DisclosureGroup("Предпросмотр в списке навыков") {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(SkillDraft.clean(draft.title)).font(.headline)
                        Text(SkillDraft.clean(draft.summary)).font(.subheadline).foregroundStyle(.secondary)
                        if let cardID = draft.cardSkillID, library.isEnabled(cardID), let title = library.chartCard?.title {
                            Label(title, systemImage: "chart.xyaxis.line").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func generationSection(_ improve: @escaping (String) async throws -> SkillDraft) -> some View {
        Section {
            if generation != nil {
                HStack {
                    ProgressView("Уточняю черновик…")
                    Spacer(minLength: 8)
                    Button("Остановить") { generation?.cancel() }
                        .buttonStyle(.borderless)
                }
            } else {
                Button("Уточнить моделью", systemImage: "sparkles") { requestImprovement(improve) }
                    .disabled(SkillDraft.clean(draft.instructions).isEmpty)
            }
        } footer: {
            Text(remote ? "Название, описание и инструкции будут отправлены выбранному провайдеру модели."
                 : "Выбранная модель может уточнить формулировки в черновике.")
        }
    }

    private func requestImprovement(_ improve: @escaping (String) async throws -> SkillDraft) {
        let input = draft.generationRequest
        generation = Task { @MainActor in
            defer { generation = nil }
            do {
                let result = try await improve(input)
                try Task.checkCancellation()
                if let message = result.validationMessage { throw SuperGemError(message) }
                draft.title = result.title
                draft.summary = result.summary
                draft.instructions = result.instructions
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func save() {
        do {
            let id = try library.save(draft)
            onSave?(id)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func delete() {
        do {
            try library.delete(original)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
