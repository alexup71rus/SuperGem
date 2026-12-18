import SwiftUI

struct TemplateSheet: View {
    @Environment(StudioState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var names: Set<String>
    @State private var query = ""
    @State private var task = ""
    @AppStorage("templateForModel") private var forModel = false
    @State private var manualCount = 1
    @State private var full = true
    @State private var count = 10
    @State private var each = false
    @State private var preview = false
    @State private var error: String?
    @State private var copied = false

    init(tool: StudioTool?, tools: [StudioTool]) {
        _names = State(initialValue: tool.map { [$0.name] } ?? Set(tools.map(\.name)))
    }

    private var included: [StudioTool] { state.catalog.filter { names.contains($0.name) } }
    private var manual: ManualTemplate { ManualTemplate(count: manualCount, full: full, tools: included) }
    private var valid: Bool { forModel ? (1...10_000).contains(count) : (1...manual.limit).contains(manualCount) }

    private func document() throws -> String {
        if forModel { return try ExportTemplate(task: task, count: count, perTool: each, tools: included).document() }
        return try manual.document()
    }

    var body: some View {
        VStack(spacing: 0) {
            ModalTitle("Шаблон набора") {
                Picker("Режим", selection: $preview) {
                    Text("Настроить").tag(false)
                    Text("Текст файла").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 223)
            }
            if preview {
                ScrollView {
                    let text = (try? document()) ?? "Проверьте размер шаблона и количество примеров."
                    let sample = text.prefix(65_536)
                    VStack(alignment: .leading, spacing: 10) {
                        if sample.endIndex != text.endIndex {
                            Text("Показано начало шаблона. При сохранении или копировании войдёт весь текст.").muted()
                        }
                        Text(verbatim: String(sample)).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }.background(Color.paper)
            } else {
                HStack(spacing: 0) {
                    ToolChecklist(selected: $names, search: $query).frame(width: 288)
                    Divider()
                    VStack(alignment: .leading, spacing: 15) {
                        Picker("Назначение шаблона", selection: $forModel) {
                            Text("Заполнить вручную").tag(false)
                            Text("Передать модели").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
                        if forModel { modelOptions } else { manualOptions }
                    }.padding(21).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            ModalFooter(error: error) {
                Button { export(copy: true) } label: { Label(copied ? "Скопировано" : "Скопировать", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    .disabled(!valid)
                Button("Сохранить TXT…") { export(copy: false) }
                    .mainAction().keyboardShortcut("s").disabled(!valid)
            }
        }
        .frame(width: 808, height: 594)
        .onChange(of: names) { _, _ in manualCount = min(manualCount, manual.limit) }
        .onChange(of: forModel) { _, _ in error = nil; copied = false }
    }

    @ViewBuilder private var manualOptions: some View {
        HStack {
            Text(names.isEmpty ? "Примеров" : "Примеров на функцию").fontWeight(.medium)
            Spacer()
            NumberEntry(value: $manualCount, range: 1...manual.limit)
        }
        if !names.isEmpty {
            Picker("Структура", selection: $full) {
                Text("Вызов, результат и ответ").tag(true)
                Text("Только вызов").tag(false)
            }.pickerStyle(.radioGroup)
        }
        VStack(alignment: .leading, spacing: 9) {
            Label("В файле будет \(exampleCount(manual.total))", systemImage: "doc.text").fontWeight(.semibold)
            Text(names.isEmpty ? "У каждого примера будет два поля — запрос и ответ." :
                    "Имена функций уже вписаны. Для каждого аргумента есть отдельная строка с подсказкой о типе. Чтобы получить обычные диалоги, снимите выбор всех функций.").muted().lineSpacing(2)
            Text("Заполните TXT в любом редакторе и откройте его через «Наборы → Добавить». Пустые блоки пропускаются.").muted().lineSpacing(2)
        }.frame(maxWidth: .infinity, alignment: .leading).panel(14)
        Spacer(minLength: 0)
    }

    @ViewBuilder private var modelOptions: some View {
        Text("Задание").heading()
        TextArea(text: $task, prompt: "Опишите нужные примеры здесь или в чате с моделью.", minHeight: 100, autofocus: true)
        HStack(spacing: 10) {
            Text("Примеров").fontWeight(.medium)
            NumberEntry(value: $count, range: 1...10_000)
            Picker("Распределение", selection: $each) {
                Text("Всего").tag(false)
                Text("На инструмент").tag(true)
            }.labelsHidden().pickerStyle(.segmented).disabled(names.isEmpty)
        }
        VStack(alignment: .leading, spacing: 9) {
            let requested = each && !names.isEmpty ? min(max(count, 0), 10_000) * names.count : count
            Label("В задании \(exampleCount(requested))", systemImage: "doc.text").fontWeight(.semibold)
            Text(names.isEmpty ? "В файл войдут задание и формат диалогов." :
                    "В файл войдут задание, схемы выбранных функций и правила оформления вызовов.").muted().lineSpacing(2)
            Text("Передайте TXT модели в отдельном чате. В «Наборы → Добавить» вставьте ответ или откройте файл JSONL.").muted().lineSpacing(2)
        }.frame(maxWidth: .infinity, alignment: .leading).panel(14)
    }

    private func export(copy: Bool) {
        do {
            let text = try document()
            if copy {
                copyText(text)
                copied = true
                Task { try? await Task.sleep(for: .seconds(2)); copied = false }
            } else if try saveFile(Data(text.utf8), named: forModel ? "Инструменты SuperGem.txt" : "Примеры SuperGem.txt") { dismiss() }
        } catch { self.error = error.localizedDescription }
    }
}

struct ToolChecklist: View {
    @Environment(StudioState.self) private var state
    @Binding var selected: Set<String>
    @Binding var search: String
    var extra = [StudioTool]()
    var body: some View {
        let local = extra.filter { item in !state.catalog.contains { $0.name == item.name } }
        let groups = local.isEmpty ? state.groups : [(title: "Из примера", tools: local)] + state.groups
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Text("Функции · \(selected.count)").fontWeight(.semibold)
                Spacer()
                Button("Все") { selected = Set(groups.flatMap(\.tools).map(\.name)) }.buttonStyle(.link)
                Button("Снять") { selected = [] }.buttonStyle(.link)
            }.padding(.top, 16).padding(.horizontal, 15)
            StudioSearch(text: $search, placeholder: "Найти функцию").padding(.horizontal, 14)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(groups, id: \.title) { group in
                        let tools = group.tools.filter { search.clean.isEmpty || $0.name.localizedStandardContains(search.clean) ||
                            $0.summary.localizedStandardContains(search.clean) || group.title.localizedStandardContains(search.clean) }
                        if !tools.isEmpty {
                            Text(group.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 5)
                            ForEach(tools) { tool in
                                Toggle(tool.name, isOn: Binding(get: { selected.contains(tool.name) }, set: {
                                    if $0 { selected.insert(tool.name) } else { selected.remove(tool.name) }
                                })).toggleStyle(.checkbox).lineLimit(1).help(tool.summary)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 14)
            }
        }.background(Color.paper.opacity(0.52))
    }
}

struct InputSheet: View {
    @Environment(StudioState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var focus: String
    @State private var sources: [URL]
    @State private var text = ""
    @State private var parsed: [StudioRecord]?
    @State private var error: String?
    @State private var loading = false
    @State private var limit = 0
    @State private var includeValid = true
    @State private var work: Task<Void, Never>?
    private var chosen: StudioTool? { state.catalog.first { $0.name == focus } }

    init(focus: StudioTool?, sources: [URL]) {
        _focus = State(initialValue: focus?.name ?? "")
        _sources = State(initialValue: sources)
    }

    var body: some View {
        VStack(spacing: 0) {
            ModalTitle("Импорт примеров") {
                if parsed != nil {
                    Button("Назад") { parsed = nil; error = nil }
                } else if !loading {
                    Button { pick() } label: { Label("Открыть файл…", systemImage: "folder") }
                }
            }
            if let parsed { preview(parsed) } else {
                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        Text("Функция").fontWeight(.medium)
                        Picker("Функция", selection: $focus) {
                            Text("Определить по имени").tag("")
                            ForEach(state.groups, id: \.title) { group in
                                Section(group.title) { ForEach(group.tools) { Text($0.name).tag($0.name) } }
                            }
                        }.labelsHidden().frame(maxWidth: 250)
                        Spacer()
                        if !sources.isEmpty { Button("Перейти к тексту") { sources = []; error = nil } }
                        else {
                            Menu("Пустой шаблон") {
                                Button("Вставить в конец") {
                                    text += (text.clean.isEmpty ? "" : "\n---\n") + TextImport.template(focus: chosen)
                                }
                                Button("Сохранить TXT…") {
                                    do { try saveFile(Data(TextImport.template(focus: chosen).utf8), named: "Примеры.txt") }
                                    catch { self.error = error.localizedDescription }
                                }
                            }.fixedSize()
                        }
                    }
                    if sources.isEmpty {
                        TextArea(text: $text, prompt: "Вставьте заполненный бланк или готовые примеры.", mono: true, minHeight: 170, autofocus: true)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 11) {
                                ForEach(sources, id: \.self) { url in
                                    Label(url.lastPathComponent, systemImage: "doc.text").lineLimit(1).truncationMode(.middle).help(url.path)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).panel()
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("TXT, TSV, JSON и JSONL").fontWeight(.medium)
                        Text("В TXT пишите «Запрос» и «Ответ» с новой строки и ставьте двоеточие после названия поля. Для вызова добавьте «Функция», «Аргументы» в JSON и при необходимости «Результат». Разделяйте примеры строкой из трёх дефисов.").muted().lineSpacing(2)
                        Text("TSV принимает две колонки. JSON — диалоги messages или пары prompt и completion.").muted()
                    }
                }.padding(20).disabled(loading).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            ModalFooter(error: error) {
                if loading { ProgressView().controlSize(.small) }
                if let parsed {
                    Button("Добавить в набор") { commit(parsed) }.mainAction().keyboardShortcut(.defaultAction)
                        .disabled(!(1...parsed.count).contains(limit))
                } else {
                    Button("Проверить") { analyze() }.mainAction().keyboardShortcut(.defaultAction)
                        .disabled(loading || (sources.isEmpty && text.clean.isEmpty))
                }
            }
        }
        .frame(width: 732, height: 566)
        .onAppear { if !sources.isEmpty && parsed == nil { analyze() } }
        .onDisappear { work?.cancel() }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, !loading else { return false }
            sources = urls; parsed = nil; analyze()
            return true
        }
    }

    private func preview(_ examples: [StudioRecord]) -> some View {
        let valid = examples.prefix(max(0, limit)).filter(\.suitable).count
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Добавить первые").fontWeight(.medium)
                NumberEntry(value: $limit, range: 1...examples.count)
                Text("из \(examples.count)")
                Spacer()
                Toggle("Включить корректные в обучение", isOn: $includeValid).toggleStyle(.checkbox)
            }
            HStack {
                Label("Готово \(valid)", systemImage: "checkmark.circle").foregroundStyle(Color.brand)
                if valid < limit {
                    Label("На проверку \(limit - valid)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                Spacer()
                Text(state.index.current.name).lineLimit(1).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(examples.prefix(max(0, limit)).enumerated()), id: \.element.id) { index, row in
                        HStack(alignment: .top, spacing: 12) {
                            Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.title).fontWeight(.medium).lineLimit(1)
                                Text(row.detail).lineLimit(2).font(.callout).foregroundStyle(row.issue == nil ? Color.secondary : .orange)
                            }
                            Spacer(minLength: 0)
                            if row.callCount > 0 { Label("\(row.callCount)", systemImage: "wrench").chip(.brand) }
                        }.padding(.vertical, 11)
                        Divider()
                    }
                }.padding(.horizontal, 12)
            }.background(Color.paper, in: RoundedRectangle(cornerRadius: 12))
            Text("Проверяется структура и соответствие аргументов схеме. Смысл ответов можно проверить и исправить после добавления.").muted()
        }.padding(20)
    }

    private func pick() {
        let files = openRecords()
        if !files.isEmpty { sources = files; analyze() }
    }

    private func analyze() {
        let files = sources
        let input = text
        let tool = chosen
        let tools = state.catalog
        loading = true
        error = nil
        work = Task {
            let parser = Task.detached(priority: .userInitiated) { () throws -> [StudioRecord] in
                if files.isEmpty {
                    guard input.utf8.count <= 64 * 1_048_576 else { throw SuperGemError("Добавляйте текст частями до 64 МБ.") }
                    return StudioExchange.imported(input, catalog: tools, focus: tool)
                }
                var records = [StudioRecord]()
                var bytes = 0
                for url in files {
                    try Task.checkCancellation()
                    let raw = try StudioExchange.load(url)
                    bytes += raw.utf8.count
                    guard bytes <= 64 * 1_048_576 else { throw SuperGemError("Добавляйте файлы частями до 64 МБ.") }
                    records += StudioExchange.imported(raw, catalog: tools, focus: tool, origin: url.lastPathComponent)
                }
                return records
            }
            defer { loading = false }
            do {
                let examples = try await withTaskCancellationHandler(operation: { try await parser.value }, onCancel: { parser.cancel() })
                try Task.checkCancellation()
                guard !examples.isEmpty else { throw SuperGemError("Нет примеров. Заполните поля или выберите другой файл.") }
                limit = examples.count
                parsed = examples
            } catch { self.error = error.localizedDescription }
        }
    }

    private func commit(_ input: [StudioRecord]) {
        let rows = input.prefix(limit).map { source in
            var row = source
            if !includeValid { row.included = false }
            return row
        }
        do {
            try state.add(rows)
            dismiss()
            state.inform("Добавлено \(exampleCount(rows.count))")
        } catch { self.error = error.localizedDescription }
    }
}
