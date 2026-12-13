import SwiftUI
import UniformTypeIdentifiers

struct DocumentSourcesView: View {
    private struct Picker {
        let kind: DocumentSource.Kind
        var replacing: String?

        var types: [UTType] {
            kind == .folder ? [.folder] : [.data]
        }
    }

    @ObservedObject var sources: DocumentSources
    @State private var selection: Picker?
    @State private var isPicking = false
    @State private var isSaving = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                ForEach(sources.sources) { source in
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(isOn: Binding(
                            get: { sources.sources.first(where: { $0.id == source.id })?.enabled ?? false },
                            set: { enabled in perform { try sources.setEnabled(enabled, id: source.id) } }
                        )) {
                            Label(source.name, systemImage: source.kind == .folder ? "folder" : "doc")
                        }
                        if source.isLocal {
                            Text("Файлы → На iPhone → SuperGem → Library")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if sources.unavailable.contains(source.id) {
                            Label("Нет доступа к источнику", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            if !source.isLocal {
                                Button("Выбрать заново") { showPicker(source.kind, replacing: source.id) }
                                    .buttonStyle(.borderless)
                                    .font(.subheadline)
                            }
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        if !source.isLocal {
                            Button("Убрать", role: .destructive) {
                                perform { try sources.remove(source.id) }
                            }
                        }
                    }
                    .contextMenu {
                        if !source.isLocal {
                            Button("Выбрать заново", systemImage: "arrow.trianglepath") {
                                showPicker(source.kind, replacing: source.id)
                            }
                            Button("Убрать из списка", systemImage: "minus.circle", role: .destructive) {
                                perform { try sources.remove(source.id) }
                            }
                        }
                    }
                }
            } header: {
                Text("Источники")
            } footer: {
                Text("Ассистент может читать включённые источники по запросу в чате. Найденный текст передаётся выбранной модели. Если убрать источник из списка, файлы останутся на месте.")
            }

            Section {
                Button { showPicker(.folder) } label: { Label("Добавить папки", systemImage: "folder.badge.plus") }
                Button { showPicker(.file) } label: { Label("Добавить файлы", systemImage: "doc.badge.plus") }
                if isSaving {
                    ProgressView("Подключаем источники…")
                }
            } footer: {
                Text("Поддерживаются текстовые файлы, PDF и XLSX. Если корень хранилища недоступен для выбора, откройте его и выберите нужные папки. Для поиска по содержимому облачных файлов сначала загрузите их на iPhone.")
            }
            .disabled(isSaving)
        }
        .navigationTitle("Личные документы")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $isPicking, allowedContentTypes: selection?.types ?? [.folder],
                      allowsMultipleSelection: selection?.replacing == nil) { result in
            guard let selection else { return }
            self.selection = nil
            isSaving = true
            Task {
                defer { isSaving = false }
                do { try await sources.add(result.get(), kind: selection.kind, replacing: selection.replacing) }
                catch is CancellationError {}
                catch { self.error = error.localizedDescription }
            }
        }
        .alert("Личные документы", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("Закрыть") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .task { await sources.refresh() }
    }

    private func showPicker(_ kind: DocumentSource.Kind, replacing: String? = nil) {
        guard !isSaving else { return }
        selection = Picker(kind: kind, replacing: replacing)
        isPicking = true
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = error.localizedDescription }
    }
}
