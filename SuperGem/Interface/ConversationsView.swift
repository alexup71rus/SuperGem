import SwiftUI

struct ClearLibraryButton: View {
    let title: String
    let available: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let tint = available && isEnabled ? Color.red : Color.secondary
        Button(role: .destructive, action: action) {
            HStack(spacing: 8) {
                Image(systemName: "trash").accessibilityHidden(true)
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(tint)
        .disabled(!available)
        .listRowInsets(EdgeInsets())
        .listRowBackground(tint.opacity(available && isEnabled ? 0.095 : 0.055))
    }
}

struct ConversationsView: View {
    @ObservedObject var chats: PhoneChats
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var removing: PhoneConversation?
    @State private var clearAll = false
    @State private var editing: PhoneConversation?
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        Button {
                            open { await chats.newChat() }
                        } label: {
                            Label("Новый чат", systemImage: "square.and.pencil")
                                .font(.body.weight(.medium))
                        }
                        .accessibilityIdentifier("newChat")
                    }
                }
                let all = chats.conversations
                let visible = all.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
                if !visible.isEmpty {
                    Section("Переписки") {
                        ForEach(visible) { row in
                            conversation(row)
                        }
                    }
                } else if query.isEmpty {
                    Text("После первого сообщения чат появится здесь.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView.search(text: query).listRowBackground(Color.clear)
                }
                if query.isEmpty {
                    Section {
                        ClearLibraryButton(title: "Удалить все чаты", available: !all.isEmpty) { clearAll = true }
                            .accessibilityIdentifier("deleteAllChats")
                    }
                }
            }
            .navigationTitle("Чаты")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Поиск по названию")
            .scrollDismissesKeyboard(.immediately)
            .disabled(chats.changing)
            .overlay { if chats.changing { ProgressView() } }
        }
        .interactiveDismissDisabled(chats.changing)
        .alert("Название чата", isPresented: showing($editing), presenting: editing) { row in
            TextField("Название", text: $name)
            Button("Сохранить") { chats.rename(row.id, to: name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Отмена", role: .cancel) {}
        }
        .alert("Удалить чат?", isPresented: showing($removing), presenting: removing) { row in
            Button("Удалить", role: .destructive) {
                Task {
                    await chats.remove(row.id)
                    AttachmentButton.clearThumbnails()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: { row in Text("Переписка «\(row.title)» и копии вложений удалятся с iPhone.") }
        .alert("Удалить все чаты?", isPresented: $clearAll) {
            Button("Удалить все", role: .destructive) {
                open {
                    await chats.removeAll()
                    AttachmentButton.clearThumbnails()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Все переписки, черновики и копии вложений на этом iPhone удалятся безвозвратно. Исходные файлы, модели и факты в памяти сохранятся.")
        }
        .alert("Чаты", isPresented: showing($chats.problem), presenting: chats.problem) { _ in
            Button("Понятно") {}
        } message: { Text($0) }
    }

    private func conversation(_ row: PhoneConversation) -> some View {
        Button {
            open { await chats.select(row.id) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title).lineLimit(2).foregroundStyle(.primary)
                    Text(row.modified, format: .dateTime.day().month(.abbreviated).hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if row.id == chats.activeID {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                        .accessibilityLabel("Текущий чат")
                }
            }
            .contentShape(Rectangle()).padding(.vertical, 3)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { actions(row) }
        .contextMenu { actions(row) }
    }

    @ViewBuilder private func actions(_ row: PhoneConversation) -> some View {
        Button("Удалить", systemImage: "trash", role: .destructive) { removing = row }
        Button("Переименовать", systemImage: "pencil") {
            name = row.title
            editing = row
        }
    }

    private func open(_ action: @escaping @MainActor () async -> Void) {
        Task { @MainActor in
            await action()
            if chats.problem == nil { dismiss() }
        }
    }

    private func showing<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}
