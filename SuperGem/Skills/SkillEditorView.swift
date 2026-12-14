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
                    inputs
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
                let result = SkillDraft.from(request: request)
                draft.title = result.title
                draft.summary = result.summary
                draft.instructions = result.instructions
                if draft.cardSkillID == nil { draft.cardSkillID = result.cardSkillID }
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

    private var selectedToolNames: Set<String> {
        Set(draft.uses).union(draft.source?.toolNames ?? [])
    }

    private var selectedCard: SkillInfo? {
        library.reusableCards.first { $0.id == draft.cardSkillID }
    }

    private var inputs: some View {
        let selected = selectedToolNames
        let choices = SkillSourceChoice.choices(in: library, including: selected)
        let titles = choices.filter { !selected.isDisjoint(with: $0.toolNames) }.map(\.title)
        return Section {
            NavigationLink {
                sourcePicker
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Источники и инструменты")
                    Text(titles.isEmpty ? "Текст и вложения" : titles.joined(separator: ", "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(generation != nil)
            Picker("Карточка", selection: $draft.cardSkillID) {
                Text("Без карточки").tag(nil as String?)
                ForEach(library.reusableCards) { card in
                    Text(library.isEnabled(card.id) ? card.title : "\(card.title) · выключена")
                        .tag(Optional(card.id))
                }
                if let cardID = draft.cardSkillID, selectedCard == nil {
                    Text("\(cardID) · недоступна").tag(Optional(cardID))
                }
            }
            .disabled(generation != nil)
        } footer: {
            if let cardID = draft.cardSkillID, selectedCard == nil || !library.isEnabled(cardID) {
                Text("Карточка недоступна. Навык сможет ответить текстом.")
            }
        }
    }

    private var sourcePicker: some View {
        let originalNames = Set(original.uses).union(original.source?.toolNames ?? [])
        let choices = SkillSourceChoice.choices(in: library, including: selectedToolNames.union(originalNames))
        return List {
            Section {
                ForEach(choices) { choice in
                    Toggle(isOn: Binding(
                        get: { !selectedToolNames.isDisjoint(with: choice.toolNames) },
                        set: { setSource(choice, selected: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(choice.title)
                            if let status = choice.status {
                                Text(status).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } footer: {
                Text("Можно выбрать несколько источников. Доступ к ним зависит от настроек SuperGem.")
            }
        }
        .navigationTitle("Источники и инструменты")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func setSource(_ choice: SkillSourceChoice, selected: Bool) {
        if selected {
            draft.uses += choice.toolNames.filter { !draft.uses.contains($0) }
        } else {
            draft.uses.removeAll { choice.toolNames.contains($0) }
            if let source = draft.source, !Set(source.toolNames).isDisjoint(with: choice.toolNames) {
                draft.uses += source.toolNames.filter { !choice.toolNames.contains($0) && !draft.uses.contains($0) }
                draft.source = nil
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
                        if let card = selectedCard, library.isEnabled(card.id) {
                            Label(card.title, systemImage: "rectangle.on.rectangle").font(.caption).foregroundStyle(.secondary)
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

struct SkillSourceChoice: Identifiable {
    let id: String
    let title: String
    let toolNames: [String]
    var status: String?

    @MainActor
    static func choices(in library: SkillLibrary, including selected: Set<String>) -> [Self] {
        let groups = ToolGroup.allCases.map { group in
            Self(id: "group:\(group.rawValue)", title: group.rawValue, toolNames: group.toolNames)
        }
        let native = library.skills.compactMap { skill -> Self? in
            let names = skill.tools.filter {
                $0.native && NativeSkillTools.definitions[$0.name]?.owner == skill.id
            }.map(\.name)
            guard !names.isEmpty else { return nil }
            return Self(id: "skill:\(skill.id)", title: skill.title, toolNames: names,
                        status: library.isEnabled(skill.id) ? nil : "Навык выключен")
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let knownNames = (groups + native).flatMap(\.toolNames)
        let unavailable = selected.subtracting(knownNames).sorted().map { name in
            Self(id: "tool:\(name)", title: name, toolNames: [name], status: "Инструмент недоступен")
        }
        return groups + native + unavailable
    }
}
