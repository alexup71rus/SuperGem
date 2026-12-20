import Foundation

enum ChatReview: String, Codable {
    case pending, approved, rejected, edited

    var acceptsResponse: Bool { self == .approved || self == .edited }
}

struct ChatAttempt: Codable, Equatable {
    var model: String
    var modelPath: String?
    var previousID: UUID?
    var review: ChatReview = .pending
    var failure: String? = nil
    var originalMessages: [StudioMessage]?
}

struct TrainingSelection {
    private(set) var dialogs = [StudioRecord]()
    private(set) var disconnected = Set<UUID>()
    private(set) var includedCount = 0

    init(_ rows: [StudioRecord]) {
        self.init(rows, comparisonTarget: nil)
    }

    static func dialogForComparison(_ row: StudioRecord, in rows: [StudioRecord]) -> StudioRecord? {
        guard row.issue == nil, (try? row.check()) != nil else { return nil }
        let earlier = rows.prefix { $0.id != row.id }
        let selection = Self(Array(earlier) + [row], comparisonTarget: row.id)
        return selection.dialogs.last
    }

    private init(_ rows: [StudioRecord], comparisonTarget: UUID?) {
        // Retain every selected parent while composing branches, but emit only
        // the tips. Excluded phone turns break the chain at that point.
        var assembled = [UUID: StudioRecord]()
        var joinedParents = Set<UUID>()
        for row in rows where row.suitable || row.id == comparisonTarget {
            let parentID = row.phone?.previousID ?? row.attempt?.previousID
            let parent = parentID.flatMap { assembled[$0] }
            if let parent, let joined = Self.join(parent, with: row) {
                assembled[row.id] = joined
                joinedParents.insert(parent.id)
            } else if row.phone == nil && parentID != nil && row.id != comparisonTarget {
                disconnected.insert(row.id)
                continue
            } else {
                assembled[row.id] = row
            }
            includedCount += 1
        }
        dialogs = rows.compactMap { row -> StudioRecord? in
            guard !joinedParents.contains(row.id), let dialog = assembled[row.id],
                  !dialog.targets.isEmpty || row.id == comparisonTarget else { return nil }
            return dialog
        }
    }

    static func join(_ parent: StudioRecord, with row: StudioRecord) -> StudioRecord? {
        if let phone = row.phone {
            guard parent.phone?.chatID == phone.chatID else { return nil }
        } else {
            guard let attempt = row.attempt, let older = parent.attempt, older.modelPath == attempt.modelPath else {
                return nil
            }
        }

        guard parent.messages.count + row.messages.count <= 256 else { return nil }
        var combined = row
        combined.tools = parent.tools
        let parentTools = Dictionary(parent.tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        if row.phone == nil && !Set(parentTools.keys).isSubset(of: Set(row.tools.map(\.name))) { return nil }
        for tool in row.tools {
            if let earlier = parentTools[tool.name] {
                guard earlier.needsTime == tool.needsTime, earlier.summary == tool.summary,
                      let old = try? StudioJSON.object(earlier.parameters, field: earlier.name),
                      let new = try? StudioJSON.object(tool.parameters, field: tool.name),
                      let oldSchema = try? StudioJSON.encode(old),
                      let newSchema = try? StudioJSON.encode(new),
                      oldSchema == newSchema else { return nil }
            } else {
                combined.tools.append(tool)
            }
        }

        let parentIDs = Set(parent.messages.flatMap(\.calls).map(\.id))
        var usedIDs = parentIDs.union(row.messages.flatMap(\.calls).map(\.id))
        var replacements = [String: String]()
        // Call IDs are local to the original row. Rewrite only copies in the
        // combined dialog, keeping result references and message IDs intact.
        for call in row.messages.flatMap(\.calls) where parentIDs.contains(call.id) {
            var candidate = "\(row.id.uuidString)-\(replacements.count)"
            while !usedIDs.insert(candidate).inserted { candidate += "-" }
            replacements[call.id] = candidate
        }
        combined.messages = parent.messagesForTraining + row.messagesForTraining.map { original in
            var message = original
            if row.phone == nil { message.introduced.removeAll { parentTools[$0] != nil } }
            if let id = message.resultFor, let replacement = replacements[id] { message.resultFor = replacement }
            for index in message.calls.indices {
                if let replacement = replacements[message.calls[index].id] { message.calls[index].id = replacement }
            }
            return message
        }
        return (try? combined.check()) != nil ? combined : nil
    }
}

extension StudioRecord {
    // Older iPhone conversations only recorded calls and tools opened by them.
    // Resolve each question's menu before it shares a schema with other questions.
    fileprivate var messagesForTraining: [StudioMessage] {
        guard phone != nil else { return messages }
        var result = messages
        for i in messages.indices where messages[i].role == .assistant && messages[i].availableTools == nil {
            result[i].availableTools = toolNames(before: i)
        }
        return result
    }

    mutating func review(_ decision: ChatReview) throws {
        guard var attempt else { return }
        refreshIssue()
        if decision.acceptsResponse {
            if let issue { throw SuperGemError(issue) }
            if attempt.failure != nil {
                guard decision == .edited, let original = attempt.originalMessages,
                      !sameAnswers(as: original) else {
                    throw SuperGemError("Исправьте ответ или вызов функции перед включением в обучение.")
                }
            }
            attempt.failure = nil
        }
        attempt.review = decision
        self.attempt = attempt
    }

    // Editing the question or reopening JSON (new message IDs) cannot repair a failed generation.
    private func sameAnswers(as original: [StudioMessage]) -> Bool {
        messages.filter { $0.role == .assistant }.elementsEqual(original.filter { $0.role == .assistant }) { a, b in
            a.text.clean == b.text.clean && a.calls.elementsEqual(b.calls) { left, right in
                guard left.name == right.name else { return false }
                if let x = try? left.toolCall(), let y = try? right.toolCall() {
                    return NSDictionary(dictionary: x.arguments).isEqual(to: y.arguments)
                }
                return left.arguments.clean == right.arguments.clean
            }
        }
    }
}
