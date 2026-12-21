import SwiftUI

struct ToolsSettingsView: View {
    @ObservedObject var hub: ToolHub
    @State private var serverName = ""
    @State private var serverURL = ""
    @State private var serverToken = ""
    @State private var pendingApproval: SkillServer?
    @State private var tokenServer: SkillServer?
    @State private var skillToken = ""
    @State private var error = ""

    var body: some View {
        Form {
            Section {
                Toggle("Инструменты MCP", isOn: $hub.mcpEnabled)
                ForEach(hub.manualServers) { server in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(server.name)
                        Text(server.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Удалить", role: .destructive) { perform { try hub.removeServer(server) } }
                    }
                }
                DisclosureGroup("Добавить сервер") {
                    TextField("Имя", text: $serverName)
                    TextField("HTTPS-адрес", text: $serverURL).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Токен Bearer (если нужен)", text: $serverToken)
                    Button("Сохранить сервер") {
                        perform {
                            try hub.addServer(name: serverName, address: serverURL, token: serverToken)
                            serverName = ""
                            serverURL = ""
                            serverToken = ""
                        }
                    }
                    .disabled(serverName.isEmpty || serverURL.isEmpty)
                }
            } header: {
                Text("Серверы MCP")
            } footer: {
                Text("Подключение открывается по запросу. Адрес должен поддерживать MCP Streamable HTTP.")
            }

            if !hub.registeredSkillServers.isEmpty {
                Section("Серверы навыков") {
                    ForEach(Array(hub.registeredSkillServers.enumerated()), id: \.offset) { _, server in
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle(server.name, isOn: Binding(get: { hub.isApproved(server) }, set: { allowed in
                                if allowed { pendingApproval = server }
                                else { hub.setApproval(false, for: server) }
                            }))
                            Text(server.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                            Button("Настроить токен Bearer") { tokenServer = server; skillToken = "" }
                                .font(.subheadline)
                        }
                    }
                }
            }
        }
        .navigationTitle("Инструменты")
        .navigationBarTitleDisplayMode(.inline)
        .tint(.indigo)
        .confirmationDialog("Разрешить подключение?", isPresented: Binding(
            get: { pendingApproval != nil }, set: { if !$0 { pendingApproval = nil } }
        ), titleVisibility: .visible, presenting: pendingApproval) { server in
            Button("Разрешить") { hub.setApproval(true, for: server); pendingApproval = nil }
        } message: { server in
            Text("Навык сможет отправлять запросы на \(server.url.absoluteString).")
        }
        .alert("Токен Bearer", isPresented: Binding(get: { tokenServer != nil }, set: { if !$0 { tokenServer = nil } }),
               presenting: tokenServer) { server in
            SecureField("Токен", text: $skillToken)
            Button("Сохранить") {
                perform { try hub.setSkillBearer(skillToken, for: server); skillToken = "" }
            }
            Button("Отмена", role: .cancel) { skillToken = "" }
        } message: { _ in
            Text("Чтобы удалить токен, сохраните пустое поле.")
        }
        .alert("Не удалось сохранить", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("Закрыть") { error = "" }
        } message: { Text(error) }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = error.localizedDescription }
    }
}

struct WebSearchSettings: View {
    @ObservedObject var hub: ToolHub
    @State private var langSearchKey = ""
    @State private var braveKey = ""
    @State private var error = ""

    var body: some View {
        Form {
            Section {
                Picker("Поиск", selection: $hub.webSearchProvider) {
                    ForEach(hub.searchProviders, id: \.self) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }
                if hub.webSearchProvider == .duckDuckGo {
                    Toggle("Предпочитать русскоязычные сайты", isOn: $hub.preferRussianSearchDomains)
                }
            } footer: {
                Text("DuckDuckGo ищет по интернету без ключа. Можно выбрать поиск только в Википедии. Для пересказа или перевода статьи вставьте в сообщение HTTPS-ссылку. iPhone прочитает страницу напрямую.")
            }
            if hub.webSearchProvider == .langSearch {
                Section {
                    Toggle("Сначала поиск по сайтам .ru", isOn: $hub.preferRussianSearchDomains)
                } footer: {
                    Text("LangSearch ищет запросы с кириллицей в зоне .ru. Если результатов нет, ищет по всему интернету. Ограничение не применяется к запросам с site:.")
                }
            }
            providerSection("LangSearch", key: $langSearchKey, hasKey: hub.hasLangSearchKey,
                            url: URL(string: "https://langsearch.com/dashboard")!, save: hub.setLangSearchKey)
            providerSection("Brave Search", key: $braveKey, hasKey: hub.hasBraveKey,
                            url: URL(string: "https://api-dashboard.search.brave.com/register")!, save: hub.setBraveKey)
        }
        .navigationTitle("Веб-поиск")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Не удалось сохранить", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("Закрыть") { error = "" }
        } message: { Text(error) }
    }

    private func providerSection(_ name: String, key: Binding<String>, hasKey: Bool, url: URL,
                                 save: @escaping (String) throws -> Void) -> some View {
        Section {
            SecureField(hasKey ? "Новый ключ \(name)" : "Ключ \(name)", text: key)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("Сохранить ключ") {
                    perform {
                        try save(key.wrappedValue)
                        key.wrappedValue = ""
                    }
                }
            }
            if hasKey {
                Button("Удалить ключ \(name)", role: .destructive) {
                    perform {
                        try save("")
                        key.wrappedValue = ""
                    }
                }
            }
            Link("Получить ключ \(name)", destination: url)
        } header: {
            Text(name)
        } footer: {
            if name == "LangSearch" {
                Text("После сохранения ключа сервис появится в списке поисковых систем.")
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = error.localizedDescription }
    }
}

struct PersonalFactsView: View {
    @ObservedObject var hub: ToolHub
    @State private var query = ""
    @State private var editing: PersonalFact?
    @State private var deleting: PersonalFact?
    @State private var editorOpen = false
    @State private var text = ""
    @State private var error = ""

    var body: some View {
        List {
            Section {
                let visible = hub.facts.filter { query.isEmpty || $0.text.localizedStandardContains(query) }
                if visible.isEmpty {
                    Text(query.isEmpty ? "Пока нет сохранённых фактов." : "Ничего не найдено.")
                        .foregroundStyle(.secondary)
                }
                ForEach(visible) { fact in
                    Button(fact.text) { edit(fact) }
                        .foregroundStyle(.primary)
                        .swipeActions {
                            Button("Удалить", role: .destructive) { deleting = fact }
                        }
                }
            } header: {
                Text("\(hub.facts.count) из \(ToolHub.factLimit)")
            } footer: {
                Text("Когда память заполнится, новый факт заменит запись, которую обновляли раньше остальных.")
            }
        }
        .navigationTitle("Личные факты")
        .searchable(text: $query, prompt: "Поиск по фактам")
        .toolbar {
            Button { edit(nil) } label: { Label("Добавить факт", systemImage: "plus") }
        }
        .sheet(isPresented: $editorOpen) {
            NavigationStack {
                Form {
                    TextEditor(text: $text).frame(minHeight: 140)
                    Text("\(text.count) из 400").foregroundStyle(.secondary)
                }
                .navigationTitle(editing == nil ? "Новый факт" : "Правка факта")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Отмена") { editorOpen = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Сохранить") {
                            do {
                                try hub.saveFact(id: editing?.id, text: text)
                                editorOpen = false
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 400)
                    }
                }
                .alert("Ошибка", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
                    Button("Закрыть") { error = "" }
                } message: { Text(error) }
            }
            .tint(.indigo)
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog("Удалить факт?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { fact in
            Button("Удалить", role: .destructive) {
                try? hub.deleteFact(fact.id)
                deleting = nil
            }
        }
    }

    private func edit(_ fact: PersonalFact?) {
        editing = fact
        text = fact?.text ?? ""
        editorOpen = true
    }
}
