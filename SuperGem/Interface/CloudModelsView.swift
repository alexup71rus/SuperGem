import SwiftUI

struct CloudModelsView: View {
    private enum Status {
        case idle, loading, loaded, failed(String)
    }

    private struct RefreshRequest: Equatable {
        let providerRevision: Int
        let attempt: Int
    }

    @ObservedObject var catalog: ModelCatalog
    let onPick: () -> Void
    @State private var query = ""
    @State private var status = Status.idle
    @State private var attempts = 0
    @State private var showingSettings = false
    @FocusState private var searching: Bool

    private var canDiscover: Bool {
        catalog.hasProviderKey || !CloudDiscovery.isOpenAI(catalog.remoteProfile.base)
    }

    private var savedModel: RemoteProfile? {
        let profile = catalog.remoteProfile
        guard !profile.model.isEmpty, CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            return nil
        }
        return profile
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func matches(_ profile: RemoteProfile) -> Bool {
        let words = term.split(whereSeparator: { $0.isWhitespace })
        return words.allSatisfy {
            profile.displayName.localizedStandardContains(String($0)) || profile.model.localizedStandardContains(String($0))
        }
    }

    var body: some View {
        let saved = savedModel
        let showsSaved = saved.map(matches) ?? false
        let models = catalog.cloudModels.filter { $0.model != saved?.model && matches($0) }
        let request = RefreshRequest(providerRevision: catalog.providerRevision, attempt: attempts)
        List {
            if canDiscover {
                catalogControls
            } else {
                connectionSetup
            }
            if showsSaved || !models.isEmpty {
                Section(CloudDiscovery.isOpenAI(catalog.remoteProfile.base) ? "OpenAI" : URL(string: catalog.remoteProfile.base)?.host ?? "Модели сервера") {
                    if let saved, showsSaved { modelRow(saved) }
                    ForEach(models, id: \.model) { profile in modelRow(profile) }
                }
            }
            if canDiscover {
                statusRows(hasResults: !models.isEmpty, showsSaved: showsSaved)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .scrollDismissesKeyboard(.interactively)
        .task(id: request) { await refresh(request) }
        .sheet(isPresented: $showingSettings) { CloudProviderSettings(catalog: catalog) }
    }

    private var connectionSetup: some View {
        Section {
            Button {
                showingSettings = true
            } label: {
                Label("Подключить сервер", systemImage: "server.rack")
            }
            .accessibilityIdentifier("cloudProviderSettings")
        } footer: {
            Text("Добавьте ключ OpenAI или укажите адрес своего сервера, чтобы получить список моделей.")
        }
    }

    private var catalogControls: some View {
        Section {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Поиск моделей", text: $query)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.done)
                    .focused($searching).onSubmit { searching = false }
                    .accessibilityIdentifier("cloudModelSearch")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Очистить поиск")
                }
                Button {
                    searching = false
                    attempts += 1
                } label: {
                    Group {
                        if isLoading { ProgressView() }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .frame(width: 38, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(isLoading)
                .accessibilityLabel("Обновить список моделей")
                .accessibilityIdentifier("refreshCloudModels")
                Button {
                    searching = false
                    showingSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Настройки сервера")
                .accessibilityIdentifier("cloudProviderSettings")
            }
        }
    }

    private var isLoading: Bool {
        if case .loading = status { return true }
        return false
    }

    @ViewBuilder private func statusRows(hasResults: Bool, showsSaved: Bool) -> some View {
        switch status {
        case .idle, .loading: EmptyView()
        case .failed(let message):
            VStack(alignment: .leading, spacing: 5) {
                Label("Список моделей недоступен", systemImage: "exclamationmark.circle")
                    .font(.subheadline.weight(.semibold))
                Text(message).font(.footnote).foregroundStyle(.secondary)
                if !hasResults && savedModel == nil {
                    Text("Модель можно указать вручную в настройках сервера.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        case .loaded:
            if !hasResults && catalog.cloudModels.isEmpty {
                Text("Сервер не вернул модели для чата. Модель можно указать вручную в настройках сервера.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if !hasResults && !showsSaved && !term.isEmpty {
                Text("Совпадений нет").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func modelRow(_ profile: RemoteProfile) -> some View {
        let selected = catalog.isRemote && profile.model == catalog.remoteProfile.model
        let features = ModelFeatures(vision: profile.vision, thinking: profile.thinkingSupport != .none, tools: profile.tools)
        return Button {
            do {
                try catalog.selectRemote(profile)
                onPick()
            } catch {
                catalog.error = error.localizedDescription
            }
        } label: {
            HStack(spacing: 12) {
                Text(profile.displayName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                features
                ModelSelectionMark(selected: selected)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("cloudModel." + profile.model)
        .modelDetails(title: profile.displayName, id: profile.model, features: features)
    }

    private func refresh(_ request: RefreshRequest) async {
        guard canDiscover else {
            status = .idle
            return
        }
        status = .loading
        do {
            try await catalog.refreshCloudModels()
            guard !Task.isCancelled, catalog.providerRevision == request.providerRevision else { return }
            status = .loaded
        } catch {
            guard !Task.isCancelled, catalog.providerRevision == request.providerRevision else { return }
            status = .failed(error.localizedDescription)
        }
    }
}

private struct CloudProviderSettings: View {
    @ObservedObject var catalog: ModelCatalog
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RemoteProfile
    @State private var newKey = ""
    @State private var removeKey = false
    @State private var error: String?

    init(catalog: ModelCatalog) {
        self.catalog = catalog
        _draft = State(initialValue: catalog.remoteProfile)
    }

    private var base: String { draft.base.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var model: String { draft.model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var retainsKey: Bool {
        var profile = draft
        profile.base = base
        guard let endpoint = profile.endpoint else { return false }
        return endpoint == catalog.remoteProfile.endpoint && catalog.hasProviderKey
    }
    private var isOpenAI: Bool { CloudDiscovery.isOpenAI(base) }
    private var baseInput: Binding<String> {
        Binding(get: { draft.base }, set: { value in
            let previous = base
            draft.base = value
            if previous != base {
                newKey = ""
                removeKey = false
                resetModelCapabilities()
            }
        })
    }
    private var modelInput: Binding<String> {
        Binding(get: { draft.model }, set: { value in
            let previous = model
            draft.model = value
            if previous != model { resetModelCapabilities() }
        })
    }

    private var configuredModel: RemoteProfile {
        let saved = catalog.remoteProfile
        if saved.base == base && saved.model == model { return saved }
        return catalog.cloudModels.first { $0.base == base && $0.model == model }
            ?? CloudDiscovery.inferred(base: base, model: model)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Базовый адрес API").font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        TextField("Базовый адрес API", text: baseInput, prompt: Text("https://server.example/v1"))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("cloudProviderBase")
                    }
                    SecureField("API-ключ", text: $newKey,
                                prompt: Text(retainsKey && !removeKey ? "•••••••• (сохранён)" : "API-ключ, если нужен"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(removeKey)
                        .accessibilityIdentifier("cloudProviderKey")
                    if retainsKey && newKey.isEmpty {
                        Toggle("Удалить сохранённый ключ", isOn: $removeKey)
                    }
                } header: {
                    Text("OpenAI-совместимый API")
                } footer: {
                    if retainsKey && !removeKey {
                        Text("Введите ключ, чтобы заменить сохранённый.")
                    } else if catalog.hasProviderKey && !retainsKey {
                        Text("Для нового адреса введите его API-ключ, если сервер его требует.")
                    } else if base.hasPrefix("http://") {
                        Text("Данные передаются по HTTP без шифрования.")
                    }
                }
                Section {
                    TextField("Идентификатор модели", text: modelInput)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("cloudProviderManualModel")
                } header: {
                    Text("Модель вручную")
                } footer: {
                    Text("Укажите точный идентификатор, если модели нет в списке сервера.")
                }
                if !isOpenAI && !model.isEmpty {
                    Section {
                        Toggle("Принимает изображения", isOn: $draft.vision)
                        Toggle("Вызовы инструментов", isOn: $draft.tools)
                        Picker("Рассуждения", selection: $draft.thinkingSupport) {
                            Text("Настраивает сервер").tag(ThinkingSupport.none)
                            Text("Переключатель").tag(ThinkingSupport.toggle)
                            Text("Всегда включены").tag(ThinkingSupport.always)
                            Text("Уровни усилия").tag(ThinkingSupport.effort)
                        }
                    } header: {
                        Text("Возможности ручной модели")
                    } footer: {
                        Text("Выбирайте функции, которые поддерживает указанная модель.")
                    }
                }
            }
            .navigationTitle("Настройки сервера")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить", action: save)
                        .disabled(base.isEmpty)
                        .accessibilityIdentifier("saveCloudProvider")
                }
            }
            .alert("Не удалось сохранить", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("Закрыть") { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    private func resetModelCapabilities() {
        let profile = configuredModel
        draft.vision = profile.vision
        draft.tools = profile.tools
        draft.thinkingSupport = profile.thinkingSupport
    }

    private func save() {
        var profile = configuredModel
        if !isOpenAI && !model.isEmpty {
            profile.vision = draft.vision
            profile.tools = draft.tools
            if profile.thinkingSupport != draft.thinkingSupport {
                profile.thinkingSupport = draft.thinkingSupport
                profile.reasoning = .automatic
                profile.supportedEfforts = nil
            }
        }
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try catalog.saveProvider(profile, newKey: removeKey ? "" : (key.isEmpty ? nil : key))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
