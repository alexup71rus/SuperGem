import SwiftUI

struct ToolsPage: View {
    @Environment(StudioState.self) private var state
    @State private var search = ""
    var body: some View {
        let groups = state.groups.compactMap { section -> (title: String, tools: [StudioTool])? in
            let items = section.tools.filter {
                search.clean.isEmpty || section.title.localizedStandardContains(search.clean) ||
                $0.name.localizedStandardContains(search.clean) || $0.summary.localizedStandardContains(search.clean)
            }
            return items.isEmpty ? nil : (section.title, items)
        }
        let current = groups.flatMap(\.tools).first(where: { $0.name == state.toolName }) ?? groups.first?.tools.first
        VStack(spacing: 0) {
            BlockHeader("Инструменты", "Схемы функций для подготовки примеров") {
                Button { state.sheet = .tool(nil) } label: { Label("Добавить инструмент", systemImage: "plus") }
                    .controlSize(.large).disabled(state.run.busy)
            }
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 6) {
                    StudioSearch(text: $search, placeholder: "Имя или описание").padding(.horizontal, 13).padding(.top, 14)
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(groups, id: \.title) { group in
                                    Text(group.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                        .padding(.leading, 10).padding(.top, 10).padding(.bottom, 4)
                                    ForEach(group.tools) { item in
                                        let active = item.name == current?.name
                                        ListItem(active: active) { state.toolName = item.name } content: {
                                            Text(item.name).lineLimit(1).font(.system(size: 12.5, weight: active ? .semibold : .regular, design: .monospaced))
                                                .foregroundStyle(active ? Color.brand : .primary)
                                        }.id(item.name).help(item.summary)
                                    }
                                }
                            }.padding(.horizontal, 9).padding(.bottom, 16)
                        }.onChange(of: state.toolName, initial: true) { _, value in
                            if let value {
                                if !groups.flatMap(\.tools).contains(where: { $0.name == value }) { search = "" }
                                reader.scrollTo(value)
                            }
                        }
                    }
                }.frame(width: 248).background(Color.paper.opacity(0.58))
                Divider()
                if let current { ToolDetail(tool: current).id(current.id) }
                else {
                    EmptyPanel("magnifyingglass", "Инструмент не найден", "Попробуйте другое имя или описание.") {
                        Button("Очистить поиск") { search = "" }
                    }
                }
            }
        }
    }
}

private struct ToolDetail: View {
    @Environment(StudioState.self) private var state
    let tool: StudioTool
    @State private var copied = false
    @State private var showingArguments = false

    var body: some View {
        let custom = state.index.customTools.contains { $0.id == tool.id }
        let filter = RecordFilter.tool(tool.name)
        let count = state.rows.count(where: filter.includes)
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                Text(tool.name).font(.system(size: 21, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled).lineLimit(2)
                if !tool.summary.isEmpty { Text(tool.summary).lineSpacing(3).textSelection(.enabled) }
                Menu("Действия с инструментом") {
                    Button("Создать варианты вручную…") { state.sheet = .variants(tool) }
                    Button("Импорт для инструмента…") { state.sheet = .input(tool, []) }
                    Button("Шаблон для инструмента…") { state.sheet = .template(tool) }
                    if custom {
                        Divider()
                        Button("Изменить инструмент…") { state.sheet = .tool(tool) }
                        Button("Удалить инструмент…", role: .destructive) { state.removeTool(tool) }
                    }
                }.fixedSize().disabled(state.run.busy)
                HStack {
                    Text("В текущем наборе").heading()
                    Spacer()
                    if count > 0 {
                        Button(exampleCount(count)) {
                            state.showRecords(in: state.index.active, filter: filter)
                        }.buttonStyle(.link)
                    } else { Text("Нет примеров").foregroundStyle(.secondary) }
                }
                DisclosureGroup("Аргументы функции", isExpanded: $showingArguments) {
                    arguments.padding(.top, 12)
                }.panel()
            }.frame(maxWidth: 650, alignment: .leading).padding(25).frame(maxWidth: .infinity)
        }
    }

    private var arguments: some View {
        let schema = (try? tool.spec().schema) ?? [:]
        let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
        let required = schema["required"] as? [String] ?? []
        return VStack(alignment: .leading, spacing: 12) {
            Button { copySchema() } label: {
                Label(copied ? "Скопировано" : "Скопировать JSON", systemImage: copied ? "checkmark" : "doc.on.doc")
            }.buttonStyle(.borderless)
            if properties.isEmpty { Text("Вызов без параметров").muted() }
            ForEach(properties.keys.sorted(), id: \.self) { name in
                let property = properties[name] ?? [:]
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(name).font(.system(.body, design: .monospaced).weight(.medium)).textSelection(.enabled)
                        Spacer()
                        if required.contains(name) { Text("Обязательно").foregroundStyle(Color.brand).font(.caption) }
                        Text((property["type"] as? String) ?? "JSON").chip()
                    }
                    if let summary = property["description"] as? String { Text(summary).muted() }
                    if let choices = property["enum"] as? [String] { Text(choices.joined(separator: " · ")).muted() }
                }
            }
            if tool.needsTime { Label("Учитывает время запроса", systemImage: "clock").muted() }
        }
    }

    private func copySchema() {
        state.attempt {
            copyText(try WireFormat.schema([tool]))
            copied = true
            Task { try? await Task.sleep(for: .seconds(2)); copied = false }
        }
    }
}

struct VariantsSheet: View {
    @Environment(StudioState.self) private var state
    @Environment(\.dismiss) private var dismiss
    var tool: StudioTool
    @State private var count = 1
    @State private var full = true
    @State private var error: String?
    var body: some View {
        VStack(spacing: 0) {
            ModalTitle("Добавить варианты")
            VStack(alignment: .leading, spacing: 17) {
                Text(tool.name).font(.system(.title3, design: .monospaced).weight(.semibold)).lineLimit(2)
                Picker("Структура", selection: $full) {
                    Text("Вызов, результат и ответ").tag(true)
                    Text("Только вызов").tag(false)
                }.pickerStyle(.radioGroup)
                HStack {
                    Text("Количество вариантов")
                    Spacer()
                    NumberEntry(value: $count, range: 1...500)
                }
                Text("Studio свяжет вызов и результат. Введите свои данные для каждого варианта. Незаполненные черновики не попадут в обучение.").muted()
            }.padding(22)
            ModalFooter(error: error) {
                Button("Создать и заполнить") {
                    do {
                        let batch = (0..<count).map { _ in StudioRecord.scenario(tool, full: full) }
                        try state.add(batch)
                        state.pendingSheet = .edit(batch[0])
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.mainAction().keyboardShortcut(.defaultAction).disabled(!(1...500).contains(count))
            }
        }.frame(width: 452)
    }
}

private struct ParameterField: Identifiable {
    static let kinds = ["string", "integer", "number", "boolean", "object", "array"]
    var id = UUID()
    var name = ""
    var kind = "string"
    var needed = true
    var summary = ""

    // Keep an advanced schema in JSON mode when converting it to fields would lose constraints.
    static func form(_ text: String) -> [Self]? {
        guard let schema = try? StudioJSON.object(text, field: "Параметры"),
              (try? SkillSchema.check(schema)) != nil, schema["type"] as? String == "object",
              Set(schema.keys).isSubset(of: ["type", "properties", "required", "additionalProperties"]),
              schema["additionalProperties"] as? Bool == false,
              let properties = schema["properties"] as? [String: StudioJSON.Object] else { return nil }
        let required = schema["required"] as? [String] ?? []
        guard Set(required).count == required.count else { return nil }
        var fields = [Self]()
        for key in required + properties.keys.filter({ !required.contains($0) }).sorted() {
            guard let property = properties[key], Set(property.keys).isSubset(of: ["type", "description"]),
                  property["description"] == nil || property["description"] is String,
                  let kind = property["type"] as? String, kinds.contains(kind) else { return nil }
            fields.append(Self(name: key, kind: kind, needed: required.contains(key),
                               summary: property["description"] as? String ?? ""))
        }
        return fields
    }
}

struct ToolEditor: View {
    @Environment(StudioState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var item: StudioTool
    @State private var fields: [ParameterField] = []
    @State private var raw: Bool
    @State private var error: String?
    private let creating: Bool

    init(_ value: StudioTool?) {
        _item = State(initialValue: value ?? .init(name: "", summary: "", parameters: #"{"type":"object","properties":{},"additionalProperties":false}"#))
        let simple = value.flatMap { ParameterField.form($0.parameters) }
        _fields = State(initialValue: simple ?? [])
        _raw = State(initialValue: value != nil && simple == nil)
        creating = value == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ModalTitle(creating ? "Новый инструмент" : "Изменить инструмент") {
                Button("Загрузить JSON…") { loadSchema() }
            }
            VStack(alignment: .leading, spacing: 13) {
                TextField("Имя функции", text: $item.name).controlSize(.large).font(.system(.body, design: .monospaced))
                TextField("Что делает инструмент", text: $item.summary, axis: .vertical).lineLimit(2...4).controlSize(.large)
                HStack {
                    Text("Аргументы").heading()
                    Spacer()
                    if raw {
                        if let simple = ParameterField.form(item.parameters) {
                            Button("По полям") { fields = simple; raw = false; error = nil }.buttonStyle(.link)
                        }
                    } else {
                        Button("Редактировать JSON") {
                            do { item.parameters = try schema(); raw = true; error = nil }
                            catch { self.error = error.localizedDescription }
                        }.buttonStyle(.link)
                        Button { fields.append(.init()) } label: { Label("Поле", systemImage: "plus") }
                    }
                }
                if raw {
                    TextArea(text: $item.parameters, prompt: "JSON Schema параметров функции", mono: true)
                    Text("Здесь можно указать вложенные объекты, списки и ограничения параметров.").muted()
                } else {
                    ScrollView {
                        if fields.isEmpty {
                            Button("Добавить первый аргумент") { fields.append(.init()) }.buttonStyle(.link).padding(.top, 65)
                        } else {
                            ForEach($fields) { $field in
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack {
                                        TextField("Имя аргумента", text: $field.name)
                                        Picker("Тип", selection: $field.kind) {
                                            ForEach(ParameterField.kinds, id: \.self) { Text($0) }
                                        }.labelsHidden().frame(width: 110)
                                        Toggle("Обязательный", isOn: $field.needed)
                                        Button { let id = field.id; fields.removeAll { $0.id == id } } label: { Image(systemName: "minus.circle") }.smallIcon("Убрать поле")
                                    }
                                    TextField("Описание аргумента для модели (необязательно)", text: $field.summary, axis: .vertical)
                                        .lineLimit(1...3)
                                }.padding(.vertical, 4)
                            }
                        }
                    }.frame(maxWidth: .infinity).panel(12)
                }
                Toggle("Учитывать время запроса", isOn: $item.needsTime)
                if !creating { Text("В сохранённых примерах останется прежняя схема.").muted() }
                Text("Функция добавится в Studio. Исполнение в SuperGem требует отдельной реализации.").muted()
            }.padding(21)
            ModalFooter(error: error) {
                Button(creating ? "Создать" : "Сохранить") { save() }.mainAction().keyboardShortcut("s")
                    .disabled(item.name.clean.isEmpty)
            }
        }.frame(width: 595, height: 565)
    }

    private func schema() throws -> String {
        var entries = StudioJSON.Object()
        var required = [String]()
        for field in fields {
            let name = field.name.clean
            guard StudioJSON.validName(name), entries[name] == nil else { throw SuperGemError("Проверьте имена полей и уберите повторы.") }
            var property = ["type": field.kind]
            if !field.summary.clean.isEmpty { property["description"] = field.summary }
            entries[name] = property
            if field.needed { required.append(name) }
        }
        let result: StudioJSON.Object = ["type": "object", "properties": entries, "required": required, "additionalProperties": false]
        return try StudioJSON.encode(result, pretty: true)
    }

    private func loadSchema() {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = [.json, .plainText]
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        do {
            let data = try StudioExchange.load(url)
            if let obj = try? StudioJSON.object(data, field: "Параметры"), obj["type"] as? String == "object" {
                item.parameters = data
            } else {
                let specs = try WireFormat.readTools(data)
                guard specs.count == 1, var spec = specs.first else { throw SuperGemError("Выберите описание одной функции.") }
                spec.id = item.id
                item = spec
            }
            raw = true
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        do {
            if !raw { item.parameters = try schema() }
            item.name = item.name.clean
            item.summary = item.summary.clean
            try state.saveTool(item)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
