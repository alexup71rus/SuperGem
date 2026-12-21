import SwiftUI

struct ModelsView: View {
    private enum Source: String, CaseIterable {
        case local = "На iPhone"
        case cloud = "Облако"
        case download = "Загрузка"
    }

    private struct SearchRequest: Equatable {
        let id = UUID()
        let term: String
    }

    private enum Removal {
        case model(ModelFile)
        case all

        var title: String {
            switch self {
            case .model: "Удалить модель с iPhone?"
            case .all: "Удалить все модели с iPhone?"
            }
        }
    }

    @ObservedObject var catalog: ModelCatalog
    @Environment(\.dismiss) private var dismiss
    @State private var section: Source
    @State private var removing: Removal?
    @State private var query = ""
    @State private var repos: [String] = []
    @State private var busy = false
    @State private var searchRequest: SearchRequest?
    @State private var searchError: String?
    @FocusState private var searching: Bool

    init(catalog: ModelCatalog) {
        self.catalog = catalog
        _section = State(initialValue: catalog.isRemote ? .cloud : .local)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Источник модели", selection: $section) {
                    ForEach(Source.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("modelSourcePicker")
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 4)

                switch section {
                case .local: local
                case .cloud: CloudModelsView(catalog: catalog, onPick: { dismiss() })
                case .download: downloads
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Модели")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .alert("Не удалось выполнить", isPresented: Binding(
                get: { catalog.error != nil }, set: { if !$0 { catalog.error = nil } }
            )) {
                Button("Закрыть") { catalog.error = nil }
            } message: { Text(catalog.error ?? "") }
            .confirmationDialog(removing?.title ?? "", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), titleVisibility: .visible, presenting: removing) { action in
                switch action {
                case .model(let file):
                    Button("Удалить \(file.formattedInstalledSize)", role: .destructive) { catalog.remove(file) }
                case .all:
                    Button("Удалить все модели", role: .destructive) { catalog.removeAllModels() }
                }
            } message: { action in
                if case .all = action {
                    Text("Модели, модули зрения, их кэш и незавершённые загрузки удалятся с iPhone. Чаты, LoRA и облачные настройки сохранятся.")
                }
            }
            .task(id: searchRequest?.id) { await searchRepositories() }
        }
    }

    private var local: some View {
        List {
            if !catalog.installed.isEmpty {
                Section("Загруженные модели") {
                    ForEach(catalog.installed) { file in installedRow(file) }
                }
            } else if catalog.downloading == nil && catalog.paused.isEmpty {
                Section {
                    ContentUnavailableView(
                        "Моделей на iPhone пока нет",
                        systemImage: "iphone",
                        description: Text("Загрузите модель, чтобы общаться без интернета.")
                    )
                    .listRowBackground(Color.clear)
                }
            }
            ModelTransfers(catalog: catalog)
            Section {
                ClearLibraryButton(title: "Удалить все модели", available: catalog.hasModelDownloads && catalog.downloading == nil) {
                    removing = .all
                }
                .accessibilityIdentifier("removeAllModels")
            }
        }
        .listStyle(.insetGrouped)
    }

    private func installedRow(_ file: ModelFile) -> some View {
        let selected = file.id == catalog.selection
        return VStack(alignment: .leading, spacing: 10) {
            Button { catalog.selection = file.id; dismiss() } label: {
                HStack(spacing: 12) {
                    ModelLabel(file: file, capabilities: catalog.installedCapabilities(file), installed: true)
                    ModelSelectionMark(selected: selected)
                }
                .padding(.vertical, 4)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("localModel." + file.id)
            ProjectorDownload(file: file, catalog: catalog)
        }
        .swipeActions {
            if catalog.downloading == nil {
                Button("Удалить", systemImage: "trash", role: .destructive) { removing = .model(file) }
            }
        }
    }

    private var downloads: some View {
        List {
            searchField
            ModelTransfers(catalog: catalog)
            if searchRequest != nil {
                searchResults
            } else {
                featuredDownloads
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
    }

    private var searchField: some View {
        Section {
            HStack(spacing: 12) {
                TextField("Название или автор/репозиторий", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                    .focused($searching).onSubmit(find)
                    .accessibilityIdentifier("huggingFaceModelQuery")
                    .onChange(of: query) { _, value in
                        if value.isEmpty { clearSearch() }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        clearSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Очистить поиск")
                }
                Button(action: find) { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Искать на Hugging Face")
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("Поиск на Hugging Face")
        } footer: {
            if searchRequest != nil {
                Text("Для чата выбирайте Instruct или IT. Вариант Q4_K_M обычно легче запустить на iPhone.")
            }
        }
    }

    @ViewBuilder private var featuredDownloads: some View {
        let recommended = catalog.recommendations
        let shown = Set(recommended.map(\.id))
        Section("Рекомендуемые") {
            ForEach(recommended) { file in
                CatalogModelRow(file: file, catalog: catalog) { dismiss() }
            }
        }
        Section {
            DisclosureGroup("Другие модели и форматы") {
                ForEach(ModelFile.featured.filter { !shown.contains($0.id) }) { file in
                    CatalogModelRow(file: file, catalog: catalog) { dismiss() }
                }
            }
        } footer: {
            Text("Большим моделям может не хватить оперативной памяти iPhone.")
        }
    }

    @ViewBuilder private var searchResults: some View {
        if busy {
            ProgressView("Ищем модели…")
        } else if let searchError {
            Text(searchError).foregroundStyle(.secondary)
        } else if repos.isEmpty {
            Text("Совпадений нет").foregroundStyle(.secondary)
        } else {
            Section("Репозитории GGUF") {
                ForEach(repos, id: \.self) { repo in
                    NavigationLink { RepositoryView(repo: repo, catalog: catalog, onPick: { dismiss() }) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(repo.split(separator: "/").last ?? "")).font(.body)
                            if let owner = repo.split(separator: "/").first {
                                Text(String(owner)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func find() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        searching = false
        busy = true
        repos = []
        searchError = nil
        searchRequest = SearchRequest(term: term)
    }

    private func clearSearch() {
        searchRequest = nil
        busy = false
        repos = []
        searchError = nil
    }

    private func searchRepositories() async {
        guard let request = searchRequest else { return }
        do {
            let found = try await HuggingFace.search(request.term)
            guard request == searchRequest, !Task.isCancelled else { return }
            repos = found
        } catch {
            guard request == searchRequest, !Task.isCancelled else { return }
            searchError = error.localizedDescription
        }
        busy = false
    }
}

private struct RepositoryView: View {
    let repo: String
    @ObservedObject var catalog: ModelCatalog
    let onPick: () -> Void
    @State private var files = [ModelFile]()
    @State private var message = ""
    @State private var request = UUID()

    var body: some View {
        List {
            Section {
                Link(repo, destination: URL(string: "https://huggingface.co")!.appending(path: repo))
            } footer: {
                Text("Проверьте лицензию и требования к оперативной памяти на странице модели.")
            }
            ModelTransfers(catalog: catalog)
            if files.isEmpty {
                if message.isEmpty { ProgressView("Загружаем список…") }
                else {
                    Text(message).foregroundStyle(.secondary)
                    Button("Обновить список") { message = ""; request = UUID() }
                }
            }
            ForEach(files) { file in
                CatalogModelRow(file: file, catalog: catalog, onPick: onPick)
            }
        }
        .navigationTitle("Файлы GGUF").navigationBarTitleDisplayMode(.inline)
        .alert("Не удалось выполнить", isPresented: Binding(
            get: { catalog.error != nil }, set: { if !$0 { catalog.error = nil } }
        )) {
            Button("Закрыть") { catalog.error = nil }
        } message: { Text(catalog.error ?? "") }
        .task(id: request) {
            do {
                files = try await HuggingFace.files(repo)
                if files.isEmpty { message = "В репозитории нет подходящих однофайловых моделей." }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}

private struct CatalogModelRow: View {
    let file: ModelFile
    @ObservedObject var catalog: ModelCatalog
    let onPick: () -> Void

    var body: some View {
        if let installed = catalog.installed.first(where: { $0.id == file.id }) {
            let selected = catalog.selection == installed.id
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    if !selected { catalog.selection = installed.id }
                    onPick()
                } label: {
                    ModelLabel(file: installed, capabilities: catalog.installedCapabilities(installed),
                               installed: true, showDownloadStatus: true)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("downloadedModel." + installed.id)
                ProjectorDownload(file: file, catalog: catalog)
            }
            .padding(.vertical, 4)
        } else {
            ModelDownload(file: file, catalog: catalog)
        }
    }
}

private struct ProjectorDownload: View {
    let file: ModelFile
    @ObservedObject var catalog: ModelCatalog

    var body: some View {
        if let bundle = catalog.missingProjector(for: file), let size = bundle.formattedProjectorSize {
            Button { catalog.download(bundle) } label: {
                Label("Скачать модуль зрения · " + size, systemImage: "photo.badge.arrow.down")
                    .font(.subheadline)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("downloadProjector." + bundle.id)
            .disabled(catalog.downloading != nil)
        }
    }
}

private struct ModelLabel: View {
    let file: ModelFile
    var capabilities: ModelCapabilities? = nil
    var installed = false
    var showDownloadStatus = false

    var body: some View {
        let features = ModelFeatures(vision: vision, thinking: reasoning, tools: false)
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text(file.title).font(.body.weight(.medium)).lineLimit(3)
                Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                if showDownloadStatus {
                    Label("Скачано", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(.green)
                }
            }
            Spacer(minLength: 0)
            features
        }
        .contentShape(Rectangle())
        .modelDetails(title: file.title, id: file.file, features: features)
    }

    private var details: [String] {
        var result = [installed ? file.formattedInstalledSize : file.formattedSize, file.isLiteRT ? "LiteRT-LM" : "GGUF"]
        if let quant = ["Q4_K_M", "Q4_K_S", "Q8_0"].first(where: { file.file.localizedCaseInsensitiveContains($0) }) {
            result.append(quant)
        }
        return result
    }

    private var vision: Bool {
        installed ? capabilities?.vision == true : file.isLiteRT || file.projector != nil
    }

    private var reasoning: Bool {
        if installed { return (capabilities?.thinking ?? .none) != .none }
        return ModelFile.featured.contains { $0.id == file.id && [.lfm3, .gemma4, .qwen3, .qwen35].contains($0.family) }
    }
}

struct ModelFeatures: View {
    let vision: Bool
    let thinking: Bool
    let tools: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            if vision { icon("Зрение", symbol: "eye", tint: .blue) }
            if thinking { icon("Рассуждения", symbol: "brain.head.profile", tint: .indigo) }
            if tools { icon("Инструменты", symbol: "wrench.and.screwdriver", tint: .teal) }
        }.fixedSize()
    }

    private func icon(_ title: String, symbol: String, tint: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(tint.mix(with: scheme == .dark ? .white : .black, by: scheme == .dark ? 0.32 : 0.25))
            .frame(width: 26, height: 26)
            .background(tint.opacity(0.13), in: Circle())
            .accessibilityLabel(title)
    }

    @ViewBuilder var legend: some View {
        if vision { Label("Зрение", systemImage: "eye").foregroundStyle(.blue) }
        if thinking { Label("Рассуждения", systemImage: "brain.head.profile").foregroundStyle(.indigo) }
        if tools { Label("Инструменты", systemImage: "wrench.and.screwdriver").foregroundStyle(.teal) }
    }
}

extension View {
    func modelDetails(title: String, id: String, features: ModelFeatures) -> some View {
        contextMenu {
            Button("Скопировать идентификатор", systemImage: "doc.on.doc") { UIPasteboard.general.string = id }
        } preview: {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                if title != id { Text(id).font(.caption).foregroundStyle(.secondary) }
                features.legend
            }
            .padding(20)
            .frame(idealWidth: 280, maxWidth: 310, alignment: .leading)
        }
    }
}

struct ModelSelectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .foregroundStyle(selected ? Color.indigo : Color.secondary)
            .accessibilityHidden(true)
    }
}

struct DownloadControls: View {
    enum Action: String {
        case pause = "Пауза"
        case resume = "Продолжить"
        case restart = "Скачать заново"

        var symbol: String {
            switch self {
            case .pause: "pause.fill"
            case .resume: "play.fill"
            case .restart: "arrow.clockwise"
            }
        }
    }

    let action: Action?
    var actionEnabled = true
    let perform: () -> Void
    let discard: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stack = typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        stack {
            if let action {
                Button(action: perform) {
                    label(action.rawValue, symbol: action.symbol)
                }
                .disabled(!actionEnabled)
                .tint(.blue)
            }
            if let discard {
                let paused = action == .resume || action == .restart
                Button(role: .destructive, action: discard) {
                    label(paused ? "Удалить" : "Отменить", symbol: paused ? "trash" : "xmark")
                }
                .tint(.red)
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 12))
        .padding(.top, 4)
    }

    private func label(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).imageScale(.small).accessibilityHidden(true)
            Text(title).multilineTextAlignment(.center)
        }
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: 30)
    }
}

private struct ModelTransfers: View {
    @ObservedObject var catalog: ModelCatalog
    @State private var removing: PausedModelDownload?

    var body: some View {
        if let file = catalog.downloading { TransferSection(file: file, catalog: catalog) }
        let paused = catalog.paused.filter { $0.id != catalog.downloading?.id }
        if !paused.isEmpty {
            Section("Незавершённые загрузки") {
                ForEach(paused) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.model.displayName).font(.subheadline.weight(.semibold))
                        Text("Сохранено " + item.formattedBytes).font(.caption).foregroundStyle(.secondary)
                        DownloadControls(action: .resume, actionEnabled: catalog.downloading == nil,
                                         perform: { catalog.download(item.model) }, discard: { removing = item })
                    }
                }
            }
            .confirmationDialog("Удалить незавершённую загрузку?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), titleVisibility: .visible, presenting: removing) { item in
                Button("Удалить " + item.formattedBytes, role: .destructive) { catalog.deletePartial(item.model) }
            }
        }
    }
}

private struct TransferSection: View {
    let file: ModelFile
    @ObservedObject var catalog: ModelCatalog
    @State private var cancelling = false

    var body: some View {
        Section("Загрузка") {
            VStack(alignment: .leading, spacing: 8) {
                Text(file.displayName).font(.subheadline.weight(.semibold))
                ProgressView(value: catalog.progress)
                HStack {
                    let prefix = catalog.isVerifying ? "Проверка" : "Загрузка"
                    if catalog.isCancelling { Text("Отменяем…") }
                    else if catalog.isPausing { Text("Приостанавливаем…") }
                    else { Text(catalog.transferPart.isEmpty ? prefix : prefix + " · " + catalog.transferPart) }
                    Spacer(minLength: 4)
                    Text(catalog.formattedProgress).monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary)
                DownloadControls(action: .pause, perform: { catalog.pause() }, discard: { cancelling = true })
                    .disabled(catalog.isCancelling || catalog.isPausing)
            }
        }
        .confirmationDialog("Отменить загрузку?", isPresented: $cancelling, titleVisibility: .visible) {
            Button("Отменить загрузку и удалить файлы", role: .destructive) { catalog.cancel() }
        } message: { Text("Сохранённые части этой загрузки будут удалены.") }
    }
}

private struct ModelDownload: View {
    let file: ModelFile
    @ObservedObject var catalog: ModelCatalog

    var body: some View {
        let assetBytes = file.size + (file.projector?.size ?? 0)
        let exceedsMemory = assetBytes > Int64(ProcessInfo.processInfo.physicalMemory)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                ModelLabel(file: file)
                if exceedsMemory {
                    Text("Больше оперативной памяти устройства").font(.caption).foregroundStyle(.secondary)
                }
            }
            if catalog.downloading?.id != file.id && !catalog.paused.contains(where: { $0.id == file.id }) {
                Button { catalog.download(file) } label: { Image(systemName: "arrow.down.circle").font(.title2) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Скачать " + file.displayName)
                    .disabled(catalog.downloading != nil || exceedsMemory)
            }
        }.padding(.vertical, 4)
    }
}
