import SwiftUI

struct PhoneImportSheet: View {
    @Environment(StudioState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [PhoneTransfer.Device] = []
    @State private var selected: PhoneTransfer.Device?
    @State private var preview: PhoneImport?
    @State private var target: UUID?
    @State private var name = ""
    @State private var include = false
    @State private var failure: String?
    @State private var formError: String?
    @State private var loading = "Ищу подключённый iPhone…"
    @State private var request = UUID()

    var body: some View {
        VStack(spacing: 0) {
            ModalTitle("Чат с iPhone")
            VStack(alignment: .leading, spacing: 16) {
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                } else if let preview {
                    form(preview)
                } else if !choices.isEmpty {
                    Text("Выберите iPhone").heading()
                    ForEach(choices) { phone in
                        Button {
                            selected = phone
                            choices = []
                            request = UUID()
                        } label: {
                            Label(phone.name + " · USB", systemImage: "iphone")
                        }
                    }
                } else {
                    HStack(spacing: 12) { ProgressView().controlSize(.small); Text(loading) }
                    Text("Оставьте iPhone подключённым. Чат на телефоне останется без изменений.").muted()
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
            ModalFooter(error: formError) {
                if failure != nil {
                    Button("Повторить") {
                        selected = nil
                        failure = nil
                        request = UUID()
                    }.mainAction().keyboardShortcut(.defaultAction)
                } else if let preview {
                    Button(preview.additions.isEmpty ? "Открыть набор" : "Сохранить") {
                        do {
                            try state.importPhone(preview, name: name, target: target, include: include)
                            dismiss()
                        } catch { formError = error.localizedDescription }
                    }.mainAction().keyboardShortcut(.defaultAction)
                        .disabled(target == nil && name.clean.isEmpty)
                }
            }
        }
        .frame(width: 508)
        .task(id: request) { await fetch() }
    }

    @ViewBuilder private func form(_ preview: PhoneImport) -> some View {
        HStack(spacing: 20) {
            counter("Запросы", preview.records.count)
            Divider().frame(height: 32)
            counter("Вызовы", preview.calls)
            Divider().frame(height: 32)
            counter("Результаты", preview.results)
        }.panel(14)
        if let id = preview.existingDataset, let saved = state.index.datasets.first(where: { $0.id == id }) {
            Text("Набор «\(saved.name)»").heading().lineLimit(2)
            Text(preview.additions.isEmpty ? "Этот чат уже сохранён. Новых сообщений нет." :
                 "Новых запросов — \(preview.additions.count). Ранее импортированные записи и правки сохранятся.").muted()
        } else {
            let saved = state.index.datasets.reversed().filter { !state.isStarter($0) }
            if !saved.isEmpty {
                Picker("Сохранить в", selection: $target) {
                    Text("Новый набор").tag(UUID?.none)
                    Divider()
                    ForEach(saved) { data in Text(data.name).tag(Optional(data.id)) }
                }
            }
            if target == nil {
                TextField("Название набора", text: $name).controlSize(.large).accessibilityLabel("Название набора")
            }
        }
        if !preview.additions.isEmpty {
            if preview.issues > 0 {
                Label("Требуют проверки · \(preview.issues)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Toggle("Добавить набор и новые записи без ошибок в обучение", isOn: $include)
                .toggleStyle(.checkbox).disabled(preview.issues == preview.additions.count)
            Text((include ? "Перед запуском проверьте ответы модели." : "Без галочки новые записи останутся только в редакторе.") +
                 " Запросы, ответы и результаты инструментов сохранятся на Mac. Вложения останутся на iPhone.")
                .muted().fixedSize(horizontal: false, vertical: true)
        }
    }

    private func counter(_ title: String, _ count: Int) -> some View {
        VStack(spacing: 4) {
            Text(count.formatted()).font(.title2.bold()).monospacedDigit()
            Text(title).muted()
        }.frame(maxWidth: .infinity)
    }

    @MainActor private func fetch() async {
        do {
            let phone: PhoneTransfer.Device
            if let selected { phone = selected }
            else {
                loading = "Ищу подключённый iPhone…"
                let devices = try await PhoneTransfer.wiredDevices()
                try Task.checkCancellation()
                guard let first = devices.first else { throw PhoneTransfer.Failure.noDevices }
                guard devices.count == 1 else { choices = devices; return }
                phone = first
            }
            guard let bundle = Bundle.main.object(forInfoDictionaryKey: "SuperGemPhoneBundleID") as? String else {
                throw SuperGemError("Переустановите Studio из проекта SuperGem с настроенной подписью.")
            }
            loading = "Получаю сообщения и результаты инструментов…"
            let snapshot = try await PhoneTransfer.fetch(from: phone, bundleID: bundle)
            let catalog = state.catalog
            let decoder = Task.detached(priority: .userInitiated) { try PhoneChat.decode(snapshot, catalog: catalog) }
            let records = try await withTaskCancellationHandler(operation: { try await decoder.value }, onCancel: { decoder.cancel() })
            try Task.checkCancellation()
            let incoming = try PhoneImport(records, library: state.database())
            name = state.phoneDatasetName(incoming)
            target = incoming.existingDataset
            preview = incoming
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
