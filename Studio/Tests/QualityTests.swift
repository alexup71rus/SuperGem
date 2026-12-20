import Foundation

enum QualityTests {
    static func run() throws {
        try split()
        try score()
        try reportCompatibility()
        try replayCompletions()
    }

    // Round-trip the target suffix through the same parser that receives
    // generated tokens on iOS. This requires neither weights nor inference.
    private static func replayCompletions() throws {
        let spec = ToolSpec(name: "fn", summary: "", schema: [
            "type": "object", "properties": ["x": ["type": "integer"]], "required": ["x"]
        ])
        let calls = [ToolCall(name: spec.name, arguments: ["x": 1]), ToolCall(name: spec.name, arguments: ["x": 2])]
        let request = Turn(role: "assistant", text: "", calls: calls)
        let answer = Turn(role: "assistant", text: "123")
        for family in ModelFamily.allCases where family.supportsStudioAdapter {
            let prompt = LocalPrompt(family: family, thinking: false, lfmThinking: false)
            for target in [request, answer] {
                let completion = try prompt.trainingCompletion(target)
                var parser = LocalOutput(prompt: prompt, tools: [spec])
                for byte in completion.utf8 { try parser.append([byte]) { _ in } }
                let reply = try parser.finish { _ in }
                let score = QualityTurnResult.score(expected: target, reply: reply, tools: [spec], final: true)
                // LFM3 separates parallel XML calls with a blank line.
                let textMatches = target.calls.isEmpty ? reply.text == target.text : reply.text.clean.isEmpty
                guard score.exactCalls, textMatches else {
                    throw SuperGemError("Training and inference dialects disagree for \(family.rawValue)")
                }
            }
        }
        print("PASS tool calls and answers in all six local chat formats.")
    }

    private static func split() throws {
        func row(_ prompts: String...) -> StudioRecord {
            StudioRecord(messages: prompts.flatMap {
                [.init(role: .user, text: $0), .init(role: .assistant, text: "9")]
            })
        }
        let a = row("X01", "X02")
        let b = row("  x01\n")
        let c = row("x02", "x03")
        let d = row("x03")
        let independent = (4...9).map { row("x0\($0)") }
        var excluded = row("x04", "x05")
        excluded.included = false
        let rows = [a, b, c, d] + independent + [excluded]
        let result = QualitySplit.partition(rows, percent: 40)
        let testIDs = Set(result.test.map(\.id))
        let connected = Set([a.id, b.id, c.id, d.id])
        guard testIDs.isDisjoint(with: connected) || connected.isSubset(of: testIDs) else {
            throw SuperGemError("Quality split leaked connected prompts")
        }
        let reordered = QualitySplit.partition(Array(rows.reversed()), percent: 40)
        let disabled = QualitySplit.partition(rows, percent: 0)
        let singleGroup = QualitySplit.partition([a, b, c, d], percent: 50)
        let allPercent = QualitySplit.partition(rows, percent: 100)
        guard testIDs == Set(reordered.test.map(\.id)), result.test.count == 4, result.train.count == 6,
              disabled.test.isEmpty, disabled.train == rows.filter(\.suitable),
              singleGroup.test.isEmpty, singleGroup.train.count == 4,
              !allPercent.train.isEmpty, !allPercent.test.isEmpty else {
            throw SuperGemError("Quality split size, eligibility or determinism")
        }
        let variants = [row("Где ёлка?"), row("Где елка.")]
        let current = QualitySplit.partition(variants, percent: 50)
        let legacy = QualitySplit.partition(variants, percent: 50, includeEquivalentPrompts: false)
        guard current.train == variants, current.test.isEmpty,
              legacy.train.count == 1, legacy.test.count == 1 else {
            throw SuperGemError("Legacy split must keep its original grouping")
        }
    }

    private static func score() throws {
        let name = "x_01"
        let spec = ToolSpec(name: name, summary: "1", schema: [
            "type": "object",
            "properties": ["x": ["type": "integer"], "y": ["type": "integer"]],
            "required": ["x"],
            "additionalProperties": false
        ])
        let calls = [ToolCall(name: name, arguments: ["x": 1, "y": 2]), ToolCall(name: name, arguments: ["x": 2])]
        let expected = Turn(role: "assistant", text: "", calls: calls)
        func evaluate(_ response: [ToolCall]) -> QualityTurnResult {
            QualityTurnResult.score(expected: expected, reply: Reply(text: "", calls: response), tools: [spec], final: true)
        }
        let exact = evaluate([calls[1], ToolCall(name: name, arguments: ["y": 2, "x": 1])])
        let different = evaluate([calls[1], calls[1]])
        let wrongType = evaluate([calls[1], ToolCall(name: name, arguments: ["x": true, "y": 2])])
        let prompt = LocalPrompt(family: .lfm, thinking: false, lfmThinking: false)
        var parser = LocalOutput(prompt: prompt, tools: [spec])
        parser.reviewToolCalls = true
        let raw = "<|tool_call_start|>[\(name)(x=1,y=2,extra=3),\(name)(x=2)]<|tool_call_end|>"
        try parser.append(Array(raw.utf8)) { _ in }
        let parsed = try parser.finish { _ in }
        let extra = QualityTurnResult.score(expected: expected, reply: parsed, tools: [spec], final: true)
        let open = ToolSpec(name: name, summary: "1", schema: ["type": "object"])
        let mismatched = QualityTurnResult.score(expected: expected,
                                                  reply: Reply(text: "", calls: [calls[1], ToolCall(name: name, arguments: ["x": true, "y": 2])]),
                                                  tools: [open], final: true)
        guard exact.valid, exact.exactNames, exact.exactCalls, exact.textSimilarity == nil,
              !different.valid, different.exactNames, !different.exactCalls,
              !wrongType.valid, wrongType.exactNames, !wrongType.exactCalls,
              parsed.calls.first?.arguments["extra"] as? Int == 3, !extra.valid, extra.exactNames, !extra.exactCalls,
              mismatched.valid, mismatched.exactNames, !mismatched.exactCalls else {
            throw SuperGemError("Quality scoring ignores argument types, duplicate counts or comparison keys")
        }

        let text = Turn(role: "assistant", text: "1 1 2")
        let missing = QualityTurnResult.score(expected: text, reply: nil, tools: [], final: true)
        let rejected = QualityTurnResult.score(expected: text, reply: nil, tools: [], final: true, rejectedCall: true)
        let falseCall = QualityTurnResult.score(expected: text, reply: Reply(text: text.text, calls: calls),
                                                tools: [spec], final: true)
        let close = QualityTurnResult.score(expected: text, reply: Reply(text: "1, 2! 3"), tools: [], final: true)
        let intermediate = QualityTurnResult.score(expected: text, reply: Reply(text: "4"), tools: [], final: false)
        let afterResult = QualityTurnResult.score(expected: text, reply: Reply(text: "1, 2! 3"), tools: [],
                                                  final: false, followsToolResult: true)
        let afterResultWithWrongCall = QualityTurnResult.score(expected: text, reply: Reply(text: text.text, calls: calls),
                                                               tools: [spec], final: false, followsToolResult: true)
        let textAndCall = Turn(role: "assistant", text: text.text, calls: calls)
        let afterResultWithExpectedCall = QualityTurnResult.score(expected: textAndCall, reply: Reply(text: text.text, calls: calls),
                                                                   tools: [spec], final: false, followsToolResult: true)
        let callOnlyAfterResult = QualityTurnResult.score(expected: expected, reply: Reply(text: "", calls: calls),
                                                           tools: [spec], final: false, followsToolResult: true)
        guard !missing.valid, !missing.exactCalls, !missing.madeCall, missing.textSimilarity == 0,
              !rejected.valid, rejected.madeCall, rejected.textSimilarity == 0,
              falseCall.madeCall, !falseCall.exactCalls, falseCall.textSimilarity == 0,
              close.valid, close.exactCalls, close.textSimilarity == 2.0 / 3.0,
              intermediate.textSimilarity == nil, intermediate.toolResultTextSimilarity == nil,
              afterResult.textSimilarity == nil, afterResult.toolResultTextSimilarity == 2.0 / 3.0,
              afterResultWithWrongCall.toolResultTextSimilarity == 0, afterResultWithExpectedCall.toolResultTextSimilarity == 1,
              callOnlyAfterResult.toolResultTextSimilarity == nil else {
            throw SuperGemError("Quality scoring misses invalid replies, false calls or the text proxy")
        }
    }

    private static func reportCompatibility() throws {
        let metrics = QualityMetrics(textSimilarity: 0.5)
        let legacy = QualityReport(records: 1, assistantTurns: 1, toolTurns: 0, noCallTurns: 1,
                                   toolScenarios: 0, textTurns: 1, before: metrics, after: metrics)
        let currentMetrics = QualityMetrics(textSimilarity: 0.5, toolResultTextSimilarity: 0.75)
        let yes = QualityTurnResult(valid: true, exactNames: true, exactCalls: false, madeCall: true,
                                    textSimilarity: nil, toolResultTextSimilarity: nil)
        let plain = QualityTurnResult(valid: true, exactNames: false, exactCalls: false, madeCall: false,
                                      textSimilarity: nil, toolResultTextSimilarity: nil)
        let empty = QualityTurnResult(valid: false, exactNames: false, exactCalls: false, madeCall: false,
                                      textSimilarity: nil, toolResultTextSimilarity: nil)
        var pairs = DecisionComparison()
        pairs.record(yes, plain, needsTool: true, followUp: false, changedMenu: false)
        pairs.record(plain, yes, needsTool: true, followUp: true, changedMenu: true)
        pairs.record(plain, yes, needsTool: false, followUp: true, changedMenu: false)
        pairs.record(yes, plain, needsTool: false, followUp: false, changedMenu: true)
        pairs.record(yes, empty, needsTool: false, followUp: false, changedMenu: true)
        guard pairs.gained == 1, pairs.lost == 1, pairs.avoided == 1, pairs.introduced == 1,
              pairs.followUps == .init(count: 2, before: 1, after: 1),
              pairs.menuChanges == .init(count: 3, before: 0, after: 2) else {
            throw SuperGemError("Aggregate totals hid a regression in paired decisions")
        }
        let current = QualityReport(records: 1, assistantTurns: 3, toolTurns: 1, noCallTurns: 2,
                                    toolScenarios: 1, textTurns: 1, toolResultTextTurns: 2,
                                    before: currentMetrics, after: currentMetrics, decisions: pairs)
        for report in [legacy, current] {
            let data = try JSONEncoder().encode(report)
            let decoded = try JSONDecoder().decode(QualityReport.self, from: data)
            guard decoded == report else { throw SuperGemError("Quality report did not preserve optional post-tool metrics") }
        }
    }
}
