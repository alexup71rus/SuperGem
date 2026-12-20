import AppKit
import Observation
import UniformTypeIdentifiers

enum StudioPage: String, CaseIterable {
    case records = "Наборы", training = "Обучение", adapters = "Адаптеры", models = "Модели", tools = "Инструменты"
    var icon: String {
        switch self {
        case .records: "rectangle.stack"
        case .tools: "wrench.and.screwdriver"
        case .training: "slider.horizontal.3"
        case .adapters: "square.3.layers.3d"
        case .models: "cube"
        }
    }
}

enum StudioSheet: Identifiable {
    case newSet, rename, phoneImport
    case edit(StudioRecord, focus: UUID? = nil)
    case input(StudioTool?, [URL])
    case template(StudioTool?)
    case tool(StudioTool?)
    case variants(StudioTool)
    var id: String {
        switch self {
        case .newSet: "new"
        case .phoneImport: "phoneImport"
        case .rename: "rename"
        case .edit(let row, _): row.id.uuidString
        case .input: "input"
        case .template: "template"
        case .tool: "tool"
        case .variants: "variants"
        }
    }
}

enum RecordFilter: Hashable {
    case all, selected, issues, skipped, calls, tool(String)

    func includes(_ row: StudioRecord) -> Bool {
        switch self {
        case .all: true
        case .selected: row.suitable
        case .issues: row.issue != nil || row.attempt?.failure != nil
        case .skipped: !row.suitable && row.issue == nil && row.attempt?.failure == nil
        case .calls: row.callCount > 0
        case .tool(let name): row.messages.contains { message in message.calls.contains { $0.name == name } }
        }
    }
}

struct ProbeInput: Equatable {
    var text = ""
    var scale = 1.0
    var tools = Set<String>()
    var rowID: UUID?
    var messageID: UUID?
}

@MainActor @Observable final class StudioState {
    private(set) var library: StudioLibrary?
    let downloads: StudioDownloads
    private(set) var knownHashes: [String: String] = [:]
    private var checkingModels = Set<String>()
    var datasetQuery = ""
    private(set) var datasetCounts: [UUID: Int] = [:]
    var datasets: [Dataset] {
        index.datasets.reversed().filter { datasetQuery.clean.isEmpty || $0.name.localizedStandardContains(datasetQuery.clean) }
    }
    private(set) var index = LibraryIndex()
    private(set) var rows = [StudioRecord]() {
        didSet {
            selectionCache = nil
            trainingCache.clear()
            continuationMode = .automatic
        }
    }
    @ObservationIgnored private var selectionCache: TrainingSelection?
    var selection: TrainingSelection {
        let data = rows
        if let selectionCache { return selectionCache }
        let result = TrainingSelection(data)
        selectionCache = result
        return result
    }
    @ObservationIgnored let trainingCache = TrainingCache()
    var trainingMarks = [UUID: Bool]()
    var startingVersionID: UUID?
    var replayPercent = 25
    var continuationMode = ContinuationMode.automatic
    var extraEpochs = 1
    var partition: (train: [StudioRecord], test: [StudioRecord]) {
        let mix = trainingMix
        return (mix.train, mix.test)
    }
    var page: StudioPage = .records
    var sheet: StudioSheet?
    var pendingSheet: StudioSheet?
    var failure: String?
    var loadProblem: String?
    var note: String?
    var chosen: UUID?
    var toolName: String?
    var filter = RecordFilter.all
    var search = ""
    var train = TrainingSettings()
    var adapterTitle = ""
    var run = Computation()
    var probe = ProbeInput()
    var selectedVersion: UUID?
    var ready: [StudioRecord] { selection.dialogs }
    var issues: Int { rows.reduce(0) { $0 + ($1.issue == nil ? 0 : 1) } }
    var catalog: [StudioTool] { index.customTools + StudioToolCatalog.groups.flatMap(\.tools) }
    var groups: [(title: String, tools: [StudioTool])] {
        let custom = index.customTools.isEmpty ? [] : [(title: "Мои инструменты", tools: index.customTools)]
        return custom + StudioToolCatalog.groups
    }
    var displayed: [StudioRecord] {
        let query = search.clean
        return rows.filter { row in
            filter.includes(row) && !(filter == .selected && selection.disconnected.contains(row.id)) &&
            (query.isEmpty || row.messages.contains {
                $0.text.localizedStandardContains(query) || $0.calls.contains {
                    $0.name.localizedStandardContains(query) || $0.arguments.localizedStandardContains(query)
                }
            } || row.rawDraft?.localizedStandardContains(query) == true)
        }
    }
    var titleSuggestion: String {
        let used = Set(index.versions.map(\.name))
        let sources = trainingDatasets
        let model = trainingModel
        let label = sources.count > 1 ? model?.name ?? "LoRA" : (sources.first ?? index.current).name
        let prefix = (label.utf8.count <= 220 && label.rangeOfCharacter(from: .controlCharacters) == nil ? label : "LoRA") + " · v"
        var number = index.versions.filter { $0.model.id == model?.id }.count + 1
        while used.contains(prefix + String(number)) { number += 1 }
        return prefix + String(number)
    }
    var version: AdapterVersion? { index.versions.first { $0.id == selectedVersion } ?? index.versions.first }

    init(root: URL = StudioLibrary.location) {
        downloads = StudioDownloads(root: root)
        do {
            let storage = try StudioLibrary(root: root)
            var idx = try storage.index()
            if let draft = idx.draftID {
                if try !storage.rows(draft).isEmpty, !idx.datasets.contains(where: { $0.id == draft }) {
                    if idx.datasets.count == 1, idx.current.starter != false, idx.current.name == "Мой набор",
                       idx.current.configuration == TrainingSettings(), try storage.rows(idx.active).isEmpty {
                        idx.datasets.removeAll()
                        idx.active = draft
                    }
                    var name = "Черновик Studio"
                    var suffix = 1
                    while idx.datasets.contains(where: { $0.name == name }) {
                        suffix += 1
                        name = "Черновик Studio · " + String(suffix)
                    }
                    idx.datasets.append(Dataset(id: draft, name: name, starter: false))
                }
                idx.draftID = nil
                try storage.save(idx)
            }
            let examples = try storage.rows(idx.active)
            library = storage
            index = idx
            rows = examples
            train = idx.current.configuration
            chosen = examples.first?.id
            selectedVersion = idx.versions.first?.id
            datasetCounts = try storage.counts()
        } catch { loadProblem = error.localizedDescription }
    }

    func database() throws -> StudioLibrary {
        guard let library else { throw SuperGemError("Библиотека недоступна.") }
        return library
    }

    @discardableResult
    func attempt(_ body: () throws -> Void) -> Bool {
        do { try body(); return true }
        catch { failure = error.localizedDescription; return false }
    }

    func inform(_ message: String) {
        note = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.note == message { self?.note = nil }
        }
    }

    func update(_ body: (inout LibraryIndex) -> Void) throws {
        var next = index
        body(&next)
        try database().save(next)
        index = next
    }

    func resetRecords(_ rows: [StudioRecord]) {
        let existing = Set(index.datasets.map(\.id))
        trainingMarks = trainingMarks.filter { existing.contains($0.key) }
        if startingVersion == nil { startingVersionID = nil }
        self.rows = rows
        datasetCounts[index.active] = rows.count
        filter = .all
        search = ""
        chosen = rows.first?.id
        train = index.current.configuration
        if trainingMarks.isEmpty && startingVersionID == nil { adapterTitle = "" }
        probe = ProbeInput()
        run.reset()
        page = .records
    }

    func selectSet(_ id: UUID) {
        guard !run.busy, id != index.active, index.datasets.contains(where: { $0.id == id }) else { return }
        attempt {
            try saveSettings()
            let examples = try database().rows(id)
            try update { $0.select(id) }
            resetRecords(examples)
        }
    }

    func showRecords(in dataset: UUID, filter: RecordFilter) {
        selectSet(dataset)
        guard index.active == dataset else { return }
        datasetQuery = ""
        search = ""
        self.filter = filter
        page = .records
    }

    func nameSet(_ name: String, create: Bool) throws {
        guard !name.clean.isEmpty, name.clean.count <= 64,
              !index.datasets.contains(where: { (create || $0.id != index.active) && !isStarter($0) && $0.name.localizedCaseInsensitiveCompare(name.clean) == .orderedSame }) else {
            throw SuperGemError("Укажите уникальное название не длиннее 64 символов.")
        }
        if create {
            try saveSettings()
            let dataset = Dataset(name: name.clean, starter: false)
            try update {
                if isStarter(index.current) { $0.datasets.removeAll() }
                $0.datasets.append(dataset)
                $0.active = dataset.id
            }
            resetRecords([])
        } else {
            try update { idx in
                if let i = idx.datasets.firstIndex(where: { $0.id == idx.active }) {
                    idx.datasets[i].name = name.clean
                    idx.datasets[i].starter = false
                }
            }
        }
        datasetQuery = ""
    }

    func deleteSet() {
        guard !run.busy, confirm("Удалить набор «\(index.current.name)»?",
                                 "Все его примеры будут удалены. Обученные адаптеры и исходные файлы сохранятся.") else { return }
        attempt { try removeCurrentSet() }
    }

    func removeCurrentSet() throws {
        var next = index
        next.datasets.removeAll { $0.id == index.active }
        if next.datasets.isEmpty { next.datasets = [.empty] }
        next.select(next.datasets[next.datasets.count - 1].id)
        let store = try database()
        let examples = try store.rows(next.active)
        try store.remove(dataset: index.active, updating: next)
        datasetCounts[index.active] = nil
        datasetQuery = ""
        index = next
        resetRecords(examples)
    }

    func add(_ records: [StudioRecord]) throws {
        guard let first = records.first else { throw SuperGemError("Нет примеров для добавления.") }
        try database().save(records, in: index.active)
        rows.append(contentsOf: records)
        if records.contains(where: \.suitable) { includeActiveDataset() }
        datasetQuery = ""
        datasetCounts[index.active] = rows.count
        page = .records
        filter = .all
        search = ""
        chosen = first.id
    }

    func save(_ value: StudioRecord) throws {
        guard let i = rows.firstIndex(where: { $0.id == value.id }) else {
            try add([value])
            return
        }
        let old = rows[i]
        var row = value
        row.phone = old.phone
        if row.phone != nil, row.messages != old.messages, row.phone?.originalMessages == nil {
            row.phone?.originalMessages = old.messages
        }
        if var attempt = old.attempt {
            let changed = row.messages != old.messages || row.tools != old.tools
            if changed && attempt.originalMessages == nil { attempt.originalMessages = old.messages }
            row.attempt = attempt
            if row.included && row.issue == nil {
                try row.review(changed || attempt.originalMessages != nil ? .edited : .approved)
            } else { row.attempt?.review = .pending }
        }
        try database().save([row], in: index.active)
        rows[i] = row
        if row.suitable && !old.suitable {
            includeActiveDataset()
        }
        chosen = row.id
    }

    func include(_ examples: [StudioRecord], value: Bool) {
        attempt {
            var changes = [StudioRecord]()
            for var row in examples where row.issue == nil && row.attempt?.failure == nil && row.suitable != value {
                if value, let previous = row.attempt {
                    try row.review(previous.originalMessages == nil ? .approved : .edited)
                }
                row.included = value
                changes.append(row)
            }
            guard !changes.isEmpty else { return }
            try database().save(changes, in: index.active)
            let updates = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0) })
            rows = rows.map { updates[$0.id] ?? $0 }
            if value { includeActiveDataset() }
        }
    }

    func dialogForComparison(_ row: StudioRecord) -> StudioRecord? {
        TrainingSelection.dialogForComparison(row, in: rows)
    }

    func remove(_ examples: [StudioRecord]) {
        guard !examples.isEmpty, confirm(examples.count == 1 ? "Удалить пример?" : "Удалить примеры (\(examples.count))?",
                                        "Изменится только текущий набор данных.") else { return }
        attempt {
            let ids = Set(examples.map(\.id))
            let position = rows.firstIndex { ids.contains($0.id) } ?? 0
            try database().remove(rows: Array(ids), in: index.active)
            rows.removeAll { ids.contains($0.id) }
            datasetCounts[index.active] = rows.count
            chosen = rows.isEmpty ? nil : rows[min(position, rows.count - 1)].id
        }
    }

    func saveTool(_ tool: StudioTool) throws {
        _ = try tool.spec()
        guard !catalog.contains(where: { $0.id != tool.id && $0.name == tool.name }) else {
            throw SuperGemError("Такое имя уже есть. Укажите другое имя функции.")
        }
        try update { idx in
            if let i = idx.customTools.firstIndex(where: { $0.id == tool.id }) {
                idx.customTools[i] = tool
            } else { idx.customTools.append(tool) }
        }
        toolName = tool.name
        page = .tools
    }

    func removeTool(_ tool: StudioTool) {
        guard confirm("Удалить \(tool.name)?", "В уже созданных примерах останутся их собственные описания функции.") else { return }
        attempt {
            try update { $0.customTools.removeAll { $0.id == tool.id } }
            toolName = nil
        }
    }

    func saveSettings() throws {
        guard train != index.current.configuration else { return }
        guard (1...100).contains(train.epochs), (1...TrainingOptions.maximumBlocks).contains(train.blocks), (0...50).contains(train.validationPercent) else {
            throw SuperGemError("Проверьте число эпох, блоков и долю диалогов для проверки.")
        }
        try update { idx in
            if let i = idx.datasets.firstIndex(where: { $0.id == idx.active }) { idx.datasets[i].configuration = train }
        }
    }

    func chooseModel(_ model: ModelReference) {
        guard model.canTrain, model.available, !run.busy else { return }
        attempt { try update { $0.currentModel = model.id } }
    }

    func openTraining(from version: AdapterVersion? = nil) {
        guard !run.busy else { return }
        if let version { startFrom(version.id) }
        else { includeActiveDataset() }
        if startingVersionID == nil, let path = index.current.modelPath, index.currentModel != path,
           let base = index.models.first(where: { $0.id == path && $0.canTrain && $0.available }) {
            chooseModel(base)
        }
        page = .training
    }

    func forget(_ model: ModelReference) {
        guard !run.busy else { return }
        let ownedURL = model.source.flatMap { downloads.localFile($0) }
        let remove = model.managed && ownedURL == model.url
        if remove && !confirm("Переместить «\(model.label)» в Корзину?", "Для работы с этой моделью придётся вернуть файл или скачать его заново.", action: "В Корзину") { return }
        attempt {
            let old = index
            try update { idx in
                idx.models.removeAll { $0.id == model.id }
                if idx.currentModel == model.id { idx.currentModel = idx.models.first(where: { $0.canTrain && $0.available })?.id }
            }
            if remove {
                do { try FileManager.default.trashItem(at: model.url, resultingItemURL: nil) }
                catch { try update { $0 = old }; throw error }
            }
            knownHashes[model.id] = nil
            inform(remove ? "Модель перемещена в Корзину." : "Путь убран из списка.")
        }
    }

    func installed(_ file: ModelFile) -> ModelReference? {
        index.models.first { model in
            model.bytes == file.size && (model.source?.id == file.id || knownHashes[model.id] == file.id) && model.available
        }
    }

    func checkingLocalCopy(of file: ModelFile) -> Bool {
        index.models.contains { $0.bytes == file.size && checkingModels.contains($0.id) }
    }

    // Linked files may have arbitrary names. Match a recommendation by its digest
    // instead of treating a similar filename or quantization as a complete download.
    func detectAttachedWeights(matching options: [ModelFile] = ModelFile.featured) {
        let sizes = Set(options.map(\.size))
        let files = index.models.filter {
            $0.source == nil && sizes.contains($0.bytes) && $0.available &&
                knownHashes[$0.id] == nil && checkingModels.insert($0.id).inserted
        }
        guard !files.isEmpty else { return }
        Task { [weak self] in
            for model in files {
                let digest = await Task.detached(priority: .utility) {
                    try? StudioAdapter.checksum(of: model.url) { try Task.checkCancellation() }
                }.value
                guard let self else { return }
                if self.index.models.contains(model) { self.knownHashes[model.id] = digest }
                self.checkingModels.remove(model.id)
            }
        }
    }

    func download(_ file: ModelFile) {
        guard !run.busy, downloads.current == nil, installed(file) == nil, !checkingLocalCopy(of: file) else { return }
        downloads.download(file) { [weak self] path in
            guard let self else { return }
            self.attempt {
                let model = try ModelReference(path, source: file)
                try self.update { idx in
                    idx.addModels([model])
                    if model.canTrain && !self.run.busy { idx.currentModel = model.id }
                }
                self.inform("Модель добавлена в «На Mac».")
            }
        }
    }

    func openModels() {
        let panel = NSOpenPanel()
        panel.title = "Подключить модель"
        panel.message = "Выберите текстовый GGUF. Studio проверит совместимость с обучением LoRA."
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        addModels(panel.urls)
    }

    func addModels(_ urls: [URL]) {
        guard !run.busy else { return }
        var models: [ModelReference] = []
        var invalid: [String] = []
        for url in urls {
            do {
                let linked = index.models.first { $0.managed && $0.url == url.standardizedFileURL.resolvingSymlinksInPath() }
                models.append(try ModelReference(url, source: linked?.source))
            }
            catch { invalid.append(url.lastPathComponent + " — " + error.localizedDescription) }
        }
        attempt {
            if let first = models.first {
                try update { $0.addModels(models); if first.canTrain { $0.currentModel = first.id } }
                for item in models { knownHashes[item.id] = nil }
                detectAttachedWeights()
            }
            if !invalid.isEmpty { failure = invalid.joined(separator: "\n") }
        }
    }

    func acceptFiles(_ urls: [URL], tool: StudioTool? = nil) {
        guard !urls.isEmpty, sheet == nil else { return }
        if urls.allSatisfy({ $0.pathExtension.lowercased() == "gguf" }) { addModels(urls); page = .models }
        else { sheet = .input(tool, urls) }
    }

    func exportRows() {
        attempt { try saveFile(WireFormat.jsonl(ready), named: index.current.name + ".jsonl") }
    }

    func removeVersion(_ item: AdapterVersion) {
        guard !run.busy, confirm("Удалить «\(item.name)» с Mac?",
            "Файл LoRA переместится в Корзину. Модель, наборы и копия на iPhone сохранятся.\n\nНа iPhone выберите эту же модель и откройте «Параметры модели» → LoRA. Раскройте название адаптера и нажмите «Удалить LoRA с iPhone…».") else { return }
        attempt {
            let store = try database()
            let url = store.adapter(item.id)
            let history = try store.history(item.id)
            var next = index
            next.versions.removeAll { $0.id == item.id }
            try store.saveVersion(item.id, history: nil, updating: next)
            do {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
            } catch {
                try store.saveVersion(item.id, history: history, updating: index)
                throw error
            }
            index = next
            if startingVersionID == item.id { startFrom(nil) }
            selectedVersion = index.versions.first?.id
            probe = ProbeInput()
            run.reset()
        }
    }

    func publish(_ version: AdapterVersion, history: TrainingHistory) throws {
        var next = index
        next.versions.insert(version, at: 0)
        try database().saveVersion(version.id, history: history, updating: next)
        index = next
        // Consecutive extensions must pick up the weights just written.
        if let recipe = version.recipe, let parent = recipe.parent, parent.id == startingVersionID {
            startingVersionID = version.id
            continuationMode = recipe.replayCount == version.count ? .extraEpochs : .automatic
            extraEpochs = 1
        }
    }
}

@MainActor func confirm(_ title: String, _ detail: String, action: String = "Удалить") -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    alert.addButton(withTitle: action).hasDestructiveAction = true
    alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
    return alert.runModal() == .alertFirstButtonReturn
}

@MainActor func openRecords() -> [URL] {
    let panel = NSOpenPanel()
    panel.title = "Выбрать данные"
    panel.allowedContentTypes = ["txt", "jsonl", "json", "ndjson", "tsv", "md"].compactMap { UTType(filenameExtension: $0) }
    panel.allowsMultipleSelection = true
    return panel.runModal() == .OK ? panel.urls : []
}

@MainActor @discardableResult func saveFile(_ data: Data, named: String) throws -> Bool {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = named.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    if let type = UTType(filenameExtension: (named as NSString).pathExtension) { panel.allowedContentTypes = [type] }
    guard panel.runModal() == .OK, let url = panel.url else { return false }
    try data.write(to: url, options: .atomic)
    return true
}

@MainActor func copyText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

extension StudioState {
    func phoneDatasetName(_ item: PhoneImport) -> String {
        let date = item.records.first?.created ?? Date()
        let title = "iPhone · " + date.formatted(date: .abbreviated, time: .shortened)
        var proposed = title
        var number = 1
        while index.datasets.contains(where: { $0.name.localizedCaseInsensitiveCompare(proposed) == .orderedSame }) {
            number += 1
            proposed = title + " · \(number)"
        }
        return proposed
    }

    func importPhone(_ preview: PhoneImport, name: String, target: UUID?, include: Bool) throws {
        guard !run.busy else { throw SuperGemError("Дождитесь окончания вычисления.") }
        try saveSettings()
        let store = try database()
        var next = index
        let additions = preview.additions.map { value in
            var row = value
            row.included = include && row.issue == nil
            return row
        }
        if let id = preview.existingDataset ?? target {
            guard next.datasets.contains(where: { $0.id == id }) else { throw SuperGemError("Выберите набор.") }
            next.select(id)
        } else {
            guard !name.clean.isEmpty, name.clean.count <= 64,
                  !next.datasets.contains(where: { !isStarter($0) && $0.name.localizedCaseInsensitiveCompare(name.clean) == .orderedSame }) else {
                throw SuperGemError("Укажите уникальное название не длиннее 64 символов.")
            }
            var created = Dataset(name: name.clean, starter: false)
            let bases = Set(additions.compactMap { $0.phone?.modelSHA256 })
            if bases.count == 1, let sha = bases.first,
               let match = next.models.first(where: { ($0.source?.id ?? knownHashes[$0.id]) == sha &&
                    $0.available && $0.canTrain }) {
                created.modelPath = match.id
            }
            if isStarter(index.current) { next.datasets.removeAll() }
            next.datasets.append(created)
            next.select(created.id)
        }
        let oldRows = try store.rows(next.active)
        if additions.isEmpty { try store.save(next) }
        else { try store.insertPhoneRows(additions, updating: next) }
        index = next
        datasetQuery = ""
        resetRecords(oldRows + additions)
        if additions.contains(where: \.suitable) { includeActiveDataset() }
        chosen = additions.first?.id ?? preview.records.first?.id
        if additions.isEmpty {
            inform("Чат уже в наборе. Ваши правки сохранены.")
        } else {
            let count = additions.filter(\.suitable).count
            inform(count == 0 ? "Чат сохранён. Новые записи пока не выбраны для обучения."
                              : "Чат сохранён. Для обучения добавлено записей — \(count).")
        }
    }

    func isStarter(_ dataset: Dataset) -> Bool {
        index.datasets.count == 1 && dataset.starter != false && dataset.name == "Мой набор" &&
            rows.isEmpty && dataset.configuration == TrainingSettings()
    }
}
