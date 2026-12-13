import SwiftUI
import UniformTypeIdentifiers

struct KiwixView: View {
    @ObservedObject var store: KiwixStore
    @State private var catalog = true
    @State private var importing = false
    @State private var selected: KiwixBook?
    @State private var deleting: KiwixArchive?
    @State private var cancellingTransfer: UUID?
    @State private var language = "rus"
    @State private var languages = ["rus": "Русский", "eng": "Английский", "": "Все языки"]
    @State private var choosingLanguage = false
    @State private var books: [KiwixBook] = []
    @State private var query = ""
    @State private var filtered = ""
    @State private var serverQuery = ""
    @State private var category = ""
    @State private var indexedOnly = false
    @State private var next = 0
    @State private var total = 0
    @State private var loading = false
    @State private var problem: String?
    @State private var request = UUID()
    @State private var page = 0

    private var visible: [KiwixBook] {
        books.filter { book in
            (category.isEmpty || book.category == category) && (!indexedOnly || book.indexed)
                && (filtered.isEmpty || [book.title, book.label, book.summary, book.name, book.category].contains { $0.localizedStandardContains(filtered) })
        }
    }

    var body: some View {
        List {
            Section {
                Picker("Раздел", selection: $catalog) {
                    Text("Каталог").tag(true)
                    Text("На iPhone · \(store.archives.count)").tag(false)
                }.pickerStyle(.segmented)
            }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            if store.busy { transfer }
            if catalog { browser } else { installed }
        }
        .navigationTitle("Kiwix")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if catalog {
                Button { importing = true } label: { Label("Добавить ZIM из файлов", systemImage: "plus") }
                    .disabled(store.busy)
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .task(id: request) { await load() }
        .task {
            if let items = try? await KiwixCatalog.languages() {
                let ru = Locale(identifier: "ru")
                let localized = Dictionary(uniqueKeysWithValues: items.map { id, name in
                    (id, ru.localizedString(forLanguageCode: id)?.capitalized(with: ru) ?? name)
                })
                languages.merge(localized) { current, _ in current }
            }
        }
        .task(id: query) {
            do {
                try await Task.sleep(for: .milliseconds(260))
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if language == "rus" {
                    filtered = term
                } else if term != serverQuery {
                    reload()
                }
            } catch {}
        }
        .refreshable { if catalog && !loading { page = 0; await load() } }
        .onChange(of: language) { _, _ in category = ""; reload() }
        .onChange(of: store.archives.first?.id) { old, new in
            if !store.busy && old != new && new != nil { catalog = false }
        }
        .sheet(isPresented: $choosingLanguage) { KiwixLanguagePicker(languages: languages, selection: $language) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do { store.importArchive(try result.get()) }
            catch { store.error = error.localizedDescription }
        }
        .alert("Загрузить справочник?", isPresented: .constant(selected != nil), presenting: selected) { book in
            Button("Отмена", role: .cancel) { selected = nil }
            Button("Скачать") { selected = nil; store.download(book) }
        } message: { book in
            let replaces = store.archives.contains { $0.book?.series == book.series }
            Text(book.label + " · " + format(book.size) + "\n" + (replaces
                 ? "Предыдущий выпуск заменится после проверки нового. На время загрузки нужно место для обоих."
                 : "Архив будет доступен для поиска без интернета.") + (book.indexed ? "" : "\nПоиск только по заголовкам."))
        }
        .alert("Удалить справочник?", isPresented: .constant(deleting != nil), presenting: deleting) { archive in
            Button("Отмена", role: .cancel) { deleting = nil }
            Button("Удалить", role: .destructive) { store.remove(archive); deleting = nil }
        } message: { archive in Text("Копия «\(archive.title)» в SuperGem будет удалена.") }
        .alert("Kiwix", isPresented: .constant(store.error != nil)) {
            Button("Закрыть") { store.error = nil }
        } message: { Text(store.error ?? "") }
        .confirmationDialog("Отменить загрузку?", isPresented: Binding(
            get: { cancellingTransfer != nil },
            set: { if !$0 { cancellingTransfer = nil } }
        ), titleVisibility: .visible, presenting: cancellingTransfer) { id in
            Button("Отменить и удалить файл", role: .destructive) { store.cancel(ifCurrent: id) }
            Button("Оставить", role: .cancel) {}
        } message: { _ in
            Text("Незавершённый файл будет удалён.")
        }
    }

    @ViewBuilder private var browser: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Поиск по каталогу", text: $query).autocorrectionDisabled().submitLabel(.search)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel("Очистить запрос")
                }
            }
            HStack {
                Button { choosingLanguage = true } label: {
                    Label(languages[language] ?? language, systemImage: "globe").lineLimit(1)
                }
                Spacer()
                Menu {
                    Toggle("Полнотекстовый поиск", isOn: $indexedOnly)
                    Picker("Категория", selection: $category) {
                        Text("Все категории").tag("")
                        ForEach(Set(books.map(\.category) + [category]).sorted().filter { !$0.isEmpty }, id: \.self) { name in
                            Text(categoryTitle(name)).tag(name)
                        }
                    }
                } label: {
                    Label(category.isEmpty ? (indexedOnly ? "С индексом" : "Фильтры") : categoryTitle(category),
                          systemImage: indexedOnly || !category.isEmpty ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .lineLimit(1)
                }
            }.font(.subheadline.weight(.medium)).buttonStyle(.borderless)
        }
        let rows = visible
        if let problem {
            Section {
                Text(problem).foregroundStyle(.secondary)
                Button("Повторить") { reload() }
            }
        }
        if !rows.isEmpty {
            Section {
                ForEach(rows) { book in bookRow(book) }
            } header: {
                Text("Справочники · \(rows.count)")
            }
        } else if !loading && problem == nil {
            ContentUnavailableView("Нет совпадений", systemImage: "books.vertical", description: Text("Измените запрос, язык или фильтры."))
        }
        if loading { HStack { Spacer(); ProgressView("Загружаю каталог…"); Spacer() } }
        else if next < total && problem == nil {
            Button("Загрузить ещё") { page = next; request = UUID() }
        }
    }

    private func bookRow(_ book: KiwixBook) -> some View {
        let local = store.archives.first { $0.book?.series == book.series }
        let installed = local?.book?.id == book.id
        return Button {
            if installed { catalog = false } else if !store.busy { selected = book }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(book.caption).font(.body.weight(.medium)).foregroundStyle(.primary)
                    if !book.summary.isEmpty && book.priority == 100 && book.summary != book.title {
                        Text(book.summary).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                    }
                    if !book.edition.isEmpty {
                        Text(book.edition).font(.caption.weight(.medium)).foregroundStyle(.indigo)
                    }
                    Text([format(book.size), book.issue, language.isEmpty ? book.language : "", book.indexed ? "" : "Только заголовки"]
                        .filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: installed ? "checkmark.circle.fill" : local == nil ? "arrow.down.circle" : "arrow.triangle.2.circlepath.circle")
                    .font(.title2).foregroundStyle(installed ? Color.green : Color.indigo)
                    .accessibilityLabel(installed ? "Установлен" : local == nil ? "Скачать" : "Обновить")
            }.padding(.vertical, 4).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(store.busy && !installed)
    }

    @ViewBuilder private var installed: some View {
        Section {
            Button { importing = true } label: { Label("Добавить файл .zim", systemImage: "folder.badge.plus") }
                .disabled(store.busy)
        } footer: {
            Text("SuperGem хранит свою копию. При поиске модель получит выдержки из включённых архивов.")
        }
        if store.archives.isEmpty {
            ContentUnavailableView("Пока нет справочников", systemImage: "books.vertical",
                                   description: Text("Выберите выпуск из каталога или добавьте свой файл ZIM."))
        } else {
            Section {
                ForEach(store.archives) { archive in
                    Toggle(isOn: Binding(get: { archive.enabled }, set: { store.setEnabled($0, for: archive.id) })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(archive.title)
                            Text([format(archive.size), archive.book?.issue ?? "Из файлов", archive.indexed ? "По всему тексту" : "По заголовкам"]
                                .joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                    }.swipeActions(allowsFullSwipe: false) {
                        Button("Удалить", role: .destructive) { deleting = archive }
                    }
                }
            } header: { Text("Для поиска · \(store.enabledCount)") }
            footer: { Text("Выберите Kiwix в меню «Навыки» для поиска по архивам. Смахните строку влево, чтобы удалить копию.") }
        }
    }

    private var transfer: some View {
        Section {
            VStack(alignment: .leading, spacing: 9) {
                Text(store.currentTitle).font(.subheadline.weight(.medium))
                HStack {
                    if store.progress == nil && !store.canContinue { ProgressView().controlSize(.small) }
                    Text(store.status)
                    if let progress = store.progress {
                        Text(progress.formatted(.percent.precision(.fractionLength(2)).locale(Locale(identifier: "ru")))).monospacedDigit()
                    }
                }.font(.footnote).foregroundStyle(.secondary)
                if let progress = store.progress { ProgressView(value: progress) }
                if let note = store.transferNote {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                if store.canPause || store.canContinue || store.canCancel {
                    DownloadControls(
                        action: store.canContinue ? (store.canResume ? .resume : .restart) : (store.canPause ? .pause : nil),
                        perform: { if store.canContinue { store.continueDownload() } else { store.pause() } },
                        discard: store.canCancel ? { cancellingTransfer = store.job } : nil
                    )
                }
            }.padding(.vertical, 3)
        }
    }

    private func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file, allowedUnits: [.mb, .gb, .kb]).locale(Locale(identifier: "ru")))
    }

    private func categoryTitle(_ key: String) -> String {
        ["wikipedia": "Википедия", "wiktionary": "Викисловарь", "wikivoyage": "Викигид",
         "wikibooks": "Викиучебник", "wikisource": "Викитека", "books": "Книги", "education": "Образование",
         "stack_exchange": "Stack Exchange", "other": "Прочее"][key] ?? key
    }

    private func reload() {
        page = 0
        request = UUID()
    }

    private func load() async {
        let id = request
        loading = true
        problem = nil
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = language == "rus"
        serverQuery = local ? "" : term
        if page == 0 { books = []; next = 0; total = 0 }
        do {
            let response = try await KiwixCatalog.page(language: language, query: serverQuery, start: page)
            guard request == id else { return }
            var known = Set(books.map(\.id))
            books += response.books.filter { known.insert($0.id).inserted }.sorted {
                if $0.priority != $1.priority { return $0.priority < $1.priority }
                return $0.label.localizedStandardCompare($1.label) == .orderedAscending
            }
            filtered = local ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            next = response.next
            total = response.total
        } catch { if request == id && !Task.isCancelled { problem = error.localizedDescription } }
        if request == id { loading = false }
    }
}

private struct KiwixLanguagePicker: View {
    let languages: [String: String]
    @Binding var selection: String
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(languages.keys.sorted { languages[$0]! < languages[$1]! }.filter {
                    query.isEmpty || languages[$0]!.localizedStandardContains(query) || $0.localizedStandardContains(query)
                }, id: \.self) { key in
                    Button { selection = key; dismiss() } label: {
                        HStack {
                            Text(languages[key] ?? key).foregroundStyle(.primary)
                            Spacer()
                            if key == selection { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
            .navigationTitle("Язык справочников").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Язык или код")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
        }
    }
}
