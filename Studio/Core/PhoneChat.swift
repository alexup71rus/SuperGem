import Foundation

struct PhoneOrigin: Codable, Equatable {
    let chatID: UUID
    var previousID: UUID?
    var originalMessages: [StudioMessage]?
    var modelSHA256: String?
}

struct PhoneSnapshot: Sendable {
    let index: Data
    let rows: [Data]
}

// Decode only the text exchange. In particular, never persist the full ChatItem,
// reasoning, attachments, memory, or provider-specific metadata in Studio.
enum PhoneChat {
    private struct Manifest: Decodable {
        let version: Int
        let rows: [UUID]
        let generating: Bool
        let contextStart: Int
    }

    private struct Row: Decodable {
        struct Attachment: Decodable {}
        struct Activity: Decodable {
            let name: String?
            let failed: Bool?
            let result: String?
        }
        struct Item: Decodable {
            let id: UUID
            let user: Bool
            let createdAt: Date
            let text: String
            let problem: String?
            let interruption: String?
            let toolResponseFailed: Bool?
            let activities: [Activity]?
            let attachments: [Attachment]?
            let toolTurns: [Step]?
            let context: String?
            let toolNamesByStep: [[String]]?
            let guidanceByStep: [ChatGuidance]?
            let generationByStep: [ChatGeneration]?
            let utcOffset: Int?
            let modelSHA256: String?

            var hasFailedToolResponse: Bool {
                if let toolResponseFailed { return toolResponseFailed }
                // Older builds saved the final validation error as assistant text.
                // A successful retry can keep that activity and records the final menus.
                guard toolNamesByStep == nil, guidanceByStep == nil,
                      let last = activities?.last, last.name == "Проверка вызова", last.failed == true,
                      let reason = last.result else {
                    return false
                }
                return text == "Не удалось завершить ответ. " + reason
            }
        }
        let item: Item
    }

    private struct Step: Decodable {
        let role: String
        let text: String
        let calls: [ToolCall]
        let callID: String?
        let introducedTools: [String]?

        func message() throws -> StudioMessage {
            guard let role = MessageRole(rawValue: role), role == .assistant || role == .tool else {
                throw PhoneTransfer.Failure.unsupported
            }
            return StudioMessage(role: role, text: text, calls: try calls.map {
                StudioCall(id: $0.id, name: $0.name, arguments: try StudioJSON.encode($0.arguments, pretty: true))
            }, resultFor: callID, introduced: introducedTools ?? [])
        }
    }

    static func decode(_ source: PhoneSnapshot, catalog: [StudioTool]) throws -> [StudioRecord] {
        do { return try read(source, catalog: catalog) }
        catch is CancellationError { throw CancellationError() }
        catch let issue as PhoneTransfer.Failure { throw issue }
        catch { throw PhoneTransfer.Failure.unsupported }
    }

    private static func read(_ source: PhoneSnapshot, catalog: [StudioTool]) throws -> [StudioRecord] {
        let decoder = PropertyListDecoder()
        let manifest = try decoder.decode(Manifest.self, from: source.index)
        guard manifest.version == 1 else { throw PhoneTransfer.Failure.unsupported }
        guard !manifest.generating, source.rows.count.isMultiple(of: 2), source.rows.count == manifest.rows.count,
              (0...source.rows.count).contains(manifest.contextStart), manifest.contextStart.isMultiple(of: 2),
              Set(manifest.rows).count == source.rows.count else { throw PhoneTransfer.Failure.interrupted }
        guard !source.rows.isEmpty else { throw PhoneTransfer.Failure.empty }

        let definitions = Dictionary(catalog.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var records = [StudioRecord]()
        var previous: StudioRecord?
        var ids = Set<UUID>()
        for i in stride(from: 0, to: source.rows.count, by: 2) {
            try Task.checkCancellation()
            let question = try decoder.decode(Row.self, from: source.rows[i]).item
            let reply = try decoder.decode(Row.self, from: source.rows[i + 1]).item
            guard question.user, !reply.user, ids.insert(question.id).inserted, ids.insert(reply.id).inserted else {
                throw PhoneTransfer.Failure.interrupted
            }
            // Index row filenames change after every iOS checkpoint. Item IDs do not.
            var messages = [StudioMessage(id: question.id, role: .user, text: question.text, sentAt: question.createdAt, utcOffset: question.utcOffset)]
            messages += try (reply.toolTurns ?? []).map { try $0.message() }
            messages.append(StudioMessage(id: reply.id, role: .assistant, text: reply.text))
            // On a text-only follow-up the app can replay a visible card's
            // data instead of a tool round. Keep references only when the data
            // is already present verbatim in an imported call or result.
            if let context = reply.context, !context.isEmpty {
                let calls = messages.flatMap(\.calls)
                for index in messages.indices where messages[index].role == .tool {
                    guard let call = calls.first(where: { $0.id == messages[index].resultFor }) else { continue }
                    let options: [StudioMessage.CardFallback] = [.arguments, .detail, .result]
                    messages[index].cardFallback = options.first { kind in
                        guard let text = kind.text(call: call, result: messages[index].text), !text.isEmpty else { return false }
                        return ("\n" + context + "\n").contains("\n" + text + "\n")
                    }
                }
            }
            let answers = messages.indices.filter { messages[$0].role == .assistant }
            if let rules = reply.guidanceByStep, rules.count == answers.count {
                for (index, rule) in zip(answers, rules) { messages[index].guidance = rule }
            }
            if let menu = reply.toolNamesByStep, menu.count == answers.count {
                for (index, names) in zip(answers, menu) {
                    messages[index].availableTools = names
                }
            }
            if let steps = reply.generationByStep, steps.count == answers.count {
                for (index, var step) in zip(answers, steps) {
                    // Verify against the original before any user edits. Don't
                    // persist a device fingerprint in the editable library.
                    step.fingerprint = nil
                    messages[index].generation = step
                }
            }
            let origin = PhoneOrigin(chatID: records.first?.id ?? question.id,
                                     previousID: i == manifest.contextStart ? nil : records.last?.id,
                                     modelSHA256: reply.modelSHA256)
            var row = StudioRecord(id: question.id, messages: messages, included: false,
                                   created: question.createdAt, origin: "SuperGem · iPhone", phone: origin)
            // Recover definitions from Studio. Older chats contain the calls
            // and newly introduced functions, without the whole tool menu.
            row.resolveTools(available: definitions)
            if reply.problem != nil || reply.interruption != nil || reply.hasFailedToolResponse {
                row.issue = "Ответ на iPhone прерван или завершился ошибкой. Проверьте и исправьте его."
            } else if question.attachments?.isEmpty == false || reply.attachments?.isEmpty == false {
                row.issue = "Вложения остались на iPhone. Проверьте, достаточно ли текста для обучения."
            }
            // Work on an in-memory copy of the complete import, independently
            // of which rows the user will later select or rewrite.
            let combined = previous.flatMap { origin.previousID == $0.id ? TrainingSelection.join($0, with: row) : nil } ?? row
            if row.issue == nil {
                if reply.toolNamesByStep.map({ $0.count != answers.count }) == true ||
                    reply.guidanceByStep.map({ $0.count != answers.count }) == true ||
                    reply.generationByStep.map({ $0.count != answers.count }) == true {
                    row.issue = "В чате не совпадает количество ответов и сохранённых шагов. Проверьте контекст."
                } else if let steps = reply.generationByStep {
                    let specs = try combined.checkedTools()
                    for (j, step) in zip(answers, steps) where step.source == .model {
                        let position = combined.messages.count - messages.count + j
                        let visible = combined.visibleTools(before: position, from: specs)
                        let prompt = try combined.promptMessages(before: position, visible: visible).map { try $0.turn() }
                        guard let expected = step.fingerprint, ChatReplay.fingerprint(prompt, tools: visible) == expected else {
                            row.issue = "Контекст отличается от iPhone. Проверьте историю, результаты и инструменты перед обучением."
                            break
                        }
                    }
                }
            }
            previous = combined
            records.append(row)
        }
        return records
    }
}

struct PhoneImport {
    let records: [StudioRecord]
    let existingDataset: UUID?
    let additions: [StudioRecord]
    var duplicateCount: Int { records.count - additions.count }
    var calls: Int { records.reduce(0) { $0 + $1.callCount } }
    var results: Int { records.reduce(0) { $0 + $1.messages.filter { $0.role == .tool }.count } }
    var issues: Int { additions.filter { $0.issue != nil }.count }

    init(_ records: [StudioRecord], library: StudioLibrary) throws {
        guard !records.isEmpty else { throw PhoneTransfer.Failure.empty }
        let owners = try library.owners(of: records.map(\.id))
        let targets = Set(owners.values)
        guard targets.count <= 1 else {
            throw SuperGemError("Части чата уже есть в разных наборах. Существующие записи сохранены без изменений.")
        }
        self.records = records
        existingDataset = targets.first
        additions = records.filter { owners[$0.id] == nil }
    }
}
