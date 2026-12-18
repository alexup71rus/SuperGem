import SwiftUI

struct ModelsPage: View {
    private enum Section: String, CaseIterable {
        case catalog = "Каталог"
        case installed = "На Mac"
    }

    private struct SearchRequest: Equatable {
        enum Target: Equatable {
            case name(String)
            case repository(String)
        }

        let id = UUID()
        let target: Target
    }

    private enum SearchResult {
        case recommended
        case loading
        case repositories([String])
        case files(repository: String, [ModelFile])
        case failure(String)
    }

    @Environment(StudioState.self) private var state
    @State private var section = Section.catalog
    @State private var query = ""
    @State private var request: SearchRequest?
    @State private var result = SearchResult.recommended
    @State private var previousMatches: [String]?
    @State private var trainingOnly = false
    @State private var maximumGB: Int64 = 0

    var body: some View {
        VStack(spacing: 0) {
            BlockHeader("Модели") {
                Picker("Раздел моделей", selection: $section) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.large)
                .accessibilityIdentifier("studioModelSection")
                Button { openModels() } label: { Label("Подключить GGUF…", systemImage: "plus") }
                    .controlSize(.large).disabled(state.run.busy)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if section == .catalog { searchBar }
                    filterBar
                    transfers
                    switch section {
                    case .catalog: catalog
                    case .installed: installedModels
                    }
                }
                .frame(maxWidth: 820)
                .padding(.horizontal, 26).padding(.vertical, 19)
                .frame(maxWidth: .infinity)
            }
        }
        .task(id: request?.id) { await loadSearch() }
        .onAppear { state.detectAttachedWeights() }
        .dropDestination(for: URL.self) { files, _ in
            guard !files.isEmpty, !state.run.busy else { return false }
            state.addModels(files)
            section = .installed
            return true
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            if let previousMatches {
                Button {
                    request = nil
                    result = .repositories(previousMatches)
                    self.previousMatches = nil
                } label: { Image(systemName: "chevron.left") }.smallIcon("К результатам поиска")
            }
            StudioSearch(text: $query, placeholder: "Название модели или ссылка на Hugging Face")
                .onSubmit(find)
                .accessibilityIdentifier("studioModelQuery")
                .onChange(of: query) { _, value in
                    if value.clean.isEmpty {
                        request = nil
                        result = .recommended
                        previousMatches = nil
                    }
                }
            Button("Найти") { find() }.disabled(query.clean.isEmpty)
                .accessibilityLabel("Найти на Hugging Face")
        }
    }

    private var filterBar: some View {
        HStack(spacing: 16) {
            Toggle("Для обучения LoRA", isOn: $trainingOnly).toggleStyle(.checkbox)
                .help("В каталоге отбор по семейству. Точная совместимость проверяется при подключении GGUF.")
            if case .repositories = result, section == .catalog {
                Text("Размеры доступны внутри репозитория").muted()
            } else {
                Picker("Размер файла", selection: $maximumGB) {
                    Text("Любой размер").tag(Int64(0))
                    ForEach([1, 2, 4, 8, 16] as [Int64], id: \.self) { Text("До \($0) ГБ").tag($0) }
                }.labelsHidden().frame(width: 149)
            }
            Spacer()
            if trainingOnly || maximumGB > 0 {
                Button("Сбросить фильтры") { trainingOnly = false; maximumGB = 0 }.buttonStyle(.link)
            }
        }
    }

    private func fits(_ bytes: Int64) -> Bool { maximumGB == 0 || bytes <= maximumGB * 1_000_000_000 }

    private func matches(_ file: ModelFile) -> Bool {
        guard fits(file.size) else { return false }
        if !trainingOnly { return true }
        if let model = state.installed(file) { return model.canTrain }
        return !file.isLiteRT && trainingCandidate(file.family, name: file.file)
    }

    private func trainingCandidate(_ family: ModelFamily, name: String) -> Bool {
        let label = name.lowercased()
        return family.supportsStudioAdapter && !label.contains("moe") &&
            label.range(of: #"-a\d+([.]\d+)?b\b"#, options: .regularExpression) == nil
    }

    @ViewBuilder private var catalog: some View {
        switch result {
        case .recommended:
            let files = ModelFile.featured.filter(matches)
            Text("Для обучения нужен GGUF. Поддержка Qwen 3 и 3.5, Gemma 3 и 4 экспериментальная. Модуль зрения не загружается.")
                .muted()
            if files.isEmpty { Text("Нет моделей с такими фильтрами.").muted() }
            modelGroup("Рекомендуемые", files: files.filter(\.isPriority))
            modelGroup("Другие модели", files: files.filter { !$0.isPriority })
        case .loading:
            ProgressView("Получаем список с Hugging Face…").controlSize(.small).padding(.vertical, 12)
        case .repositories(let repositories):
            let visible = repositories.filter { !trainingOnly || trainingCandidate(ModelFile.guess($0), name: $0) }
            if repositories.isEmpty {
                Text("Модели не найдены. Попробуйте другое название или ссылку на репозиторий.").muted()
            } else if visible.isEmpty {
                Text("Подходящих семейств нет. Сбросьте фильтр или уточните запрос.").muted()
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(visible, id: \.self) { repo in
                        Button {
                            previousMatches = repositories
                            startSearch(.repository(repo))
                        } label: {
                            HStack {
                                Text(repo).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle()).padding(.vertical, 8)
                        }.buttonStyle(.plain)
                        if repo != visible.last { Divider() }
                    }
                }.panel(14)
            }
        case .files(let repository, let files):
            HStack {
                Text(repository).heading().textSelection(.enabled).truncationMode(.middle).lineLimit(1)
                Spacer()
                if let url = URL(string: "https://huggingface.co")?.appending(path: repository) {
                    Link(destination: url) { Label("На Hugging Face", systemImage: "arrow.up.right.square") }
                }
            }
            let visible = files.filter(matches)
            if files.isEmpty {
                Text("В этом репозитории нет однофайловых моделей GGUF.").muted()
            } else if visible.isEmpty {
                Text("В этом репозитории нет файлов с такими фильтрами.").muted()
            } else {
                LazyVStack(spacing: 8) { ForEach(visible) { downloadRow($0) } }
            }
        case .failure(let message):
            HStack {
                Label(message, systemImage: "exclamationmark.triangle").muted()
                Spacer()
                if let target = request?.target {
                    Button("Повторить") { startSearch(target) }
                }
            }.panel(14)
        }
    }

    @ViewBuilder private func modelGroup(_ title: String, files: [ModelFile]) -> some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).heading()
                LazyVStack(spacing: 8) { ForEach(files) { downloadRow($0) } }
            }
        }
    }

    private func downloadRow(_ file: ModelFile) -> some View {
        let installed = state.installed(file)
        let format = file.weight.format.title
        return HStack(spacing: 12) {
            modelText(file.displayName, details: "\(format) · \(file.formattedWeightSize) · \(catalogUse(file, installed: installed))", filename: file.file)
            Spacer(minLength: 4)
            if let installed, installed.canTrain && state.index.currentModel != installed.id {
                Button("Выбрать для обучения") { state.chooseModel(installed) }.disabled(state.run.busy)
            } else if installed?.available == true {
                Label("На Mac", systemImage: "checkmark.circle").foregroundStyle(Color.success).fixedSize()
            } else if state.checkingLocalCopy(of: file) {
                Text("Проверка на Mac…").foregroundStyle(.secondary).fixedSize()
            } else if state.downloads.current?.id == file.id {
                Text("Загружается").foregroundStyle(.secondary).fixedSize()
            } else if state.downloads.paused.contains(where: { $0.id == file.id }) {
                Text("На паузе").foregroundStyle(.secondary).fixedSize()
            } else {
                let downloaded = state.downloads.localFile(file) != nil
                Button(downloaded ? "Добавить в список" : "Скачать") { download(file) }
                    .disabled(state.downloads.current != nil || state.run.busy)
                    .accessibilityLabel((downloaded ? "Добавить в список " : "Скачать ") + file.displayName)
            }
        }.panel(12)
    }

    private var installedModels: some View {
        let visible = state.index.models.filter { (!trainingOnly || $0.canTrain) && fits($0.bytes) }
        return VStack(alignment: .leading, spacing: 8) {
            if state.index.models.isEmpty {
                EmptyPanel("externaldrive", "На Mac пока нет моделей", "Скачайте модель из каталога или перетащите сюда файл GGUF.") {
                    Button("Открыть каталог") { section = .catalog }.mainAction()
                }
            } else if visible.isEmpty {
                Text("Нет моделей с такими фильтрами.").muted()
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(visible) { model in installedRow(model) }
                }
            }
        }.frame(maxWidth: .infinity)
    }

    private func installedRow(_ model: ModelReference) -> some View {
        let selected = state.index.currentModel == model.id
        let format = model.url.pathExtension.lowercased() == "litertlm" ? "LiteRT-LM" : "GGUF"
        let available = model.available
        let use = available ? installedUse(model) : "Файл недоступен"
        return HStack(spacing: 12) {
            modelText(model.label, details: "\(format) · \(model.size) · \(use)", filename: model.id.shortPath)
            Spacer(minLength: 4)
            if selected && available && model.canTrain {
                Label("Базовая модель", systemImage: "checkmark.circle.fill").foregroundStyle(Color.brand).fixedSize()
            } else if available && model.canTrain {
                Button("Выбрать для обучения") { state.chooseModel(model) }.disabled(state.run.busy)
                    .accessibilityLabel("Выбрать для обучения " + model.label)
            }
            Menu {
                Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.url]) }
                    .disabled(!available)
                if model.managed {
                    Button("Переместить в корзину…", role: .destructive) { state.forget(model) }
                } else {
                    Button("Убрать из списка") { state.forget(model) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden).fixedSize().accessibilityLabel("Действия с моделью " + model.label)
                .disabled(state.run.busy)
        }.panel(12)
    }

    private func modelText(_ title: String, details: String, filename: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.semibold).lineLimit(2)
            Text(details).font(.callout).foregroundStyle(.secondary)
            Text(filename).font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(filename)
        }
    }

    @ViewBuilder private var transfers: some View {
        if let file = state.downloads.current {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(file.displayName).heading().lineLimit(1)
                    Spacer()
                    Text(state.downloads.verifying ? "Проверка файла" : "Загрузка")
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: state.downloads.progress).accessibilityLabel("Ход загрузки")
                HStack {
                    Text(state.downloads.progress, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Пауза") { state.downloads.pause() }.disabled(state.downloads.verifying)
                    Button("Отменить…", role: .destructive) {
                        if confirm("Отменить загрузку?", "Studio удалит сохранённую часть этой загрузки.", action: "Отменить загрузку") {
                            state.downloads.cancel()
                        }
                    }
                }
            }.panel(14)
        }
        ForEach(state.downloads.paused.filter { $0.id != state.downloads.current?.id }) { item in
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.model.displayName).heading().lineLimit(1)
                    Text("Сохранено " + item.formattedBytes + " · На паузе").muted()
                }
                Spacer()
                Button("Продолжить") { download(item.model) }.disabled(state.downloads.current != nil || state.run.busy)
                Button(role: .destructive) {
                    if confirm("Удалить незавершённую загрузку?", "Studio удалит сохранённую часть файла.") {
                        state.downloads.discard(item)
                    }
                } label: { Image(systemName: "trash") }.smallIcon("Удалить незавершённую загрузку")
            }.panel(14)
        }
        if let error = state.downloads.error {
            Label(error, systemImage: "exclamationmark.triangle").muted().textSelection(.enabled).panel(14)
        }
    }

    private func installedUse(_ model: ModelReference) -> String {
        if model.canTrain { return model.isExperimental ? "LoRA · экспериментально" : "Обучение LoRA" }
        return model.url.pathExtension.lowercased() == "litertlm" ? "Файл для iPhone" : "Только файл"
    }

    private func catalogUse(_ file: ModelFile, installed: ModelReference?) -> String {
        if let installed, installed.available { return installedUse(installed) }
        if file.isLiteRT { return "Файл для iPhone" }
        guard file.family != .auto else { return "Проверка совместимости после загрузки" }
        guard trainingCandidate(file.family, name: file.file) else { return "Только файл" }
        return [.lfm, .lfm3].contains(file.family) ? "Проверка для LoRA после загрузки" : "LoRA · экспериментально"
    }

    private func download(_ file: ModelFile) {
        var weights = file
        weights.projector = nil
        state.download(weights)
    }

    private func openModels() {
        let models = state.index.models
        let selected = state.index.currentModel
        state.openModels()
        if models != state.index.models || selected != state.index.currentModel {
            section = .installed
        }
    }

    private func find() {
        let term = query.clean
        guard !term.isEmpty else { return }
        previousMatches = nil
        if let repository = repositoryID(term) {
            startSearch(.repository(repository))
        } else if term.contains("://") || term.hasPrefix("huggingface.co/") || term.hasPrefix("www.huggingface.co/") {
            request = nil
            result = .failure("Введите ссылку на репозиторий модели на Hugging Face.")
        } else {
            startSearch(.name(term))
        }
    }

    private func repositoryID(_ term: String) -> String? {
        let parts: [String]
        if term.contains("://") || term.hasPrefix("huggingface.co/") || term.hasPrefix("www.huggingface.co/") {
            let input = term.contains("://") ? term : "https://" + term
            guard let url = URL(string: input),
                  let host = url.host?.lowercased(), host == "huggingface.co" || host == "www.huggingface.co",
                  url.scheme == "https" || url.scheme == "http", url.user == nil else { return nil }
            parts = url.path.split(separator: "/").prefix(2).map(String.init)
        } else {
            parts = term.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        }
        guard parts.count == 2, parts.allSatisfy({
            $0.range(of: #"^[a-zA-Z0-9_][a-zA-Z0-9._-]*$"#, options: .regularExpression) != nil
        }) else { return nil }
        return parts.joined(separator: "/")
    }

    private func startSearch(_ target: SearchRequest.Target) {
        result = .loading
        request = SearchRequest(target: target)
    }

    private func loadSearch() async {
        guard let request, !Task.isCancelled else { return }
        do {
            let found: SearchResult
            switch request.target {
            case .name(let term):
                found = .repositories(try await StudioCatalog.search(term))
            case .repository(let name):
                guard !StudioCatalog.isAdapter(name) else {
                    throw SuperGemError("Похоже, это готовый адаптер. Для обучения нужна базовая модель в формате GGUF.")
                }
                let compatible = try await HuggingFace.files(name)
                let featuredLiteRT = ModelFile.featured.filter {
                    $0.isLiteRT && $0.repo.caseInsensitiveCompare(name) == .orderedSame
                }
                found = .files(repository: name, compatible + featuredLiteRT)
            }
            guard request == self.request, !Task.isCancelled else { return }
            if case .files(_, let files) = found { state.detectAttachedWeights(matching: files) }
            result = found
        } catch {
            guard request == self.request, !Task.isCancelled else { return }
            result = .failure(error.localizedDescription)
        }
    }
}
