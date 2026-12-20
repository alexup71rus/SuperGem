import SwiftUI

struct ConversationItem: View {
    @Environment(StudioState.self) private var state
    let row: StudioRecord
    var disconnected = false
    @State private var showOriginal = false
    @State private var showContext = false

    private var original: [StudioMessage]? { row.phone?.originalMessages ?? row.attempt?.originalMessages }
    private var problem: String? { row.attempt?.failure ?? row.issue }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let raw = row.rawDraft {
                Text(raw).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            } else {
                if row.phone != nil {
                    HStack {
                        Label(row.phone?.previousID == nil ? "Начало чата" : "Продолжение", systemImage: "iphone")
                        if let hash = row.phone?.modelSHA256,
                           let model = ModelFile.featured.first(where: { $0.id == hash }) {
                            Text("· " + model.displayName).lineLimit(1)
                        }
                        Spacer()
                        Text(row.created, format: .dateTime.day().month().year().hour().minute())
                    }.font(.caption).foregroundStyle(.secondary)
                    if problem == nil && !showOriginal {
                        DisclosureGroup("Контекст обучения", isExpanded: $showContext) {
                            if showContext, let dialog = state.dialogForComparison(row) {
                                PhoneContextView(dialog: dialog, ids: Set(row.messages.map(\.id)))
                            }
                        }.font(.callout)
                    }
                }
                MessageList(messages: showOriginal ? original ?? row.messages : row.messages,
                            editRequest: showOriginal || state.run.busy ? nil : { state.sheet = .edit(row, focus: $0) })
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
            } else if disconnected {
                Label("Пропущено при отборе. Проверьте предыдущую часть диалога и список функций.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            HStack(spacing: 13) {
                Toggle("Для обучения", isOn: Binding(get: { row.suitable }, set: { state.include([row], value: $0) }))
                    .toggleStyle(.checkbox).disabled(problem != nil || showOriginal)
                Button(problem == nil ? "Изменить" : "Исправить") { state.sheet = .edit(row) }
                    .buttonStyle(.link).disabled(showOriginal)
                if original != nil {
                    Button(showOriginal ? "К правке" : "Оригинал") { showOriginal.toggle() }
                        .buttonStyle(.link).font(.callout)
                }
                Spacer(minLength: 4)
                Text(row.origin ?? "Вручную").lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                Menu {
                    Button("Дублировать…") { state.sheet = .edit(row.copy()) }
                    Button("Скопировать JSON") {
                        state.attempt { copyText(try StudioJSON.encode(WireFormat.wire(row), pretty: true)) }
                    }.disabled(problem != nil)
                    Divider()
                    Button("Удалить пример…", role: .destructive) { state.remove([row]) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Другие действия")
            }.disabled(state.run.busy)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MessageList: View {
    let messages: [StudioMessage]
    let editRequest: ((UUID) -> Void)?

    var body: some View {
        let calls = messages.flatMap(\.calls)
        ForEach(messages) { message in
            if message.role == .user {
                HStack {
                    Spacer(minLength: 30)
                    if let editRequest {
                        Button { editRequest(message.id) } label: {
                            Image(systemName: "pencil").frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .smallIcon("Изменить запрос")
                    }
                    Text(message.text).lineSpacing(3).textSelection(.enabled)
                        .padding(.horizontal, 15).padding(.vertical, 11)
                        .background(Color.brand.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                }
            } else if message.role == .assistant {
                if !message.text.isEmpty { Text(message.text).lineSpacing(4).textSelection(.enabled) }
                ForEach(Array(message.calls.enumerated()), id: \.offset) { _, call in
                    DisclosureGroup {
                        Text(call.arguments).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    } label: {
                        Label(name(for: call, in: calls), systemImage: "wrench.and.screwdriver")
                            .font(.system(.callout, design: .monospaced))
                        let summary = call.arguments.split(whereSeparator: \.isNewline).map { String($0).clean }.joined(separator: " ")
                        if summary != "{}" { Text(summary).font(.callout).lineLimit(1).foregroundStyle(.secondary) }
                    }.panel(11)
                }
            } else {
                let call = calls.first { $0.id == message.resultFor }
                DisclosureGroup {
                    Text(message.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
                    if !message.introduced.isEmpty {
                        Text("Открыты функции · " + message.introduced.joined(separator: ", ")).muted()
                    }
                } label: {
                    Label(call.map { "Результат · " + name(for: $0, in: calls) } ?? message.role.caption,
                          systemImage: message.role.icon).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func name(for call: StudioCall, in calls: [StudioCall]) -> String {
        guard calls.count > 1, let i = calls.firstIndex(where: { $0.id == call.id }) else { return call.name }
        return "\(i + 1) · \(call.name)"
    }
}

private struct PhoneContextView: View {
    let dialog: StudioRecord
    let ids: Set<UUID>

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let tools = try? dialog.checkedTools() {
                let targets = dialog.messages.indices.filter {
                    ids.contains(dialog.messages[$0].id) && dialog.messages[$0].role == .assistant
                }
                ForEach(Array(targets.enumerated()), id: \.offset) { round, i in
                    let visible = dialog.visibleTools(before: i, from: tools)
                    let prefix = dialog.promptMessages(before: i, visible: visible)
                    let previous = round == 0 ? nil : targets[round - 1]
                    let prior = previous.map { dialog.visibleTools(before: $0, from: tools) }
                    let system = prefix.first(where: { $0.role == .system })?.text ?? ""
                    let priorSystem = previous.flatMap { j in
                        dialog.promptMessages(before: j, visible: prior ?? []).first(where: { $0.role == .system })?.text
                    }
                    if !dialog.isTarget(i) {
                        Text(dialog.messages[i].generation?.source == .repair
                             ? "После подсказки приложения · только для контекста"
                             : "Шаг приложения · только для контекста").font(.caption).foregroundStyle(.secondary)
                    } else if round == 0 || !dialog.isTarget(targets[round - 1]) || system != priorSystem || visible.map(\.name) != prior?.map(\.name) {
                        if round > 0 { Divider() }
                        Text(round == 0 ? "Системная инструкция" : "Шаг \(round + 1)").fontWeight(.medium)
                        if system != priorSystem || (round > 0 && !dialog.isTarget(targets[round - 1])) { Text(system).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                        Text(timeDescription(prefix, tools: visible)).foregroundStyle(.secondary)
                        Text(visible.isEmpty ? "Без инструментов" : "Инструменты · " + visible.map(\.name).joined(separator: ", "))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if targets.contains(where: { dialog.messages[$0].generation?.thinking == true }) {
                    Text("На iPhone были включены рассуждения. Studio использует только видимые ответы без режима рассуждений.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if targets.contains(where: { dialog.messages[$0].guidance == nil }) {
                    Text("Инструкция восстановлена по доступным данным. В старом чате могли сохраниться только вызванные инструменты.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Модель учится на ответах и вызовах. Время, инструкции и результаты функций служат контекстом. Личные инструкции навыков и сводки чата не переносятся.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
    }

    private func timeDescription(_ prefix: [StudioMessage], tools: [ToolSpec]) -> String {
        let turns = prefix.filter { $0.role == .user }.compactMap { try? $0.turn() }
        guard let user = turns.last, user.sentAt != nil else { return "Метка времени отсутствует" }
        let formatted = Turn.withTimeContext(turns, preciseForLatest: tools.contains(where: \.needsMessageTimes), keepRequestTimes: true)
        if let latest = formatted.last, latest.text != user.text {
            return "Перед запросом · " + latest.text.prefix(while: { $0 != "\n" })
        }
        let first = Turn.withTimeContext([user], preciseForLatest: false)[0]
        return "Выше в диалоге · " + first.text.prefix(while: { $0 != "\n" })
    }
}
