import SwiftUI

struct PhoneAdapterSheet: View {
    let adapters: [PhoneTransfer.Adapter]
    @State private var choices: [PhoneTransfer.Device] = []
    @State private var selected: PhoneTransfer.Device?
    @State private var sent = Set<UUID>()
    @State private var failure: String?
    @State private var work = Work.discover

    private enum Work { case idle, discover, send }

    private var finished: Bool { sent.count == adapters.count }

    var body: some View {
        VStack(spacing: 0) {
            ModalTitle("Адаптеры на iPhone")
            VStack(alignment: .leading, spacing: 14) {
                if work == .discover {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Ищу iPhone по USB…")
                    }
                } else if finished {
                    Label("Передано и проверено · \(sent.count) из \(adapters.count)", systemImage: "checkmark.circle")
                    Text("В SuperGem выберите ту же базовую модель и включите адаптер в меню LoRA над чатом. Удалить копию с iPhone можно в «Параметрах модели» → LoRA. Копия на Mac сохранится.").muted()
                } else if !choices.isEmpty {
                    Picker("iPhone по USB", selection: $selected) {
                        if selected == nil { Text("Выберите iPhone").tag(PhoneTransfer.Device?.none) }
                        ForEach(choices) { phone in Text(phone.name).tag(Optional(phone)) }
                    }.disabled(work == .send || !sent.isEmpty)
                    if work == .send || !sent.isEmpty {
                        ProgressView(value: Double(sent.count), total: Double(adapters.count)) {
                            Text("Проверено на iPhone · \(sent.count) из \(adapters.count)")
                        }
                    } else {
                        Text("Выбрано адаптеров · \(adapters.count)").muted()
                    }
                }
                if !choices.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(adapters) { item in
                                let verified = sent.contains(item.id)
                                Label(item.name, systemImage: verified ? "checkmark.circle.fill" : "square.3.layers.3d")
                                    .font(.callout).lineLimit(1).help(item.name)
                                    .foregroundStyle(verified ? Color.success : Color.primary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: min(154, CGFloat(adapters.count) * 24))
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    if !choices.isEmpty && sent.isEmpty && work == .idle {
                        Button("Найти iPhone по USB") { work = .discover }.buttonStyle(.link)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
            ModalFooter(error: nil, cancel: finished ? "Готово" : work == .send ? "Остановить" : "Закрыть") {
                if !finished && work == .idle {
                    if choices.isEmpty {
                        Button("Подключить снова") { work = .discover }.mainAction().keyboardShortcut(.defaultAction)
                    } else {
                        Button(failure == nil ? "Отправить" : "Повторить") { work = .send }
                            .mainAction().keyboardShortcut(.defaultAction).disabled(selected == nil)
                    }
                }
            }
        }
        .frame(width: 508)
        .task(id: work) {
            guard work != .idle else { return }
            failure = nil
            defer { if !Task.isCancelled { work = .idle } }
            do {
                switch work {
                case .discover:
                    choices = []
                    selected = nil
                    choices = try await PhoneTransfer.wiredDevices()
                    if choices.count == 1 { selected = choices.first }
                case .send:
                    guard let selected else { return }
                    guard let bundle = Bundle.main.object(forInfoDictionaryKey: "SuperGemPhoneBundleID") as? String,
                          !bundle.isEmpty else {
                        throw SuperGemError("Переустановите Studio из проекта SuperGem с настроенной подписью.")
                    }
                    let pending = adapters.filter { !sent.contains($0.id) }
                    try await PhoneTransfer.sendAdapters(pending, to: selected, bundleID: bundle) { id in
                        await markSent(id)
                    }
                case .idle: break
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    @MainActor private func markSent(_ id: UUID) {
        sent.insert(id)
    }
}
