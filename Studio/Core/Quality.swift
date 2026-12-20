import CryptoKit
import Foundation

enum QualitySplit {
    static func keys(_ row: StudioRecord) -> [String] {
        keys(row, includeEquivalentPrompts: true)
    }

    private static func keys(_ row: StudioRecord, includeEquivalentPrompts: Bool) -> [String] {
        let prompts = row.messages.filter { $0.role == .user }.map {
            $0.text.precomposedStringWithCompatibilityMapping.lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { !$0.isEmpty }
        // Keep legacy keys for inherited histories. A punctuation-only edit
        // must not put a near-copy of the same question in the other split.
        var keys = prompts.map { "prompt:" + $0 }
        if includeEquivalentPrompts {
            for prompt in prompts {
                let normalized = prompt.replacingOccurrences(of: "ё", with: "е").filter { $0.isLetter || $0.isNumber }
                if !normalized.isEmpty { keys.append("text:" + normalized) }
            }
        }
        if let phone = row.phone { keys.append("phone:" + phone.chatID.uuidString) }
        return keys
    }

    static func partition(_ rows: [StudioRecord], percent: Int, trainedKeys: Set<String> = [],
                          reserved: Set<UUID> = [], aliases: [UUID: Set<String>] = [:],
                          includeEquivalentPrompts: Bool = true) -> (train: [StudioRecord], test: [StudioRecord]) {
        let rows = rows.filter(\.suitable)
        guard percent > 0, !rows.isEmpty else { return (rows, []) }

        var parents = Array(rows.indices)
        var sizes = Array(repeating: 1, count: rows.count)
        func root(_ index: Int) -> Int {
            var latest = index
            while parents[latest] != latest {
                parents[latest] = parents[parents[latest]]
                latest = parents[latest]
            }
            return latest
        }

        var firstByKey: [String: Int] = [:]
        var rowKeys: [String] = []
        var trainOnly = Set<Int>()
        for (index, row) in rows.enumerated() {
            let keys = keys(row, includeEquivalentPrompts: includeEquivalentPrompts) + Array(aliases[row.id] ?? [])
            if !trainedKeys.isEmpty, keys.contains(where: { trainedKeys.contains(TrainingHistory.digest($0)) }) {
                trainOnly.insert(index)
            }
            rowKeys.append(keys.min() ?? "id:" + row.id.uuidString)
            for key in keys {
                guard let first = firstByKey[key] else {
                    firstByKey[key] = index
                    continue
                }
                let a = root(index), b = root(first)
                guard a != b else { continue }
                let (large, small) = sizes[a] >= sizes[b] ? (a, b) : (b, a)
                parents[small] = large
                sizes[large] += sizes[small]
            }
        }

        let groups = Dictionary(grouping: rows.indices, by: root)
        // Never test the model on a conversation (or equivalent prompt) used
        // for an earlier update, even if the answer has since been corrected.
        var selected = Set<Int>()
        let eligible = groups.values.filter { indices in
            guard trainOnly.isDisjoint(with: indices) else { return false }
            if indices.contains(where: { reserved.contains(rows[$0].id) }) {
                selected.formUnion(indices)
                return false
            }
            return true
        }
        let ordered = eligible.map { indices in
            let key = indices.map { rowKeys[$0] }.min() ?? ""
            return (indices: indices, key: key, hash: Array(SHA256.hash(data: Data(key.utf8))))
        }.sorted {
            $0.hash == $1.hash ? $0.key < $1.key : $0.hash.lexicographicallyPrecedes($1.hash)
        }

        let target = min(rows.count - 1, max(1, Int((Double(rows.count) * Double(min(100, percent)) / 100).rounded())))
        let remaining = target - selected.count
        var extra = Set<Int>()
        // Prefer a stable sample that fits the requested size, or a single
        // whole group when its size is closer.
        for group in ordered where group.indices.count <= remaining - extra.count {
            extra.formUnion(group.indices)
        }
        if remaining > 0,
           let nearest = ordered.min(by: { abs($0.indices.count - remaining) < abs($1.indices.count - remaining) }),
           extra.isEmpty || abs(nearest.indices.count - remaining) < remaining - extra.count {
            extra = Set(nearest.indices)
        }
        if selected.count + extra.count < rows.count { selected.formUnion(extra) }
        return (rows.indices.filter { !selected.contains($0) }.map { rows[$0] },
                rows.indices.filter { selected.contains($0) }.map { rows[$0] })
    }
}

struct QualityReport: Codable, Equatable {
    let records: Int
    let assistantTurns: Int
    let toolTurns: Int
    let noCallTurns: Int
    let toolScenarios: Int
    let textTurns: Int
    // Older reports have no separate measurement for responses after tools.
    var toolResultTextTurns: Int? = nil
    let before: QualityMetrics
    let after: QualityMetrics
    var decisions: DecisionComparison? = nil
}

/// Compare the same decision before and after adaptation. Only counts are
/// persisted, so the report contains neither prompts nor generated answers.
struct DecisionComparison: Codable, Equatable {
    struct Subset: Codable, Equatable {
        var count = 0
        var before = 0
        var after = 0

        mutating func record(_ first: Bool, _ second: Bool) {
            count += 1
            if first { before += 1 }
            if second { after += 1 }
        }
    }

    var gained = 0
    var lost = 0
    var avoided = 0
    var introduced = 0
    var followUps = Subset()
    var menuChanges = Subset()

    mutating func record(_ first: QualityTurnResult, _ second: QualityTurnResult,
                         needsTool: Bool, followUp: Bool, changedMenu: Bool) {
        let baseline = first.valid && (needsTool ? first.exactNames : !first.madeCall)
        let adapted = second.valid && (needsTool ? second.exactNames : !second.madeCall)
        if needsTool {
            if !baseline && adapted { gained += 1 }
            if baseline && !adapted { lost += 1 }
        } else {
            // An empty reply cannot count as fixing an unwanted call.
            if first.madeCall && adapted { avoided += 1 }
            if baseline && second.madeCall { introduced += 1 }
        }
        if followUp { followUps.record(baseline, adapted) }
        if changedMenu { menuChanges.record(baseline, adapted) }
    }
}

struct QualityMetrics: Codable, Equatable {
    var validTurns = 0
    var invalidTurns = 0
    var exactToolNameTurns = 0
    var exactToolTurns = 0
    var falseCallTurns = 0
    var exactToolScenarios = 0
    var textSimilarity: Double?
    var toolResultTextSimilarity: Double?
}

struct QualityTurnResult {
    let valid: Bool
    let exactNames: Bool
    let exactCalls: Bool
    let madeCall: Bool
    let textSimilarity: Double?
    let toolResultTextSimilarity: Double?

    static func score(expected: Turn, reply: Reply?, tools: [ToolSpec], final: Bool,
                      followsToolResult: Bool = false, rejectedCall: Bool = false) -> Self {
        let calls = reply?.calls ?? []
        let text = reply?.text ?? ""
        let valid = !rejectedCall && (!calls.isEmpty || !text.clean.isEmpty) &&
            (try? checkCalls(calls, tools: tools)) != nil
        let exactNames = !calls.isEmpty && expected.calls.map(\.name).sorted() == calls.map(\.name).sorted()
        let actualSignature = valid && (calls.isEmpty || exactNames) ? signatures(calls) : nil
        let exactCalls = actualSignature != nil && actualSignature == signatures(expected.calls)
        let similarity: Double?
        if final, expected.calls.isEmpty, !expected.text.clean.isEmpty {
            similarity = valid && calls.isEmpty ? lexicalSimilarity(expected.text, text) : 0
        } else {
            similarity = nil
        }
        let resultSimilarity = followsToolResult && !expected.text.clean.isEmpty
            ? (exactCalls ? lexicalSimilarity(expected.text, text) : 0)
            : nil
        return Self(valid: valid, exactNames: exactNames, exactCalls: exactCalls,
                    madeCall: rejectedCall || !calls.isEmpty, textSimilarity: similarity,
                    toolResultTextSimilarity: resultSimilarity)
    }

    static func checkCalls(_ calls: [ToolCall], tools: [ToolSpec]) throws {
        guard calls.count <= LocalOutput.maximumCalls else { throw LocalEngineError.invalidToolCall }
        guard calls.filter({ $0.name == SkillCatalogSpecs.creation.name }).count <= 1 else {
            throw SuperGemError("В одном ответе можно подготовить один черновик навыка.")
        }
        for call in calls {
            guard let tool = tools.first(where: { $0.name == call.name }) else {
                throw LocalEngineError.unavailableTool(call.name, tools: tools)
            }
            guard call.arguments.keys.allSatisfy(StudioJSON.validName) else {
                throw SuperGemError("Проверьте имена аргументов функции \(call.name).")
            }
            try SkillSchema.validate(call.arguments, against: tool.schema, path: call.name)
            for key in tool.schema["required"] as? [String] ?? [] {
                if let value = call.arguments[key] as? String, value.clean.isEmpty {
                    throw SuperGemError("Заполните поле «\(key)» у функции \(call.name).")
                }
            }
        }
        guard let counts = signatures(calls), counts.values.allSatisfy({ $0 == 1 }) else {
            throw SuperGemError("В одном ответе есть повторный вызов функции с теми же аргументами.")
        }
    }

    private struct Signature: Hashable {
        let name: String
        let arguments: String
    }

    // JSON distinguishes booleans, numbers, strings and null. Sorting object
    // keys keeps equivalent arguments equal and the counts keep repeated calls.
    private static func signatures(_ calls: [ToolCall]) -> [Signature: Int]? {
        var counts: [Signature: Int] = [:]
        for call in calls {
            guard let encoded = try? StudioJSON.encode(call.arguments) else { return nil }
            counts[Signature(name: call.name, arguments: encoded), default: 0] += 1
        }
        return counts
    }

    // Token overlap (F1) is only a lexical proxy for final-response quality.
    private static func lexicalSimilarity(_ expected: String, _ actual: String) -> Double {
        func words(_ text: String) -> [Substring] {
            text.precomposedStringWithCompatibilityMapping.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        let reference = words(expected)
        let response = words(actual)
        guard !reference.isEmpty || !response.isEmpty else { return expected.clean == actual.clean ? 1 : 0 }
        var counts: [Substring: Int] = [:]
        for token in reference { counts[token, default: 0] += 1 }
        var overlap = 0
        for token in response where counts[token, default: 0] > 0 {
            overlap += 1
            counts[token, default: 0] -= 1
        }
        return 2 * Double(overlap) / Double(reference.count + response.count)
    }
}
