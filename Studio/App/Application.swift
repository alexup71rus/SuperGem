import SwiftUI

@main enum StudioEntry {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == StudioWorker.flag {
            Task.detached { exit(await StudioWorker.run()) }
            dispatchMain()
        }
        StudioApplication.main()
    }
}

@MainActor final class StudioDelegate: NSObject, NSApplicationDelegate {
    #if STUDIO_PREVIEW
    let state = StudioState(root: PreviewRun.location)
    #else
    let state = StudioState()
    #endif

    func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool { false }
    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool { false }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if state.run.busy && !confirm("Остановить вычисление?", "Готовые адаптеры и сохранённые примеры останутся в библиотеке.", action: "Остановить и выйти") {
            sender.windows.first?.makeKeyAndOrderFront(nil)
            return .terminateCancel
        }
        if state.library != nil, !state.attempt({ try state.saveSettings() }) { return .terminateCancel }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { state.run.stop(); state.downloads.pause() }
}

struct StudioApplication: App {
    @NSApplicationDelegateAdaptor(StudioDelegate.self) var delegate
    private var state: StudioState { delegate.state }

    var body: some Scene {
        Window("SuperGem Studio", id: "studio") {
            StudioRoot(state: state)
                .environment(state)
                .environment(\.locale, Locale(identifier: "ru_RU"))
                .tint(Color.brand)
                .frame(minWidth: 1020, minHeight: 640)
                #if STUDIO_PREVIEW
                .task { await PreviewRun.launch(state) }
                #endif
        }
        .defaultSize(width: 1160, height: 750)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Group {
                    Button("Забрать чат с iPhone…") { state.sheet = .phoneImport }.keyboardShortcut("i")
                    Divider()
                    Button("Новый пример") { state.sheet = .edit(.blank()) }.keyboardShortcut("n")
                    Button("Новый набор…") { state.sheet = .newSet }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(state.run.busy)
                    Divider()
                    Button("Открыть файл данных…") { state.acceptFiles(openRecords()) }.keyboardShortcut("o")
                    Button("Вставить данные…") { state.sheet = .input(nil, []) }.keyboardShortcut("v", modifiers: [.command, .shift])
                    Button("Шаблон набора…") { state.sheet = .template(nil) }.keyboardShortcut("t")
                    Button("Экспортировать выбранные примеры…") { state.exportRows() }.keyboardShortcut("e").disabled(state.ready.isEmpty)
                    Divider()
                    Button("Подключить модель…") { state.openModels() }.disabled(state.run.busy)
                }.disabled(state.sheet != nil || state.loadProblem != nil || state.run.busy)
            }
            CommandMenu("Разделы") {
                ForEach(Array(StudioPage.allCases.enumerated()), id: \.offset) { i, page in
                    Button(page.rawValue) { state.page = page }.keyboardShortcut(KeyEquivalent(Character(String(i + 1))))
                }.disabled(state.sheet != nil || state.loadProblem != nil)
            }
        }
    }
}

struct StudioRoot: View {
    @Bindable var state: StudioState
    var body: some View {
        Group {
            if let error = state.loadProblem {
                EmptyPanel("externaldrive.badge.exclamationmark", "Библиотека недоступна", error) {
                    Button("Открыть папку") { NSWorkspace.shared.open(StudioLibrary.location) }
                }
            } else {
                HStack(spacing: 0) {
                    StudioSidebar(state: state).frame(width: 201)
                    Divider()
                    Group {
                        switch state.page {
                        case .records: RecordsPage()
                        case .tools: ToolsPage()
                        case .training: TrainingPage()
                        case .adapters: AdaptersPage()
                        case .models: ModelsPage()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.surface)
                }
                .overlay(alignment: .bottom) {
                    if let note = state.note {
                        Text(note).font(.callout.weight(.medium)).padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                            .shadow(color: .black.opacity(0.1), radius: 5, y: 1)
                            .padding(.bottom, 20).allowsHitTesting(false)
                    }
                }
            }
        }
        .sheet(item: $state.sheet, onDismiss: {
            if let next = state.pendingSheet {
                state.pendingSheet = nil
                state.sheet = next
            }
        }) { sheet in
            Group {
                switch sheet {
                case .phoneImport: PhoneImportSheet()
                case .newSet: NameSheet(create: true, name: "")
                case .rename: NameSheet(create: false, name: state.index.current.name)
                case .input(let tool, let files): InputSheet(focus: tool, sources: files)
                case .template(let tool): TemplateSheet(tool: tool, tools: state.catalog)
                case .edit(let row, let focus): RecordEditor(row: row, initialFocus: focus)
                case .tool(let item): ToolEditor(item)
                case .variants(let tool): VariantsSheet(tool: tool)
                }
            }
            .environment(state).environment(\.locale, Locale(identifier: "ru_RU")).tint(Color.brand)
            .background(Color.surface)
        }
        .alert("SuperGem Studio", isPresented: Binding(get: { state.failure != nil }, set: { if !$0 { state.failure = nil } })) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text(state.failure ?? "") }
    }
}

struct StudioSidebar: View {
    @Bindable var state: StudioState
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if let url = Bundle.main.url(forResource: "Prism", withExtension: "png"), let ns = NSImage(contentsOf: url) {
                    Image(nsImage: ns).resizable().scaledToFit().frame(width: 37, height: 40)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text("SuperGem").font(.system(size: 17, weight: .bold, design: .rounded))
                    Text("Studio").font(.system(size: 14, weight: .semibold, design: .rounded)).foregroundStyle(Color.brand)
                }
            }
            .padding(.top, 21).padding(.bottom, 20).padding(.leading, 8)
            pages([.records, .training, .adapters])
            Spacer(minLength: 0)
            if let phase = state.run.phase {
                let destination: StudioPage = phase == .testing ? .adapters : .training
                if state.page != destination {
                    Button { state.page = destination } label: {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(phase.rawValue).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }.panel(11)
                    }.buttonStyle(.plain)
                }
            }
            if state.downloads.current != nil && state.page != .models {
                ProgressView(value: state.downloads.progress).padding(.horizontal, 10)
                    .accessibilityLabel("Загрузка модели")
            }
            Divider().padding(.horizontal, 8).padding(.bottom, 4)
            pages([.models, .tools])
        }
        .padding(.horizontal, 12).padding(.bottom, 15)
        .background(.thinMaterial)
    }

    private func pages(_ items: [StudioPage]) -> some View {
        ForEach(items, id: \.self) { page in
            let selected = state.page == page
            ListItem(active: selected) { state.page = page } content: {
                HStack(spacing: 10) {
                    Image(systemName: page.icon).font(.system(size: 14, weight: .medium)).frame(width: 18)
                    Text(page.rawValue).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    Spacer(minLength: 2)
                    let count = page == .records ? state.index.datasets.filter { !state.isStarter($0) }.count
                        : (page == .adapters ? state.index.versions.count : 0)
                    if count > 0 {
                        Text("\(count)").monospacedDigit().font(.callout)
                            .foregroundStyle(selected ? Color.brand : .secondary)
                    }
                }.foregroundStyle(selected ? Color.brand : .primary).frame(minHeight: 20)
            }
        }
    }
}

private struct NameSheet: View {
    @Environment(StudioState.self) private var state
    @Environment(\.dismiss) private var dismiss
    var create: Bool
    @State var name: String
    @State private var problem: String?
    var body: some View {
        VStack(spacing: 0) {
            ModalTitle(create ? "Новый набор данных" : "Название набора")
            TextField("Название", text: $name).controlSize(.large).padding(20)
            ModalFooter(error: problem) {
                Button(create ? "Создать" : "Сохранить") {
                    do { try state.nameSet(name, create: create); dismiss() }
                    catch { problem = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).mainAction().disabled(name.clean.isEmpty)
            }
        }.frame(width: 450)
    }
}
