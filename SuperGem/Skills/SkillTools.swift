import Foundation

struct SkillTool {
    let name: String
    let native: Bool
    let server: SkillServer?
    let remoteName: String?
    let spec: ToolSpec?
    let direct: Bool
    let render: String?

    static func parse(_ source: Any?, servers: [SkillServer]) throws -> [SkillTool] {
        guard let source else { return [] }
        guard let list = source as? [[String: Any]] else {
            throw SuperGemError("Поле tools должно быть списком инструментов.")
        }
        return try list.map { item in
            let render: String?
            if let value = item["render"] {
                guard let target = value as? String, validIdentifier(target) else {
                    throw SuperGemError("В render укажи self или идентификатор навыка с карточкой.")
                }
                render = target
            } else {
                render = nil
            }

            if let value = item["native"] {
                guard let name = value as? String, validIdentifier(name),
                      Set(item.keys).isSubset(of: ["native", "expose", "render"]),
                      item["expose"] == nil || item["expose"] as? String == "direct" else {
                    throw SuperGemError("Встроенный инструмент задаётся полем native, с необязательными expose: direct и render.")
                }
                return SkillTool(name: name, native: true, server: nil, remoteName: nil, spec: nil,
                                 direct: item["expose"] != nil, render: render)
            }

            guard Set(item.keys).isSubset(of: ["name", "description", "server", "tool", "schema", "render"]),
                  let name = item["name"] as? String, validIdentifier(name),
                  let description = item["description"] as? String, !SkillDraft.clean(description).isEmpty,
                  let schema = item["schema"] as? [String: Any], schema["type"] as? String == "object",
                  let serverName = item["server"] as? String, let server = servers.first(where: { $0.name == serverName }),
                  let remoteName = item["tool"] as? String, remoteName == SkillDraft.clean(remoteName),
                  !remoteName.isEmpty, remoteName.utf8.count <= 256,
                  remoteName.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw SuperGemError("У команды MCP нужны name, description, server из списка servers, tool и объектная schema.")
            }
            try SkillSchema.check(schema)
            return SkillTool(name: name, native: false, server: server, remoteName: remoteName,
                             spec: ToolSpec(name: name, summary: description, schema: schema), direct: false, render: render)
        }
    }

    static func parseUses(_ source: Any?) throws -> [String] {
        guard let source else { return [] }
        guard let names = source as? [String], names.allSatisfy(validIdentifier),
              Set(names).count == names.count else {
            throw SuperGemError("Поле uses должно содержать уникальные имена инструментов.")
        }
        return names
    }

    static func validIdentifier(_ text: String) -> Bool {
        text.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z"#, options: .regularExpression) != nil
    }
}

struct SkillExample: Decodable {
    enum Tint: String, Decodable { case blue, teal }

    let title: String
    let detail: String
    let prompt: String
    let symbol: String
    let tint: Tint
    let order: Int

    static func parse(_ source: Any?) throws -> Self? {
        guard let source else { return nil }
        guard let object = source as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object),
              let example = try? JSONDecoder().decode(Self.self, from: data),
              [example.title, example.detail, example.prompt, example.symbol].allSatisfy({ !SkillDraft.clean($0).isEmpty }) else {
            throw SuperGemError("Для примера нужны title, detail, prompt, symbol, tint (blue или teal) и целое число order.")
        }
        return example
    }
}
