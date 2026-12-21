import AVFoundation
import SwiftUI
import VisionKit

struct CloudModelsView: View {
    private enum Status {
        case idle, loading, loaded, failed(String)
    }

    private struct RefreshRequest: Equatable {
        let id: UUID
        let base: String
        let hasKey: Bool
        let attempt: Int

        var canDiscover: Bool { hasKey || !CloudDiscovery.isOpenAI(base) }
    }

    private enum Editor: Identifiable {
        case add
        case edit(SavedProvider)

        var provider: SavedProvider? {
            if case .edit(let provider) = self { return provider }
            return nil
        }

        var id: String { provider?.id.uuidString ?? "new" }
    }

    @ObservedObject var catalog: ModelCatalog
    let onPick: () -> Void
    @State private var browsingID: UUID?
    @State private var query = ""
    @State private var status = Status.idle
    @State private var attempts = 0
    @State private var editor: Editor?
    @State private var removing: SavedProvider?
    @FocusState private var searching: Bool

    private var provider: SavedProvider? {
        catalog.providers.first { $0.id == browsingID }
            ?? catalog.providers.first { $0.id == catalog.activeProviderID }
            ?? catalog.providers.first
    }

    private var request: RefreshRequest? {
        provider.map { .init(id: $0.id, base: $0.profile.base, hasKey: catalog.hasKey(for: $0.id), attempt: attempts) }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func matches(_ profile: RemoteProfile) -> Bool {
        term.split(whereSeparator: { $0.isWhitespace }).allSatisfy {
            profile.displayName.localizedStandardContains(String($0)) || profile.model.localizedStandardContains(String($0))
        }
    }

    var body: some View {
        let request = request
        List {
            providerControls
            if let provider {
                if request?.canDiscover == true {
                    catalogControls
                } else {
                    Section {
                        Text("Для списка моделей нужен API-ключ OpenAI.")
                            .foregroundStyle(.secondary)
                    }
                }
                modelList(provider)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .scrollDismissesKeyboard(.interactively)
        .task(id: request) { await refresh(request) }
        .sheet(item: $editor) { editor in
            CloudProviderSettings(catalog: catalog, provider: editor.provider) { id in
                browse(id)
                attempts += 1
            }
        }
        .alert("Удалить провайдера?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { provider in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { remove(provider.id) }
                .accessibilityIdentifier("confirmRemoveCloudProvider")
        } message: { provider in
            Text("«\(provider.name)» и его сохранённый ключ будут удалены.")
        }
    }

    private var providerControls: some View {
        Section("Провайдер") {
            if let provider {
                HStack(spacing: 12) {
                    Menu {
                        ForEach(catalog.providers) { entry in
                            Button { browse(entry.id) } label: {
                                if entry.id == provider.id {
                                    Label(entry.name, systemImage: "checkmark")
                                } else {
                                    Text(entry.name)
                                }
                            }
                            .accessibilityIdentifier("cloudProvider." + entry.id.uuidString)
                        }
                        Divider()
                        addProviderButton
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: CloudDiscovery.isOpenAI(provider.profile.base) ? "cloud" : "server.rack")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                            Text(provider.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Провайдер")
                    .accessibilityValue(provider.name)
                    .accessibilityIdentifier("cloudProviderPicker")

                    Menu {
                        Button {
                            searching = false
                            editor = .edit(provider)
                        } label: {
                            Label("Настройки провайдера", systemImage: "slider.horizontal.3")
                        }
                        .accessibilityIdentifier("cloudProviderSettings")
                        Button(role: .destructive) {
                            searching = false
                            removing = provider
                        } label: {
                            Label("Удалить провайдера", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                        .accessibilityIdentifier("removeCloudProvider")
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Действия с провайдером")
                    .accessibilityIdentifier("cloudProviderActions")
                }
                .buttonStyle(.borderless)
            } else {
                addProviderButton
            }
        }
    }

    private var addProviderButton: some View {
        Button {
            searching = false
            editor = .add
        } label: {
            Label("Добавить провайдера", systemImage: "plus")
        }
        .accessibilityIdentifier("addCloudProvider")
    }

    private func browse(_ id: UUID) {
        if provider?.id != id {
            query = ""
            status = .idle
        }
        searching = false
        browsingID = id
    }

    private func remove(_ id: UUID) {
        do {
            try catalog.removeProvider(id)
            if browsingID == id { browsingID = nil }
            query = ""
            status = .idle
        } catch {
            catalog.error = error.localizedDescription
        }
    }

    private var catalogControls: some View {
        Section {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Поиск моделей", text: $query)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.done)
                    .focused($searching).onSubmit { searching = false }
                    .accessibilityIdentifier("cloudModelSearch")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Очистить поиск")
                }
                Button {
                    searching = false
                    attempts += 1
                } label: {
                    Group {
                        if isLoading { ProgressView() }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(isLoading)
                .accessibilityLabel("Обновить список моделей")
                .accessibilityIdentifier("refreshCloudModels")
            }
        }
    }

    private var isLoading: Bool {
        if case .loading = status { return true }
        return false
    }

    @ViewBuilder private func modelList(_ provider: SavedProvider) -> some View {
        let profile = provider.profile
        let saved = !profile.model.isEmpty && CloudDiscovery.isChatModel(base: profile.base, model: profile.model) ? profile : nil
        let models = provider.models.filter { $0.model != saved?.model }
        let visibleSaved = saved.flatMap { matches($0) ? $0 : nil }
        let visible = models.filter(matches)
        if visibleSaved != nil || !visible.isEmpty || request?.canDiscover == true {
            Section("Модели") {
                if let visibleSaved { modelRow(visibleSaved, providerID: provider.id) }
                ForEach(visible, id: \.model) { profile in modelRow(profile, providerID: provider.id) }
                switch status {
                case .idle, .loading:
                    if visibleSaved == nil && visible.isEmpty && isLoading {
                        Text("Загружаем модели…").foregroundStyle(.secondary)
                    }
                case .failed(let message):
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Список моделей недоступен", systemImage: "exclamationmark.circle")
                            .font(.subheadline.weight(.semibold))
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                case .loaded:
                    if saved == nil && models.isEmpty {
                        Text("Сервер не вернул модели. Модель можно указать в настройках провайдера.")
                            .foregroundStyle(.secondary)
                    } else if visibleSaved == nil && visible.isEmpty && !term.isEmpty {
                        Text("Совпадений нет").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func modelRow(_ profile: RemoteProfile, providerID: UUID) -> some View {
        let selected = catalog.isRemote && catalog.activeProviderID == providerID && profile.model == catalog.remoteProfile.model
        let features = ModelFeatures(vision: profile.vision, thinking: profile.thinkingSupport != .none, tools: profile.tools)
        return Button {
            do {
                try catalog.selectRemote(profile, providerID: providerID)
                onPick()
            } catch {
                catalog.error = error.localizedDescription
            }
        } label: {
            HStack(spacing: 12) {
                Text(profile.displayName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                features
                ModelSelectionMark(selected: selected)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("cloudModel." + profile.model)
        .modelDetails(title: profile.displayName, id: profile.model, features: features)
    }

    private func refresh(_ request: RefreshRequest?) async {
        guard let request, request.canDiscover else {
            status = .idle
            return
        }
        status = .loading
        do {
            try await catalog.refreshCloudModels(for: request.id)
            guard !Task.isCancelled, self.request == request else { return }
            status = .loaded
        } catch {
            guard !Task.isCancelled, self.request == request else { return }
            status = .failed(error.localizedDescription)
        }
    }
}

private struct CloudProviderSettings: View {
    private enum ScannerResult {
        case payload(String)
        case unavailable
    }

    @ObservedObject var catalog: ModelCatalog
    let provider: SavedProvider?
    let onSave: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RemoteProfile
    @State private var name: String
    @State private var newKey = ""
    @State private var removeKey = false
    @State private var error: String?
    @State private var errorTitle = "Не удалось сохранить"
    @State private var scanning = false
    @State private var scannerResult: ScannerResult?
    @State private var cameraRequest: Task<Void, Never>?

    init(catalog: ModelCatalog, provider: SavedProvider?, onSave: @escaping (UUID) -> Void) {
        self.catalog = catalog
        self.provider = provider
        self.onSave = onSave
        _name = State(initialValue: provider?.name ?? "")
        _draft = State(initialValue: provider?.profile ?? CloudDiscovery.inferred(base: "", model: ""))
    }

    private var base: String { draft.base.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var model: String { draft.model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var providerName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var retainsKey: Bool {
        guard let provider else { return false }
        var profile = draft
        profile.base = base
        guard let endpoint = profile.endpoint else { return false }
        return endpoint == provider.profile.endpoint && catalog.hasKey(for: provider.id)
    }

    private var isOpenAI: Bool { CloudDiscovery.isOpenAI(base) }

    private var baseInput: Binding<String> {
        Binding(get: { draft.base }, set: { value in
            let previous = base
            draft.base = value
            if previous != base {
                newKey = ""
                removeKey = false
                draft.model = ""
                resetModelCapabilities()
            }
        })
    }

    private var modelInput: Binding<String> {
        Binding(get: { draft.model }, set: { value in
            let previous = model
            draft.model = value
            if previous != model { resetModelCapabilities() }
        })
    }

    private var configuredModel: RemoteProfile {
        if let saved = provider?.profile, saved.base == base && saved.model == model { return saved }
        return provider?.models.first { $0.base == base && $0.model == model }
            ?? CloudDiscovery.inferred(base: base, model: model)
    }

    var body: some View {
        NavigationStack {
            Form {
                if provider == nil || provider.map({ DesktopProviderConnection.isLocalBase($0.profile.base) }) == true {
                    desktopSetup
                }
                connectionFields
                Section("Модель вручную") {
                    TextField("Идентификатор модели", text: modelInput)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("cloudProviderManualModel")
                }
                if !isOpenAI && !model.isEmpty {
                    Section("Возможности ручной модели") {
                        Toggle("Принимает изображения", isOn: $draft.vision)
                        Toggle("Вызовы инструментов", isOn: $draft.tools)
                        Picker("Рассуждения", selection: $draft.thinkingSupport) {
                            Text("Настраивает сервер").tag(ThinkingSupport.none)
                            Text("Переключатель").tag(ThinkingSupport.toggle)
                            Text("Всегда включены").tag(ThinkingSupport.always)
                            Text("Уровни усилия").tag(ThinkingSupport.effort)
                        }
                    }
                }
            }
            .navigationTitle("Провайдер")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .accessibilityIdentifier("cancelCloudProvider")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить", action: save)
                        .disabled(base.isEmpty || providerName.isEmpty)
                        .accessibilityIdentifier("saveCloudProvider")
                }
            }
            .sheet(isPresented: $scanning, onDismiss: handleScan) {
                NavigationStack {
                    CloudProviderScanner { payload in
                        scannerResult = payload.map(ScannerResult.payload) ?? .unavailable
                        scanning = false
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle("QR-код с Mac")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Отмена") { scanning = false }
                                .accessibilityIdentifier("cancelCloudProviderScan")
                        }
                    }
                }
            }
            .alert(errorTitle, isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("Закрыть") { error = nil }
            } message: { Text(error ?? "") }
        }
        .onDisappear { cameraRequest?.cancel() }
    }

    private var desktopSetup: some View {
        Section("SuperGem Desktop") {
            if DataScannerViewController.isSupported {
                Button(action: scan) {
                    Label("Сканировать QR-код", systemImage: "qrcode.viewfinder")
                }
                .disabled(cameraRequest != nil)
                .accessibilityIdentifier("scanCloudProvider")
            }
            PasteButton(payloadType: String.self) { payloads in
                if let payload = payloads.first { importConnection(payload) }
            }
            .accessibilityLabel("Вставить подключение")
            .accessibilityIdentifier("pasteCloudProvider")
        }
    }

    private var connectionFields: some View {
        Section {
            if provider == nil && !isOpenAI {
                Button("Использовать OpenAI") {
                    baseInput.wrappedValue = RemoteProfile().base
                    name = "OpenAI"
                }
                .accessibilityIdentifier("presetOpenAIProvider")
            }
            TextField("Название", text: $name)
                .accessibilityIdentifier("cloudProviderName")
            VStack(alignment: .leading, spacing: 5) {
                Text("Базовый адрес API").font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Базовый адрес API", text: baseInput, prompt: Text(verbatim: "https://server.example/v1"))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("cloudProviderBase")
            }
            SecureField("API-ключ", text: $newKey,
                        prompt: Text(retainsKey && !removeKey ? "•••••••• (сохранён)" : "API-ключ"))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .disabled(removeKey)
                .accessibilityIdentifier("cloudProviderKey")
            if retainsKey && newKey.isEmpty {
                Toggle("Удалить сохранённый ключ", isOn: $removeKey)
            }
        } header: {
            Text("Подключение")
        } footer: {
            if base.hasPrefix("http://") {
                Text("По HTTP ключ и сообщения передаются без шифрования.")
            }
        }
    }

    private func scan() {
        cameraRequest = Task { @MainActor in
            defer { cameraRequest = nil }
            let granted: Bool
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
            default: granted = false
            }
            guard !Task.isCancelled else { return }
            if granted && DataScannerViewController.isAvailable {
                scanning = true
            } else {
                cameraUnavailable()
            }
        }
    }

    private func handleScan() {
        let result = scannerResult
        scannerResult = nil
        switch result {
        case .payload(let text): importConnection(text)
        case .unavailable: cameraUnavailable()
        case nil: break
        }
    }

    private func cameraUnavailable() {
        errorTitle = "Камера недоступна"
        error = "Скопируйте подключение в SuperGem Desktop и вставьте его здесь."
    }

    private func importConnection(_ text: String) {
        guard let connection = DesktopProviderConnection.parse(text) else {
            errorTitle = "Не удалось заполнить подключение"
            error = "Отсканируйте QR-код или вставьте данные из раздела подключения SuperGem Desktop."
            return
        }
        draft = CloudDiscovery.inferred(base: connection.base, model: "")
        if provider == nil || providerName.isEmpty { name = connection.name }
        newKey = connection.key
        removeKey = false
    }

    private func resetModelCapabilities() {
        let profile = configuredModel
        draft.vision = profile.vision
        draft.tools = profile.tools
        draft.thinkingSupport = profile.thinkingSupport
    }

    private func save() {
        var profile = configuredModel
        if !isOpenAI && !model.isEmpty {
            profile.vision = draft.vision
            profile.tools = draft.tools
            if profile.thinkingSupport != draft.thinkingSupport {
                profile.thinkingSupport = draft.thinkingSupport
                profile.reasoning = .automatic
                profile.supportedEfforts = nil
            }
        }
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let id = try catalog.saveProvider(profile, newKey: removeKey ? "" : (key.isEmpty ? nil : key),
                                              name: providerName, editing: provider?.id)
            onSave(id)
            dismiss()
        } catch {
            errorTitle = "Не удалось сохранить"
            self.error = error.localizedDescription
        }
    }
}

struct DesktopProviderConnection {
    let name: String
    let base: String
    let key: String

    private struct Payload: Decodable {
        let format: String
        let name: String
        let base: String
        let key: String
        let model: String?
    }

    static func parse(_ text: String) -> Self? {
        guard text.utf8.count <= 4_096,
              let value = try? JSONDecoder().decode(Payload.self, from: Data(text.utf8)),
              value.format == "supergem.provider.v1",
              value.key.utf8.count == 64,
              value.key.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              isLocalBase(value.base) else { return nil }

        let name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return Self(name: name, base: value.base, key: value.key)
    }

    static func isLocalBase(_ base: String) -> Bool {
        guard let parts = URLComponents(string: base),
              parts.scheme == "http", let host = parts.host, parts.path == "/v1",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return false }
        let port = parts.port
        if let port, !(1...65_535).contains(port) { return false }
        guard base == "http://" + host + (port.map { ":\($0)" } ?? "") + "/v1" else { return false }

        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = octets.compactMap { octet -> UInt8? in
            guard let byte = UInt8(octet), String(byte) == octet else { return nil }
            return byte
        }
        guard octets.count == 4, bytes.count == 4 else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
    }
}

private struct CloudProviderScanner: UIViewControllerRepresentable {
    let onResult: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onResult: onResult) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        let coordinator = context.coordinator
        controller.delegate = coordinator
        Task { @MainActor [weak controller] in
            guard let controller, !coordinator.completed else { return }
            do { try controller.startScanning() }
            catch { coordinator.finish(controller, payload: nil) }
        }
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.completed = true
        controller.stopScanning()
        controller.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onResult: (String?) -> Void
        var completed = false

        init(onResult: @escaping (String?) -> Void) { self.onResult = onResult }

        func dataScanner(_ controller: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case .barcode(let barcode) = item, let payload = barcode.payloadStringValue {
                    finish(controller, payload: payload)
                    return
                }
            }
        }

        func dataScanner(
            _ controller: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            finish(controller, payload: nil)
        }

        func finish(_ controller: DataScannerViewController, payload: String?) {
            guard !completed else { return }
            completed = true
            controller.stopScanning()
            onResult(payload)
        }
    }
}
