import SwiftUI

struct SkillsSettingsView: View {
    @ObservedObject var library: SkillLibrary
    @State private var draft: SkillDraft?
    @State private var problem: String?
    var improve: ((String) async throws -> SkillDraft)? = nil
    var remote = false

    private var authoredSkills: [SkillInfo] {
        library.skills.filter(\.isAuthored).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var otherSkills: [SkillInfo] { library.skills.filter { !$0.isAuthored } }

    var body: some View {
        List {
            Section("Мои навыки") {
                Button("Создать навык", systemImage: "plus.circle") { draft = SkillDraft() }
                ForEach(authoredSkills) { skill in
                    HStack(spacing: 12) {
                        Button {
                            edit(skill)
                        } label: {
                            HStack {
                                skillDetails(skill)
                                Spacer(minLength: 4)
                                Image(systemName: "pencil")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityHint("Редактировать навык")
                        Toggle("Включить \(skill.title)", isOn: enablement(of: skill))
                            .labelsHidden()
                            .fixedSize()
                    }
                }
            }
            if !otherSkills.isEmpty {
                Section {
                    ForEach(otherSkills) { skill in
                        Toggle(isOn: enablement(of: skill)) { skillDetails(skill) }
                    }
                } header: {
                    Text("Другие навыки")
                } footer: {
                    Text("Папки для ручного импорта находятся в «Файлы» → «На iPhone» → SuperGem → Skills.")
                }
            }
            if !library.errors.isEmpty {
                Section("Ошибки загрузки") {
                    ForEach(Array(library.errors.enumerated()), id: \.offset) { _, error in
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                }
            }
            Section {
                Button("Обновить список", systemImage: "arrow.clockwise") { library.reload() }
            }
        }
        .navigationTitle("Навыки")
        .refreshable { library.reload() }
        .sheet(item: $draft) { item in
            SkillEditorView(library: library, draft: item, improve: improve, remote: remote)
        }
        .alert("Не удалось открыть навык", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {
            Button("ОК", role: .cancel) { problem = nil }
        } message: {
            Text(problem ?? "")
        }
    }

    private func enablement(of skill: SkillInfo) -> Binding<Bool> {
        Binding(get: { library.isEnabled(skill.id) }, set: { library.setEnabled($0, for: skill.id) })
    }

    private func edit(_ skill: SkillInfo) {
        do {
            draft = try library.draft(for: skill.id)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func skillDetails(_ skill: SkillInfo) -> some View {
        let names = Set(skill.uses)
        let sources = names.isEmpty ? [] : SkillSourceChoice.choices(in: library, including: names)
            .filter { !names.isDisjoint(with: $0.toolNames) }.map(\.title)
        return VStack(alignment: .leading, spacing: 5) {
            Label(skill.title, systemImage: skill.artifactTool == nil ? "doc.text" : "rectangle.on.rectangle")
                .font(.headline)
                .foregroundStyle(.primary)
            Text(skill.summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !skill.isAuthored {
                Text(skill.id)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let cardID = skill.cardSkillID {
                let card = library.reusableCards.first { $0.id == cardID }
                let title = card.map { library.isEnabled($0.id) ? $0.title : "\($0.title) · выключена" }
                Label(title ?? "\(cardID) · недоступна", systemImage: "rectangle.on.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !sources.isEmpty {
                Label(sources.joined(separator: ", "), systemImage: "wrench.and.screwdriver")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !skill.servers.isEmpty {
                Label(skill.servers.map(\.name).joined(separator: ", "), systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
