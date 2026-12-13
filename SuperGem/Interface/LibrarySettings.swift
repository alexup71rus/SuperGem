import SwiftUI

struct LibrarySettings: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @ObservedObject var hub: ToolHub
    @ObservedObject var documents: DocumentSources
    @ObservedObject var kiwix: KiwixStore
    @Environment(\.dismiss) private var dismiss
    var showModel: () -> Void
    var tune: () -> Void

    init(chat: ChatSession, showModel: @escaping () -> Void, tune: @escaping () -> Void) {
        self.chat = chat
        catalog = chat.catalog
        hub = chat.hub
        documents = chat.hub.documents
        kiwix = chat.hub.kiwix
        self.showModel = showModel
        self.tune = tune
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Знания") {
                    source("Kiwix", "books.vertical.fill", .orange, detail: kiwixDetail, enabled: $hub.kiwixEnabled) {
                        KiwixView(store: kiwix)
                    }
                    source("Мои документы", "folder.fill", .blue,
                           detail: "Источники · \(documents.enabledCount) из \(documents.totalCount)", enabled: $hub.libraryEnabled) {
                        DocumentSourcesView(sources: documents)
                    }
                    source("Память", "brain.head.profile", .purple,
                           detail: "Личные факты · \(hub.facts.count) из \(ToolHub.factLimit)", enabled: $hub.factsEnabled) {
                        PersonalFactsView(hub: hub)
                    }
                    source("Веб-поиск", "globe", .teal, detail: hub.hasBraveKey ? "Brave Search" : "Википедия онлайн", enabled: $hub.webEnabled) {
                        WebSearchSettings(hub: hub)
                    }
                }
                Section {
                    NavigationLink {
                        SkillsSettingsView(library: chat.skills, improve: chat.skillImprover, remote: catalog.isRemote)
                    } label: { Label("Навыки и карточки", systemImage: "square.stack.3d.up") }
                    NavigationLink { ToolsSettingsView(hub: hub).onAppear { chat.refreshServers() } } label: {
                        Label("Инструменты и MCP", systemImage: "wrench.and.screwdriver")
                    }
                    Toggle("Разрешить инструменты", isOn: $chat.toolsEnabled)
                } footer: {
                    Text("Выключите инструменты, чтобы приостановить доступ модели ко всем источникам и навыкам.")
                }
                Section {
                    Button(action: showModel) {
                        HStack {
                            Label("Модель", systemImage: "cpu")
                            Spacer()
                            Text(catalog.isRemote ? RemoteProfile.load().model : catalog.current?.title ?? "Выбрать")
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if catalog.isRemote || catalog.current != nil {
                        Button(action: tune) { Label("Параметры модели", systemImage: "slider.horizontal.3") }
                    }
                } footer: {
                    Text("Модель на iPhone работает локально. Веб-поиск, погода и внешние серверы используют сеть. Чат хранится до очистки или закрытия приложения.")
                }
            }
            .navigationTitle("Настройки")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }

    private var kiwixDetail: String {
        if kiwix.busy { return kiwix.status }
        if kiwix.archives.isEmpty { return "Каталог офлайн-справочников" }
        return "Архивы · \(kiwix.enabledCount) из \(kiwix.archives.count)"
    }

    private func source<Destination: View>(_ title: String, _ symbol: String, _ color: Color, detail: String,
                                           enabled: Binding<Bool>, @ViewBuilder destination: () -> Destination) -> some View {
        HStack(spacing: 10) {
            NavigationLink(destination: destination()) {
                HStack(spacing: 11) {
                    Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                        .frame(width: 34, height: 34).foregroundStyle(.white)
                        .background(color.gradient, in: .rect(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            Toggle(title, isOn: enabled).labelsHidden().fixedSize().accessibilityLabel("Разрешить источник " + title)
        }.padding(.vertical, 3)
    }
}
