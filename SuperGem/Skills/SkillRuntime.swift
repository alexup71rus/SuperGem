import Foundation

struct SkillToolOutput {
    let text: String
    var data: [String: Any]? = nil
    var source: URL? = nil
    var detail: String? = nil

    static func mcp(_ response: String) throws -> Self {
        guard let result = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any] else {
            throw SuperGemError("Ожидался результат инструмента MCP.")
        }
        let text = (result["content"] as? [[String: Any]])?.compactMap { part in
            part["type"] as? String == "text" ? part["text"] as? String : nil
        }.joined(separator: "\n") ?? ""
        if result["isError"] as? Bool == true {
            throw SuperGemError(text.isEmpty ? "Инструмент MCP вернул ошибку." : String(text.prefix(1024)))
        }
        let data = result["structuredContent"] as? [String: Any]
            ?? ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
        let summary = text.isEmpty ? try data.map(toolJSON) ?? response : text
        return Self(text: String(summary.prefix(4096)), data: data)
    }
}

// A binding exists only while its owning skill is enabled. Permission flags
// come from the compiled provider, never from an imported manifest.
struct SkillBinding {
    let owner: String
    let declaration: SkillTool
    let spec: ToolSpec
    let title: String
    let network: Bool
    let privateRead: Bool
    let mutates: Bool

    var destination: String? {
        guard let server = declaration.server, let remote = declaration.remoteName else { return nil }
        return "\(server.name) · \(server.url.host ?? "") → \(remote)"
    }

    @MainActor func invoke(_ call: ToolCall, hub: ToolHub) async throws -> SkillToolOutput {
        try SkillSchema.validate(call.arguments, against: spec.schema, path: call.name)
        if let server = declaration.server, let remote = declaration.remoteName {
            let response = try await hub.callSkillMCP(server, tool: remote, arguments: call.arguments)
            return try .mcp(response)
        }
        return try await hub.nativeSkills.run(call)
    }
}

@MainActor
struct SkillRuntime {
    let hub: ToolHub
    let library: SkillLibrary
    let active: [String: ActiveSkill]

    static func check(_ skill: ActiveSkill) throws {
        for tool in skill.tools {
            if tool.native {
                guard NativeSkillTools.definitions[tool.name]?.owner == skill.id else {
                    throw SuperGemError("Навыку недоступен обработчик «\(tool.name)».")
                }
            } else if NativeSkillTools.definitions[tool.name] != nil {
                throw SuperGemError("Имя «\(tool.name)» занято локальным инструментом.")
            }
        }
        if let renderer = skill.tool, NativeSkillTools.definitions[renderer.name] != nil {
            throw SuperGemError("Имя карточки совпадает с локальным инструментом.")
        }
    }

    var bindings: [SkillBinding] {
        let used = Set(active.values.flatMap { $0.uses + ($0.source?.toolNames ?? []) })
        return library.enabledSkills.flatMap { info in
            info.tools.compactMap { tool -> SkillBinding? in
                if tool.native {
                    guard tool.direct || active[info.id] != nil || used.contains(tool.name),
                          let provider = NativeSkillTools.definitions[tool.name], provider.owner == info.id else { return nil }
                    return SkillBinding(owner: info.id, declaration: tool, spec: provider.spec, title: provider.title,
                                        network: provider.network, privateRead: provider.privateRead, mutates: provider.mutates)
                }
                guard let server = tool.server, let spec = tool.spec, hub.mcpEnabled, hub.isApproved(server),
                      NativeSkillTools.definitions[tool.name] == nil,
                      let instance = active[info.id], instance.servers.contains(server) else { return nil }
                return SkillBinding(owner: info.id, declaration: tool, spec: spec, title: info.title + " · " + tool.name,
                                    network: true, privateRead: false, mutates: true)
            }
        }
    }

    var directIDs: Set<String> {
        Set(library.enabledSkills.compactMap { info in
            guard !info.tools.isEmpty, info.servers.isEmpty, info.uses.isEmpty,
                  info.tools.allSatisfy({ $0.direct && NativeSkillTools.definitions[$0.name]?.owner == info.id }),
                  info.artifactTool == nil || info.tools.contains(where: { $0.render == "self" }) else { return nil }
            return info.id
        })
    }

    func binding(_ name: String) -> SkillBinding? { bindings.first { $0.spec.name == name } }

    func isCurrent(_ binding: SkillBinding) -> Bool {
        guard let live = self.binding(binding.spec.name) else { return false }
        return live.owner == binding.owner && live.declaration.server == binding.declaration.server
            && live.declaration.remoteName == binding.declaration.remoteName
            && live.declaration.render == binding.declaration.render
    }

    func present(_ output: SkillToolOutput, via binding: SkillBinding) -> (text: String, card: Artifact?) {
        guard let target = binding.declaration.render else { return (output.text, nil) }
        let id = target == "self" ? binding.owner : target
        // The operation has already completed. A presentation failure must never
        // enter the tool retry loop, especially for a mutation on an MCP server.
        func fallback(_ reason: String) -> (String, Artifact?) {
            ("Инструмент выполнен. " + reason + " Покажи результат текстом, не повторяй вызов. " + output.text, nil)
        }
        guard library.isEnabled(id) else {
            return fallback("Карточка недоступна.")
        }
        guard let data = output.data else {
            return fallback("Для карточки нужен объект JSON.")
        }
        do {
            let renderer = try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": id]))
            let card = try renderer.render(data)
            return ("Карточка «" + card.title + "» показана в чате. " + output.text, card)
        } catch {
            return fallback("Карточка недоступна. " + error.localizedDescription)
        }
    }
}

extension ActiveSkill {
    var standaloneCard: Bool {
        !isAuthored && !instant && servers.isEmpty && tools.isEmpty && uses.isEmpty && renderer != nil
    }

    var genericServers: [SkillServer] {
        servers.filter { server in !tools.contains { $0.server == server } }
    }

    var requestedTools: Set<String> {
        var names = Set(uses + (source?.toolNames ?? []) + tools.map(\.name))
        if !genericServers.isEmpty {
            names.formUnion(ToolGroup.mcp.toolNames)
        }
        return names
    }
}
