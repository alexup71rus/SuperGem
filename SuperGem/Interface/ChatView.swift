import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @State private var models = false
    @State private var tuning = false
    @State private var approval: ToolApproval?
    @State private var nextRequestNote = false
    @State private var skillPicker = false
    @State private var games = false
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var following = true
    @State private var dragging = false
    @State private var expandedArtifact: UUID?
    @State private var artifactViewportHeight: CGFloat = 0
    @State private var settings = false
    @State private var clear = false
    @State private var importing = false
    @State private var adapterNotice: String?
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var preview: Attachment?
    @State private var reading = false
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) var scheme
    @Environment(\.scenePhase) var phase

    private var ready: Bool { catalog.current != nil || catalog.isRemote }
    private var background: Color { scheme == .dark ? Color(red: 0.065, green: 0.064, blue: 0.092) : Color(red: 0.966, green: 0.966, blue: 0.986) }
    private var panel: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    private var modelName: String {
        if catalog.isRemote { return catalog.remoteProfile.displayName }
        if let file = catalog.current { return file.displayName }
        if catalog.downloading != nil { return "Загрузка " + catalog.formattedProgress }
        return "Выбрать модель"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if chat.items.isEmpty { welcome }
            else { conversation }
            if expandedArtifact == nil { composer }
        }
        .background(background.ignoresSafeArea())
        .onChange(of: chat.items.isEmpty) { _, empty in
            if empty { expandedArtifact = nil }
        }
        .sheet(isPresented: $models, onDismiss: { chat.syncModel() }) { ModelsView(catalog: catalog) }
        .sheet(isPresented: $tuning, onDismiss: { approval = chat.approval }) { ModelTuning(chat: chat, catalog: catalog) }
        .sheet(isPresented: $skillPicker, onDismiss: { chat.refreshServers(); approval = chat.approval }) {
            SkillPicker(chat: chat, library: chat.skills)
        }
        .confirmationDialog("Выберите игру", isPresented: $games, titleVisibility: .visible) {
            ForEach(chat.availableSkills.filter(\.instant)) { skill in
                Button(skill.title) { insertExample(ChatExample.game(skill.title)) }
            }
        }
        .sheet(isPresented: $settings, onDismiss: { chat.refreshServers() }) {
            LibrarySettings(chat: chat, showModel: { settings = false; models = true },
                            tune: { settings = false; tuning = true })
        }
        .sheet(item: $chat.skillDraft) { draft in
            SkillEditorView(library: chat.skills, draft: draft, improve: chat.skillImprover,
                            remote: catalog.isRemote, onSave: chat.didCreateSkill)
        }
        .fullScreenCover(item: $preview, onDismiss: { approval = chat.approval }) { item in
            AttachmentPreview(item: item)
        }
        .onChange(of: chat.approval?.id) { _, _ in
            if tuning || skillPicker || preview != nil {
                tuning = false
                skillPicker = false
                preview = nil
            } else {
                approval = chat.approval
            }
        }
        .sheet(item: $approval) { request in
            VStack(alignment: .leading, spacing: 16) {
                Text(request.title).font(.title2.bold())
                ScrollView {
                    Text(request.detail).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("Отмена", role: .cancel) { chat.answer(false) }.buttonStyle(.bordered)
                    Spacer()
                    Button("Разрешить один раз") { chat.answer(true) }.buttonStyle(.borderedProminent)
                }
            }.padding(24).presentationDetents([.medium, .large]).interactiveDismissDisabled()
        }
        .alert("Новый чат?", isPresented: $clear) {
            Button("Очистить", role: .destructive) {
                chat.reset()
                AttachmentButton.clearThumbnails()
            }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Переписка и копии вложений удалятся с iPhone. Исходные файлы и факты в памяти останутся.") }
        .alert("SuperGem", isPresented: .constant(chat.error != nil)) {
            Button("Понятно") { chat.error = nil }
        } message: { Text(chat.error ?? "") }
        .onOpenURL { url in
            if url.isFileURL, isAdapterFile(url) { importAdapter([url]) }
        }
        .alert("LoRA добавлена", isPresented: .constant(adapterNotice != nil)) {
            Button("Готово") { adapterNotice = nil }
        } message: { Text(adapterNotice ?? "") }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) { response in
            switch response {
            case .success(let urls):
                if urls.contains(where: isAdapterFile) { importAdapter(urls) }
                else if urls.count + chat.attachments.count > 5 { chat.error = "До пяти файлов в одном сообщении." }
                else { read { try urls.map(Attachment.read) } }
            case .failure(let error): chat.error = error.localizedDescription
            }
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            read {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw SuperGemError("Не удалось открыть фото.") }
                return [try Attachment.photo(data, name: "Фото")]
            }
        }
        .onChange(of: catalog.error) { _, problem in
            if !models, let problem { chat.error = problem; catalog.error = nil }
        }
        .onChange(of: catalog.selectionID) { _, _ in
            chat.syncModel()
            Task { await chat.engine.unload() }
        }
        .onChange(of: chat.settings) { _, _ in nextRequestNote = chat.busy }
        .onChange(of: chat.busy) { _, _ in nextRequestNote = false }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            AttachmentButton.clearThumbnails()
            Task { await chat.engine.unload() }
        }
        .onChange(of: phase) { _, value in
            if value == .active {
                chat.skills.reload()
                chat.refreshServers()
                chat.refreshStudioAdapters()
            }
            if value == .background {
                let task = UIApplication.shared.beginBackgroundTask(withName: "Сохранение чата")
                Task {
                    await chat.saveForBackground()
                    if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
                }
            }
        }
    }

    private func isAdapterFile(_ url: URL) -> Bool {
        ["gguf", "safetensors"].contains(url.pathExtension.lowercased())
    }

    private func importAdapter(_ urls: [URL]) {
        guard !reading else { chat.error = "Дождитесь окончания импорта файла."; return }
        reading = true
        Task {
            defer { reading = false }
            do { adapterNotice = try await chat.importAdapter(urls) }
            catch { chat.error = error.localizedDescription }
        }
    }

    private func read(_ operation: @escaping @Sendable () async throws -> [Attachment]) {
        reading = true
        Task {
            defer { reading = false }
            do {
                let added = try await Task.detached(priority: .userInitiated, operation: operation).value
                guard chat.attachments.count + added.count <= 5 else { throw SuperGemError("До пяти файлов в одном сообщении.") }
                chat.attachments += added
            } catch { chat.error = error.localizedDescription }
        }
    }

    private var header: some View {
        HStack {
            Button { settings = true } label: { Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44) }
                .accessibilityLabel("Настройки")
            Spacer(minLength: 4)
            HStack(spacing: 5) {
                Button { models = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: catalog.isRemote ? "cloud" : "iphone")
                        Text(modelName).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }.padding(.horizontal, 15).frame(height: 39).background(panel, in: Capsule())
                }.accessibilityIdentifier("modelPicker")
                if !chat.studioAdapters.isEmpty { studioAdapterPicker }
            }
            Spacer(minLength: 4)
            Button { clear = true } label: { Image(systemName: "square.and.pencil").frame(width: 44, height: 44) }
                .accessibilityLabel("Новый чат").disabled(chat.items.isEmpty && chat.draft.isEmpty && chat.attachments.isEmpty && !chat.hasUnavailableHistory)
        }
        .font(.system(size: 19, weight: .medium)).buttonStyle(.plain)
        .padding(.horizontal, 14).padding(.vertical, 6).disabled(chat.busy)
    }

    private var studioAdapterPicker: some View {
        let selection = Binding(get: { chat.selectedStudioAdapter?.id }, set: { chat.selectStudioAdapter($0) })
        let title = chat.selectedStudioAdapter?.title ?? "Без LoRA"
        return Menu {
            Picker("LoRA", selection: selection) {
                Text("Без LoRA").tag(nil as String?)
                ForEach(chat.studioAdapters) { adapter in
                    Text(adapter.title).tag(Optional(adapter.id))
                }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.caption.weight(.semibold)).lineLimit(1).frame(maxWidth: 75)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).frame(height: 39).background(panel, in: Capsule())
        }
        .disabled(chat.studioAdapterControlsDisabled)
        .accessibilityLabel("LoRA")
        .accessibilityValue(title)
        .accessibilityIdentifier("studioAdapterPicker")
    }

    private var welcome: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 12)
                    Image("Prism").resizable().scaledToFit().frame(width: 86, height: 86)
                        .shadow(color: .indigo.opacity(0.19), radius: 17, y: 9)
                    Text("SuperGem").font(.system(size: 35, weight: .bold, design: .rounded)).tracking(-1).padding(.top, 14)
                    Text(ready ? (catalog.isRemote ? "Чат через внешний сервер" : (chat.capabilities.vision ? "Текст и фото · На iPhone" : "Модель работает на iPhone")) : "Выберите модель для общения")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 6)
                    if !ready {
                        Button { models = true } label: {
                            Label(catalog.downloading == nil ? "Скачать модель" : "Загрузка " + catalog.formattedProgress,
                                  systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).padding(.top, 21)
                    }
                    Spacer(minLength: 28)
                    if chat.toolsEnabled && (!catalog.isRemote || catalog.remoteProfile.tools) {
                        examples
                    }
                    Spacer(minLength: 12)
                }.padding(.horizontal, 21).frame(minHeight: proxy.size.height)
            }.scrollDismissesKeyboard(.interactively)
        }
    }

    private func insertExample(_ text: String) {
        chat.draft = text
        focused = true
    }

    private var examples: some View {
        let featured = chat.availableSkills.filter {
            !$0.isAuthored && $0.example != nil && chat.isSkillAvailable($0.id)
        }.sorted {
            ($0.example?.order ?? 0, $0.id) < ($1.example?.order ?? 0, $1.id)
        }
        return VStack(spacing: 10) {
            ForEach(featured.prefix(2)) { skill in
                if let example = skill.example {
                    quickRow(example.title, example.detail, example.symbol, example.tint == .teal ? .teal : .blue) {
                        insertExample(example.prompt)
                    }
                    .accessibilityHint("Вставляет запрос в поле ввода")
                }
            }
            let instant = chat.availableSkills.filter(\.instant)
            if let first = instant.first {
                quickRow(instant.count == 1 ? first.title : "Головоломки", instant.count == 1 ? first.summary : "Выбрать игру в чате", "gamecontroller.fill", .purple) {
                    if instant.count == 1 { insertExample(ChatExample.game(first.title)) } else { games = true }
                }
            }
        }
        .disabled(!chat.draft.isEmpty || !chat.attachments.isEmpty || reading)
    }

    private func quickRow(_ title: String, _ detail: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(color)
                    .frame(width: 43, height: 43).background(color.opacity(0.11), in: .rect(cornerRadius: 14))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body.weight(.medium))
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.vertical, 13).background(panel, in: .rect(cornerRadius: 20))
        }.buttonStyle(.plain)
    }

    private func qrPhoto(for reply: ChatItem) -> Data? {
        guard reply.artifacts.contains(where: { $0.qr != nil }),
              let index = chat.items.firstIndex(where: { $0.id == reply.id }),
              index > 0, chat.items[index - 1].user else { return nil }
        return chat.items[index - 1].attachments.first(where: { $0.jpeg != nil })?.jpeg
    }

    private var conversation: some View {
        let messages = ForEach(chat.items) { item in
            let outsideExpandedCard = expandedArtifact.map { id in !item.artifacts.contains(where: { $0.id == id }) } ?? false
            Group {
                if item.user {
                    MessageView(item: item, generating: false, preview: openAttachment)
                        .contextMenu {
                            Button("Скопировать", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                            Button("В черновик", systemImage: "pencil") {
                                chat.draft = item.text
                                chat.attachments = item.attachments
                                focused = true
                            }.disabled(!chat.draft.isEmpty || !chat.attachments.isEmpty || reading)
                        }
                } else {
                    VStack(alignment: .leading, spacing: 22) {
                        MessageView(item: item, generating: chat.busy && item.id == chat.items.last?.id,
                                    preview: openAttachment, qrPhoto: qrPhoto(for: item),
                                    artifactViewportHeight: artifactViewportHeight, expandedArtifact: expandedArtifact,
                                    toggleArtifact: toggleArtifact)
                        if item.problem != nil, !chat.busy, item.id == chat.items.last?.id,
                           let prompt = chat.items.dropLast().last, !prompt.context.isEmpty,
                           chat.draft.isEmpty, chat.attachments.isEmpty {
                            Button("Вернуть запрос в черновик", systemImage: "arrow.uturn.backward") {
                                chat.draft = prompt.text
                                chat.attachments = prompt.attachments
                                focused = true
                            }.font(.subheadline)
                        }
                    }
                }
            }
            .allowsHitTesting(!outsideExpandedCard)
            .accessibilityHidden(outsideExpandedCard)
            .opacity(outsideExpandedCard ? 0 : 1)
        }
        let hasArtifacts = chat.items.contains { !$0.artifacts.isEmpty }
        return ScrollViewReader { reader in
            ScrollView {
                Group {
                    if hasArtifacts {
                        // A card can hold a running game in its web view. Keep it alive while scrolling.
                        VStack(alignment: .leading, spacing: 22) { messages }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 22) { messages }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 18)
            }
            .scrollPosition($position)
            .scrollDisabled(expandedArtifact != nil)
            .scrollDismissesKeyboard(expandedArtifact == nil ? .interactively : .never)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                artifactViewportHeight = height
                if let expandedArtifact { reader.scrollTo(expandedArtifact, anchor: .top) }
            }
            .onChange(of: expandedArtifact) { _, artifact in
                if let artifact { reader.scrollTo(artifact, anchor: .top) }
            }
            .onChange(of: chat.items.count, initial: true) { _, _ in
                if let expandedArtifact,
                   chat.items.contains(where: { $0.artifacts.contains(where: { $0.id == expandedArtifact }) }) { return }
                expandedArtifact = nil
                following = true
                position.scrollTo(edge: .bottom)
            }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting {
                    dragging = true
                } else if phase == .idle || phase == .animating {
                    if dragging && phase == .idle { following = nearBottom(context.geometry) }
                    dragging = false
                }
            }
            .onScrollGeometryChange(for: Bool.self, of: nearBottom) { _, nearEnd in
                if dragging || nearEnd { following = nearEnd }
            }
            .onScrollGeometryChange(for: CGSize.self) { g in
                CGSize(width: g.containerSize.height, height: g.contentSize.height)
            } action: { _, _ in
                if let expandedArtifact {
                    reader.scrollTo(expandedArtifact, anchor: .top)
                } else if following && !dragging {
                    position.scrollTo(edge: .bottom)
                }
            }
            .overlay(alignment: .bottom) {
                if !following && expandedArtifact == nil {
                    Button {
                        dragging = false
                        following = true
                        withAnimation(.easeOut(duration: 0.22)) { position.scrollTo(edge: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down").font(.body.bold()).frame(width: 44, height: 44)
                            .background(.regularMaterial, in: Circle()).shadow(color: .black.opacity(0.12), radius: 5)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                    .accessibilityLabel("К последнему сообщению")
                    .accessibilityIdentifier("scrollToLatest")
                }
            }
        }
    }

    private func toggleArtifact(_ id: UUID) {
        if expandedArtifact == id {
            expandedArtifact = nil
        } else {
            focused = false
            dragging = false
            following = false
            expandedArtifact = id
        }
    }

    private func nearBottom(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY <= 44
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if nextRequestNote && chat.busy {
                Text("Новые параметры применятся со следующего запроса")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 7)
            }
            if !chat.attachments.isEmpty || reading {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        if reading { ProgressView("Читаю файл…").font(.caption) }
                        ForEach(chat.attachments) { item in
                            HStack(spacing: 0) {
                                AttachmentButton(item: item, vision: chat.capabilities.vision,
                                                 localQR: chat.toolsEnabled && chat.selectedSkill == "qr", preview: openAttachment)
                                    .frame(maxWidth: 212)
                                Button { chat.attachments.removeAll(where: { $0.id == item.id }) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Убрать вложение «\(item.name)»")
                            }
                            .padding(.leading, 7).padding(.vertical, 6)
                            .background(.quaternary, in: .rect(cornerRadius: 14))
                        }
                    }
                }
            }
            TextField("Сообщение", text: $chat.draft, axis: .vertical)
                .lineLimit(1...6).focused($focused).font(.body).padding(.horizontal, 7).padding(.top, 6)
                .accessibilityIdentifier("composer")
            HStack(spacing: 9) {
                Menu {
                    Button("Фото", systemImage: "photo") { choosingPhoto = true }
                    Button("Файлы", systemImage: "folder") { importing = true }
                } label: {
                    Image(systemName: "plus").font(.title3.weight(.medium)).frame(width: 36, height: 36)
                        .background(.quaternary, in: Circle()).frame(height: 42)
                }.disabled(reading).accessibilityLabel("Прикрепить")
                if !catalog.isRemote || catalog.remoteProfile.tools { skillMenu }
                if ready {
                    thinkingControl
                    Button { tuning = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "slider.horizontal.3")
                            Text("\(chat.contextLimit / 1024)K").font(.caption.weight(.semibold))
                        }.foregroundStyle(chat.memory.summary.isEmpty ? Color.secondary : Color.indigo)
                            .frame(minWidth: 52, minHeight: 40)
                    }.accessibilityLabel("Параметры модели").accessibilityValue("\(chat.contextLimit) токенов")
                }
                Spacer(minLength: 1)
                Button {
                    if chat.busy { chat.stop() }
                    else if !ready { models = true }
                    else { focused = false; chat.send() }
                } label: {
                    Image(systemName: chat.busy ? "stop.fill" : "arrow.up").font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.white).frame(width: 40, height: 40)
                        .background(canSend ? Color.indigo : Color.secondary.opacity(0.35), in: Circle())
                }.disabled(!canSend).accessibilityLabel(chat.busy ? "Остановить" : "Отправить").accessibilityIdentifier("send")
            }.buttonStyle(.plain)
        }
        .padding(12)
        .background(panel, in: .rect(cornerRadius: 27))
        .overlay(RoundedRectangle(cornerRadius: 27).stroke(.primary.opacity(0.055)))
        .shadow(color: .black.opacity(0.05), radius: 16, y: 5)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func openAttachment(_ item: Attachment) {
        focused = false
        preview = item
    }

    private var canSend: Bool { chat.busy || (!catalog.checkingModel && !reading && (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.attachments.isEmpty)) }

    private var skillMenu: some View {
        let name = chat.selectedGroup?.rawValue ?? chat.availableSkills.first { $0.id == chat.selectedSkill }?.title
        return Button { skillPicker = true } label: {
            HStack(spacing: 6) {
                Image(systemName: chat.toolsEnabled ? "square.stack.3d.up" : "slash.circle")
                Text(!chat.toolsEnabled ? "Выкл." : name ?? "Навыки")
                    .lineLimit(1).minimumScaleFactor(0.8)
            }.font(.subheadline.weight(.medium)).padding(.horizontal, 10).frame(height: 36)
                .foregroundStyle(name == nil ? Color.secondary : Color.indigo)
                .background(Color.indigo.opacity(name == nil ? 0.065 : 0.13), in: Capsule())
        }
    }

    @ViewBuilder private var thinkingControl: some View {
        switch chat.capabilities.thinking {
        case .toggle:
            Button { chat.settings.thinking.toggle() } label: {
                thoughtIcon(on: chat.settings.thinking)
            }.accessibilityLabel("Рассуждения").accessibilityValue(chat.settings.thinking ? "Включены" : "Выключены")
                .sensoryFeedback(.selection, trigger: chat.settings.thinking)
        case .effort:
            Menu {
                Picker("Усилие", selection: $chat.settings.effort) {
                    ForEach(catalog.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                }
            } label: { thoughtIcon(on: chat.settings.effort != .none && chat.settings.effort != .automatic) }
            .accessibilityLabel("Усилие рассуждений").accessibilityValue(chat.settings.effort.title)
        case .always, .none: EmptyView()
        }
    }

    private func thoughtIcon(on: Bool) -> some View {
        Image(systemName: "brain.head.profile").font(.body.weight(.medium)).frame(width: 36, height: 36)
            .foregroundStyle(on ? Color.white : .secondary)
            .background(on ? Color.indigo : Color.secondary.opacity(0.07), in: Circle())
    }
}
