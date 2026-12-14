import SwiftUI

struct ModelsView: View {
    private enum Source: String, CaseIterable {
        case local = "На iPhone"
        case search = "Поиск"
        case remote = "Сервер"
    }

    @ObservedObject var catalog: ModelCatalog
    @Environment(\.dismiss) private var dismiss
    @State private var section = Source.local
    @State private var removing: ModelFile?
    @State private var profile = RemoteProfile.load()
    @State private var key = ToolSecrets.get("chatProvider") ?? ""
    @State private var query = ""
    @State private var repos: [String] = []
    @State private var busy = false
    @State private var searched = false
    @State private var searchID: UUID?
    @State private var searchError: String?
    @FocusState private var searching: Bool

    var body: some View {
        NavigationStack {
            List {
                Picker("Источник", selection: $section) {
                    ForEach(Source.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                ModelTransfers(catalog: catalog)
                switch section {
                case .local: local
                case .search: search
                case .remote: external
                }
            }
            .navigationTitle("Модели")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .alert("Не удалось выполнить", isPresented: Binding(
                get: { catalog.error != nil }, set: { if !$0 { catalog.error = nil } }
            )) {
                Button("Закрыть") { catalog.error = nil }
            } message: { Text(catalog.error ?? "") }
            .confirmationDialog("Удалить модель с iPhone?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { file in
                Button("Удалить \(file.formattedInstalledSize)", role: .destructive) { catalog.remove(file) }
            }
            .task(id: searchID) {
                guard let id = searchID else { return }
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    let found = try await HuggingFace.search(term)
                    guard searchID == id, !Task.isCancelled else { return }
                    repos = found
                } catch {
                    guard searchID == id, !Task.isCancelled else { return }
                    searchError = error.localizedDescription
                }
                busy = false
                searched = true
            }
        }
        .onAppear { if catalog.isRemote { section = .remote } }
    }

    @ViewBuilder private var local: some View {
        let featured = ModelFile.featured.filter(\.isPriority)
        let featuredIDs = Set(featured.map(\.id))
        let installedIDs = Set(catalog.installed.map(\.id))
        Section("Для iPhone") {
            ForEach(featured) { file in
                if installedIDs.contains(file.id) { installedRow(file) }
                else { ModelDownload(file: file, catalog: catalog) }
            }
        }
        let others = catalog.installed.filter { !featuredIDs.contains($0.id) }
        if !others.isEmpty {
            Section("Другие загруженные") {
                ForEach(others) { file in installedRow(file) }
            }
        }
        let available = ModelFile.featured.filter { !featuredIDs.contains($0.id) && !installedIDs.contains($0.id) }
        if !available.isEmpty {
            Section {
                ForEach(available) { file in ModelDownload(file: file, catalog: catalog) }
            } header: { Text("Другие модели") }
            footer: {
                Text("Модели работают на iPhone. Загрузка требует интернета. Большим моделям может не хватить оперативной памяти.")
            }
        }
    }

    private func installedRow(_ file: ModelFile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { catalog.selection = file.id; dismiss() } label: {
                HStack(spacing: 12) {
                    ModelLabel(file: file, capabilities: catalog.installedCapabilities(file), installed: true)
                    Spacer(minLength: 0)
                    Image(systemName: file.id == catalog.selection ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(file.id == catalog.selection ? Color.indigo : .secondary)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(file.id == catalog.selection ? .isSelected : [])
            if file.projectorURL == nil, let size = file.formattedProjectorSize,
               !catalog.paused.contains(where: { $0.id == file.id }) {
                Button { catalog.download(file) } label: {
                    Label("Скачать модуль зрения · " + size, systemImage: "photo.badge.arrow.down")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .disabled(catalog.downloading != nil)
            }
        }
        .swipeActions {
            if catalog.downloading == nil {
                Button("Удалить", systemImage: "trash", role: .destructive) { removing = file }
            }
        }
    }

    @ViewBuilder private var search: some View {
        Section {
            HStack {
                TextField("Название или автор/репозиторий", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                    .focused($searching).onSubmit(find)
                Button(action: find) { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("Искать на Hugging Face")
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("Hugging Face")
        } footer: {
            Text("Поиск по открытым репозиториям GGUF. Для чата выбирайте Instruct или IT. Вариант Q4_K_M обычно легче запустить на iPhone.")
        }
        if busy { ProgressView("Ищем модели…") }
        if let searchError { Text(searchError).foregroundStyle(.secondary) }
        else if searched && !busy && repos.isEmpty { Text("Совпадений нет").foregroundStyle(.secondary) }
        if !repos.isEmpty {
            Section("Репозитории") {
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
        searchID = UUID()
    }

    @ViewBuilder private var external: some View {
        Section {
            TextField("https://server.example/v1", text: $profile.base).keyboardType(.URL)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onChange(of: profile.base) { _, value in
                    if value != RemoteProfile.load().base { key = "" }
                }
            TextField("Имя модели", text: $profile.model).autocorrectionDisabled().textInputAutocapitalization(.never)
            SecureField("API-ключ, если нужен", text: $key).autocorrectionDisabled().textInputAutocapitalization(.never)
        } header: { Text("OpenAI Chat Completions") }
        footer: { Text("Укажите базовый адрес API. Ключ хранится в Связке ключей. Для HTTP в локальной сети данные передаются без шифрования.") }
        Section {
            Toggle("Вызовы инструментов", isOn: $profile.tools)
            Toggle("Передавать изображения", isOn: $profile.vision)
            Picker("Управление рассуждениями", selection: $profile.thinkingSupport) {
                Text("Настраивает сервер").tag(ThinkingSupport.none)
                Text("Переключатель").tag(ThinkingSupport.toggle)
                Text("Уровни усилия").tag(ThinkingSupport.effort)
            }
        } footer: {
            Text("Выбирайте способ, который поддерживает сервер. Для переключателя он должен понимать chat_template_kwargs, для уровней — reasoning_effort.")
        }
        Section {
            Button("Сохранить и выбрать") {
                profile.base = profile.base.trimmingCharacters(in: .whitespacesAndNewlines)
                profile.model = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    try profile.save(key: key.trimmingCharacters(in: .whitespacesAndNewlines))
                    catalog.selection = ModelCatalog.remote
                    dismiss()
                } catch { catalog.error = error.localizedDescription }
            }
        } footer: { Text("Провайдер получит новые сообщения, вложения и результаты инструментов.") }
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
                if let installed = catalog.installed.first(where: { $0.id == file.id }) {
                    VStack(alignment: .leading, spacing: 8) {
                        Button { catalog.selection = installed.id; onPick() } label: {
                            ModelLabel(file: installed, capabilities: catalog.installedCapabilities(installed), installed: true)
                        }.buttonStyle(.plain)
                        let visionBundle = installed.projector == nil ? file : installed
                        if visionBundle.projectorURL == nil, let size = visionBundle.formattedProjectorSize,
                           !catalog.paused.contains(where: { $0.id == visionBundle.id }) {
                            Button { catalog.download(visionBundle) } label: {
                                Label("Скачать модуль зрения · " + size, systemImage: "photo.badge.arrow.down")
                                    .font(.subheadline)
                            }.buttonStyle(.borderless).disabled(catalog.downloading != nil)
                        }
                    }
                } else {
                    ModelDownload(file: file, catalog: catalog)
                }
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

private struct ModelLabel: View {
    let file: ModelFile
    var capabilities: ModelCapabilities? = nil
    var installed = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(file.title).font(.body.weight(.medium)).lineLimit(3)
            Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            if file.isGemmaE2BQuality {
                Text("Рекомендуем для диалогов на русском")
                    .font(.caption.weight(.medium)).foregroundStyle(.indigo)
            }
            if vision || reasoning {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { chips }.fixedSize()
                    VStack(alignment: .leading, spacing: 5) { chips }
                }
            }
        }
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

    @ViewBuilder private var chips: some View {
        if vision { badge("Зрение", symbol: "eye", tint: .blue) }
        if reasoning { badge("Рассуждения", symbol: "brain.head.profile", tint: .indigo) }
    }

    private func badge(_ title: String, symbol: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(title)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(tint.mix(with: scheme == .dark ? .white : .black, by: scheme == .dark ? 0.32 : 0.25))
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(tint.opacity(0.13), in: Capsule())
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
            Spacer(minLength: 2)
            if !catalog.paused.contains(where: { $0.id == file.id }) {
                Button { catalog.download(file) } label: { Image(systemName: "arrow.down.circle").font(.title2) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Скачать " + file.displayName)
                    .disabled(catalog.downloading != nil || exceedsMemory)
            }
        }.padding(.vertical, 4)
    }
}
