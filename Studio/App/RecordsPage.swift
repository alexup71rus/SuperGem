import SwiftUI

struct RecordsPage: View {
    @Environment(StudioState.self) private var state
    @State private var hovering = false

    var body: some View {
        @Bindable var state = state
        let current = state.index.current
        let matches = state.datasets.filter { !state.isStarter($0) }
        VStack(spacing: 0) {
            BlockHeader("Наборы") {
                if !state.isStarter(current) {
                    Button { state.sheet = .phoneImport } label: {
                        Label("Забрать чат с iPhone", systemImage: "iphone")
                    }.mainAction().disabled(state.run.busy)
                }
                Menu {
                    Button("Новый набор…") { state.sheet = .newSet }
                    Divider()
                    Button("Пример вручную…") { state.sheet = .edit(.blank()) }
                    Button("Вставить текст…") { state.sheet = .input(nil, []) }
                    Button("Открыть файл…") { state.acceptFiles(openRecords()) }
                    Divider()
                    Button("Инструменты…") { state.page = .tools }
                    Button("Шаблон набора…") { state.sheet = .template(nil) }
                } label: { Label("Добавить", systemImage: "plus") }
                    .disabled(state.run.busy)
            }
            Divider()
            if state.isStarter(current) {
                EmptyPanel("iphone", "Начните с чата на iPhone", "Подключите iPhone кабелем и дождитесь ответа SuperGem. В Studio можно проверить вызовы инструментов, исправить ответы и выбрать примеры для обучения.") {
                    Button("Забрать чат с iPhone") { state.sheet = .phoneImport }.mainAction().disabled(state.run.busy)
                }
            } else {
                HStack(spacing: 0) {
                    VStack(spacing: 10) {
                        StudioSearch(text: $state.datasetQuery, placeholder: "По названию").padding(.horizontal, 12).padding(.top, 14)
                        if matches.isEmpty { Text("Нет совпадений").muted().padding(.top, 10) }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(matches) { dataset in
                                    ListItem(active: current.id == dataset.id) {
                                        state.selectSet(dataset.id)
                                    } content: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(dataset.name).fontWeight(.medium).lineLimit(2)
                                            Text(exampleCount(state.datasetCounts[dataset.id] ?? 0)).muted()
                                        }.multilineTextAlignment(.leading)
                                    }.disabled(state.run.busy && current.id != dataset.id)
                                }
                            }.padding(.horizontal, 8)
                        }
                    }.frame(width: 223).background(Color.paper.opacity(0.55))
                    Divider()
                    if !matches.contains(where: { $0.id == current.id }) {
                        EmptyPanel("magnifyingglass", matches.isEmpty ? "Набор не найден" : "Выберите набор",
                                   matches.isEmpty ? "Измените запрос или очистите строку поиска." : "Откройте один из найденных наборов слева.")
                    } else { contents.id(current.id) }
                }
            }
        }
        .overlay {
            if hovering {
                RoundedRectangle(cornerRadius: 16).strokeBorder(Color.brand, style: StrokeStyle(lineWidth: 2, dash: [8,6]))
                    .padding(9).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { files, _ in
            guard !files.isEmpty, !state.run.busy else { return false }
            state.acceptFiles(files)
            return true
        } isTargeted: { hovering = $0 }
    }

    private var contents: some View {
        @Bindable var state = state
        let shown = state.displayed
        let count = state.ready.count
        return VStack(spacing: 0) {
            HStack(spacing: 11) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.index.current.name).font(.title3.bold()).lineLimit(2).textSelection(.enabled)
                    Text("Для обучения · \(state.selection.includedCount) из \(state.rows.count)").muted()
                }
                Spacer(minLength: 4)
                Menu {
                    Button("Переименовать…") { state.sheet = .rename }
                    Button("Экспорт выбранных в JSONL…") { state.exportRows() }.disabled(count == 0)
                    Divider()
                    if !shown.isEmpty {
                        Button("Включить показанные в обучение") { state.include(shown, value: true) }
                            .disabled(!shown.contains { $0.issue == nil && $0.attempt?.failure == nil && !$0.suitable })
                        Button("Исключить показанные из обучения") { state.include(shown, value: false) }
                        Button("Удалить показанные примеры…", role: .destructive) { state.remove(shown) }
                        Divider()
                    }
                    Button("Удалить набор…", role: .destructive) { state.deleteSet() }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(state.run.busy).accessibilityLabel("Действия с набором")
                Button(state.startingVersionID == nil ? "Обучить LoRA…" : "Дообучить LoRA…") { state.openTraining() }
                    .mainAction().disabled(state.run.busy)
                    .help("Добавить этот набор к выбранным и настроить обучение")
            }.padding(.horizontal, 20).padding(.vertical, 14)
            if !state.rows.isEmpty {
                HStack(spacing: 12) {
                    StudioSearch(text: $state.search, placeholder: "Запрос, ответ или функция")
                    Picker("Показать", selection: $state.filter) {
                        ForEach(RecordFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().frame(width: 155)
                }.padding(.horizontal, 20).padding(.bottom, 12)
            }
            Divider()
            if shown.isEmpty {
                if state.rows.isEmpty {
                    EmptyPanel("tray", "Набор пуст", "Заберите чат с iPhone или нажмите «Добавить».")
                } else {
                    EmptyPanel("magnifyingglass", "Нет подходящих ответов", "Измените запрос или отключите фильтр.") {
                        Button("Сбросить фильтры") { state.filter = .all; state.search = "" }
                    }
                }
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            if count == 0 && state.rows.contains(where: { $0.phone != nil || $0.attempt != nil }) {
                                Label("Отметьте нужные ответы галочкой «Для обучения».", systemImage: "checkmark.square")
                                    .muted()
                            }
                            ForEach(shown) { row in
                                ConversationItem(row: row, disconnected: state.selection.disconnected.contains(row.id)).id(row.id)
                                Divider()
                            }
                        }.padding(.vertical, 19).padding(.horizontal, 20)
                    }
                    .onChange(of: state.chosen, initial: true) { _, id in if let id, id != shown.first?.id { reader.scrollTo(id, anchor: .top) } }
                }
            }
        }
    }
}
