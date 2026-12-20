import SwiftUI

struct RecordEditor: View {
    @Environment(StudioState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State var row: StudioRecord
    let initialFocus: UUID?
    @State private var include = true
    @State private var showingTools = false
    @State private var toolSearch = ""
    @State private var error: String?
    @State private var raw: String?
    @State private var advanced = false
    @State private var scrollTo: UUID?

    private var position: Int? { state.rows.firstIndex { $0.id == row.id } }

    private var focusID: UUID? {
        if let initialFocus, row.messages.contains(where: { $0.id == initialFocus }) { return initialFocus }
        return row.messages.first(where: { $0.role == (row.attempt == nil ? .user : .assistant) })?.id
    }

    private var next: StudioRecord? {
        guard let position else { return nil }
        return state.rows.dropFirst(position + 1).first
    }

    var body: some View {
        VStack(spacing: 0) {
            ModalTitle(position.map { "Пример \($0 + 1) из \(state.rows.count)" } ?? "Новый пример") {
                if raw == nil {
                    Button {
                        showingTools.toggle()
                    } label: { Label("Функции · \(row.tools.count)", systemImage: "wrench.and.screwdriver") }
                        .popover(isPresented: $showingTools, arrowEdge: .bottom) {
                            ToolChecklist(selected: toolSelection, search: $toolSearch, extra: row.tools)
                                .environment(state).frame(width: 298, height: 382)
                        }
                    Menu {
                        Button("Добавить инструкцию") { insertSystem() }.disabled(row.messages.first?.role == .system)
                        if row.messages.contains(where: { !$0.calls.isEmpty }) {
                            Toggle("Показать текст перед вызовами", isOn: $advanced)
                        }
                        Divider()
                        Button("Открыть JSON") { openJSON() }
                    } label: { Image(systemName: "ellipsis.circle") }.menuIndicator(.hidden).fixedSize()
                } else {
                    Button("Разобрать текст") { parseRaw() }
                }
            }
            if raw != nil {
                VStack(alignment: .leading, spacing: 12) {
                    if let issue = row.issue { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    TextArea(text: Binding(get: { raw ?? "" }, set: { raw = $0 }), prompt: "Один пример в TXT, TSV или JSON", mono: true, autofocus: true)
                    Text("Исправьте текст и нажмите «Разобрать текст», чтобы вернуться к форме.").muted()
                }.padding(20)
            } else { dialog }
            HStack(spacing: 14) {
                if raw == nil {
                    Toggle("Для обучения", isOn: $include)
                        .toggleStyle(.checkbox)
                    Spacer()
                    Button { addTurns() } label: { Label("Ещё запрос и ответ", systemImage: "plus") }.buttonStyle(.borderless)
                } else { Spacer() }
            }.padding(.horizontal, 21).padding(.vertical, 11)
            ModalFooter(error: error) {
                if row.issue != nil || error != nil || raw != nil {
                    Button("В черновики") { save(draft: true) }
                }
                if next != nil {
                    Button("Сохранить и далее") { save(advance: true) }.keyboardShortcut(.return, modifiers: [.command])
                }
                Button("Сохранить") { save() }.mainAction().keyboardShortcut("s")
            }
        }
        .frame(width: 768, height: 610)
        .onAppear {
            include = row.suitable || (row.issue != nil && row.phone == nil && row.attempt == nil)
            raw = row.rawDraft
        }
    }

    private var dialog: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach($row.messages) { $message in
                        VStack(alignment: .leading, spacing: 11) {
                            messageHeader($message)
                            if !message.calls.isEmpty {
                                ForEach(message.calls.indices, id: \.self) { i in
                                    callFields(message: $message, index: i)
                                }
                            }
                            if message.calls.isEmpty || !message.text.isEmpty || advanced {
                                TextArea(text: $message.text, prompt: prompt(message), mono: message.role == .tool,
                                         minHeight: message.role == .tool ? 63 : 75,
                                         autofocus: focusID == message.id)
                                    .frame(height: message.text.count > 250 ? 142 : 80)
                            }
                            if message.role == .tool { resultOptions($message) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).panel(14).id(message.id)
                    }
                    if row.messages.isEmpty { Text("Добавьте запрос и ответ.").muted() }
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            .onAppear {
                if let initialFocus { reader.scrollTo(initialFocus, anchor: .top) }
            }
            .onChange(of: scrollTo) { _, target in if let target { reader.scrollTo(target, anchor: .center) } }
        }
    }

    private func prompt(_ message: StudioMessage) -> String {
        switch message.role {
        case .system: "Системная инструкция для этого диалога"
        case .user: "Что пишет пользователь"
        case .assistant: message.calls.isEmpty ? "Как должна ответить модель" : "Текст перед вызовом"
        case .tool: "Что вернула функция"
        }
    }

    private func messageHeader(_ message: Binding<StudioMessage>) -> some View {
        let current = message.wrappedValue
        return HStack(spacing: 11) {
            Label(current.role.caption, systemImage: current.role.icon).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(current.role == .assistant ? Color.brand : .primary)
            Spacer()
            if current.role == .user {
                if let date = current.sentAt {
                    DatePicker("Время", selection: Binding(get: { message.wrappedValue.sentAt ?? date },
                                                            set: { message.wrappedValue.sentAt = $0 })).labelsHidden().controlSize(.small)
                    Button { message.wrappedValue.sentAt = nil } label: { Image(systemName: "xmark.circle") }.smallIcon("Убрать время")
                } else {
                    Button { message.wrappedValue.sentAt = Date() } label: { Label("Время запроса", systemImage: "clock") }
                        .buttonStyle(.borderless)
                }
            }
            if current.role == .assistant {
                Menu {
                    ForEach(state.groups, id: \.title) { group in
                        Menu(group.title) { ForEach(group.tools) { tool in
                            Button(tool.name) { addCall(tool, to: current.id) }
                        } }
                    }
                    let extra = row.tools.filter { t in !state.catalog.contains { $0.name == t.name } }
                    if !extra.isEmpty {
                        Section("Из файла") {
                            ForEach(extra) { tool in Button(tool.name) { addCall(tool, to: current.id) } }
                        }
                    }
                } label: { Label("Вызов функции", systemImage: "plus") }.fixedSize()
            }
            if row.messages.count > 2 || row.messages.first?.role == .system || row.issue != nil {
                Button { row.messages.removeAll { $0.id == current.id } } label: {
                    Image(systemName: "minus.circle")
                }.smallIcon("Убрать сообщение")
            }
        }
    }

    @ViewBuilder private func callFields(message: Binding<StudioMessage>, index: Int) -> some View {
        let calls = message.wrappedValue.calls
        if calls.indices.contains(index) {
            let call = calls[index]
            let spec = row.tools.first(where: { $0.name == call.name })
            let value = Binding<StudioCall>(
                get: { message.wrappedValue.calls.indices.contains(index) ? message.wrappedValue.calls[index] : call },
                set: { if message.wrappedValue.calls.indices.contains(index) { message.wrappedValue.calls[index] = $0 } }
            )
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "wrench").foregroundStyle(Color.brand)
                    Menu {
                        ForEach(state.groups, id: \.title) { group in
                            Menu(group.title) { ForEach(group.tools) { t in
                                Button(t.name) { makeVisible(t); value.wrappedValue.name = t.name }
                            } }
                        }
                    } label: { Text(call.name).font(.system(.body, design: .monospaced)) }.fixedSize()
                    Spacer()
                    if !row.messages.contains(where: { $0.resultFor == call.id }) {
                        Button("Добавить результат") { addResult(call.id, to: message.wrappedValue.id) }.buttonStyle(.link)
                    }
                    Button {
                        message.wrappedValue.calls.remove(at: index)
                        row.messages.removeAll { $0.role == .tool && $0.resultFor == call.id }
                    } label: { Image(systemName: "minus.circle") }.smallIcon("Убрать вызов и его результат")
                }
                if spec == nil { Text("Описание функции не найдено. Проверьте её имя и список функций.").foregroundStyle(.orange) }
                if spec != nil, let menu = message.wrappedValue.availableTools, !menu.contains(call.name) {
                    HStack {
                        Text("В исходном меню этого шага функции нет.").foregroundStyle(.orange)
                        Button("Добавить в меню шага") {
                            message.wrappedValue.availableTools?.append(call.name)
                        }.buttonStyle(.link)
                    }
                }
                ArgumentsEditor(call: value, spec: spec).id(call.id + call.name)
            }.padding(12).background(Color.ink, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder private func resultOptions(_ message: Binding<StudioMessage>) -> some View {
        let calls = row.messages.prefix(while: { $0.id != message.wrappedValue.id }).flatMap(\.calls)
        HStack(spacing: 10) {
            let refs = calls.enumerated().map { ($0.offset, $0.element) }
            if calls.count > 1 || !calls.contains(where: { $0.id == message.wrappedValue.resultFor }) {
                Picker("Для вызова", selection: Binding(get: { message.wrappedValue.resultFor ?? "" },
                                                   set: { message.wrappedValue.resultFor = $0 })) {
                    Text("Выберите вызов").tag("")
                    ForEach(refs, id: \.0) { i, c in Text("\(i + 1) · \(c.name)").tag(c.id) }
                }.frame(maxWidth: 300)
            } else { Text(calls.first?.name ?? "").font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary) }
            Spacer()
            Menu {
                ForEach(row.tools) { t in
                    Toggle(t.name, isOn: Binding(get: { message.wrappedValue.introduced.contains(t.name) }, set: {
                        row.setIntroduction(of: t.name, by: message.wrappedValue.id, enabled: $0)
                    }))
                }
            } label: { Text("Открывает функции · \(message.wrappedValue.introduced.count)") }
                .fixedSize().help("Укажите функции, которые становятся доступны только после получения этого результата.")
        }
    }

    private var toolSelection: Binding<Set<String>> {
        Binding(get: { Set(row.tools.map(\.name)) }, set: { names in
            let additions = names.subtracting(row.tools.map(\.name)).sorted()
            for i in row.messages.indices {
                row.messages[i].introduced.removeAll { !names.contains($0) }
                if let before = row.messages[i].availableTools {
                    row.messages[i].availableTools = before.filter(names.contains) + additions
                }
            }
            row.tools.removeAll { !names.contains($0.name) }
            for tool in state.catalog where names.contains(tool.name) { makeVisible(tool) }
        })
    }

    private func makeVisible(_ tool: StudioTool) {
        if !row.tools.contains(where: { $0.name == tool.name }) { row.tools.append(tool) }
    }
    private func insertSystem() {
        let message = StudioMessage(role: .system)
        row.messages.insert(message, at: 0)
        scrollTo = message.id
    }
    private func addTurns() {
        let pair = [StudioMessage(role: .user), StudioMessage(role: .assistant)]
        row.messages += pair
        scrollTo = pair[0].id
    }
    private func addCall(_ tool: StudioTool, to id: UUID) {
        guard let i = row.messages.firstIndex(where: { $0.id == id }) else { return }
        makeVisible(tool)
        row.messages[i].calls.append(StudioCall(name: tool.name))
    }
    private func addResult(_ ref: String, to id: UUID) {
        guard let i = row.messages.firstIndex(where: { $0.id == id }) else { return }
        var insert = i + 1
        while insert < row.messages.count && row.messages[insert].role == .tool { insert += 1 }
        let output = StudioMessage(role: .tool, resultFor: ref)
        row.messages.insert(output, at: insert)
        if insert + 1 == row.messages.count || row.messages[insert + 1].role != .assistant {
            row.messages.insert(.init(role: .assistant), at: insert + 1)
        }
        scrollTo = output.id
    }
    private func openJSON() {
        do {
            raw = try StudioJSON.encode(WireFormat.wire(row, forRepair: true), pretty: true)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    @discardableResult private func parseRaw() -> Bool {
        guard let raw else { return true }
        let rows = StudioExchange.imported(raw, catalog: state.catalog + row.tools)
        guard rows.count == 1, var parsed = rows.first, parsed.rawDraft == nil else {
            error = rows.count > 1 ? "Несколько примеров можно добавить через импорт." : rows.first?.issue ?? "Не найден пример."
            return false
        }
        parsed.origin = row.origin
        parsed.id = row.id
        parsed.created = row.created
        parsed.attempt = row.attempt
        parsed.phone = row.phone
        row = parsed
        self.raw = nil
        error = row.issue
        return true
    }
    private func save(draft: Bool = false, advance: Bool = false) {
        do {
            var record: StudioRecord
            if draft, let raw {
                record = row
                record.rawDraft = raw
                record.issue = "Текст ожидает проверки."
                record.included = false
            } else {
                guard parseRaw() else { return }
                record = row
                record.refreshIssue()
                if !draft, let problem = record.issue { error = problem; return }
                record.included = !draft && include
                if draft && record.issue == nil { record.issue = "Черновик ожидает проверки." }
            }
            let following = advance ? next : nil
            try state.save(record)
            if let following {
                state.chosen = following.id
                row = following
                raw = following.rawDraft
                include = following.suitable || (following.issue != nil && following.phone == nil && following.attempt == nil)
                error = nil
                scrollTo = following.messages.first?.id
            } else { dismiss() }
        } catch { self.error = error.localizedDescription }
    }
}
