import Foundation

enum QualityEvaluator {
    static func evaluate(model: URL, adapter: URL, records: [StudioRecord], send: @escaping StudioSink) async throws -> QualityReport {
        guard !records.isEmpty else { throw SuperGemError("Нет отложенных сценариев для оценки качества.") }
        var assistantTurns = 0
        var toolTurns = 0
        var toolScenarios = 0
        var textTurns = 0
        var toolResultTextTurns = 0
        for (index, row) in records.enumerated() {
            try Task.checkCancellation()
            guard row.suitable, (try? row.check()) != nil else {
                throw SuperGemError("Проверьте структуру отложенного сценария \(index + 1).")
            }
            let targets = row.targets
            guard !targets.isEmpty else { throw SuperGemError("В сценарии \(index + 1) нет самостоятельных ответов модели.") }
            assistantTurns += targets.count
            let calls = targets.count { !row.messages[$0].calls.isEmpty }
            toolTurns += calls
            if calls > 0 { toolScenarios += 1 }
            if targets.last == row.messages.count - 1, row.messages.last?.calls.isEmpty == true { textTurns += 1 }
            toolResultTextTurns += targets.count {
                $0 > 0 && row.messages[$0 - 1].role == .tool && !row.messages[$0].text.clean.isEmpty
            }
        }

        let engine = LocalEngine()
        send(.progress("Оценка качества · проверка совместимости", 0))
        do {
            try await engine.prepareComparison(file: model, adapter: adapter)
            let before = try await pass(engine: engine, model: model, adapter: nil, records: records,
                                        turnCount: assistantTurns, textCount: textTurns,
                                        toolResultTextCount: toolResultTextTurns, send: send)
            let after = try await pass(engine: engine, model: model, adapter: LocalAdapter(url: adapter, scale: 1),
                                       records: records, turnCount: assistantTurns, textCount: textTurns,
                                       toolResultTextCount: toolResultTextTurns, send: send, baseline: before.steps)
            await engine.unload()
            return QualityReport(records: records.count, assistantTurns: assistantTurns, toolTurns: toolTurns,
                                 noCallTurns: assistantTurns - toolTurns, toolScenarios: toolScenarios,
                                 textTurns: textTurns, toolResultTextTurns: toolResultTextTurns,
                                 before: before.metrics, after: after.metrics, decisions: after.comparison)
        } catch {
            await engine.unload()
            throw error
        }
    }

    private static func pass(
        engine: LocalEngine, model: URL, adapter: LocalAdapter?, records: [StudioRecord], turnCount: Int, textCount: Int,
        toolResultTextCount: Int, send: StudioSink, baseline: [QualityTurnResult]? = nil
    ) async throws -> (metrics: QualityMetrics, steps: [QualityTurnResult], comparison: DecisionComparison) {
        var steps = [QualityTurnResult]()
        var comparison = DecisionComparison()
        if let baseline, baseline.count != turnCount { throw LocalEngineError.generation }
        var options = LocalOptions(contextLimit: 16_384, temperature: 0, maxOutputTokens: 1024,
                                   adapter: adapter, reviewToolCalls: true)
        let phase = adapter == nil ? "Исходная модель" : "С адаптером"
        let offset = adapter == nil ? 0 : turnCount
        var seen = 0
        var textTotal = 0.0
        var toolResultTextTotal = 0.0
        var metrics = QualityMetrics()
        for (rowIndex, row) in records.enumerated() {
            try Task.checkCancellation()
            // Separate scenarios and model variants while keeping weights loaded.
            await engine.resetConversation()
            let turns = try row.inferenceOrder.map { try $0.turn() }
            let tools = try row.checkedTools()
            let targets = row.targets
            var precedingMenu: Set<String>?
            var scenarioExact = targets.contains { !turns[$0].calls.isEmpty }
            for index in targets {
                options.contextLimit = row.messages[index].generation?.contextLimit ?? 16_384
                let expected = turns[index]
                let visible = row.visibleTools(before: index, from: tools)
                let prompt = try row.promptMessages(before: index, visible: visible).map { try $0.turn() }
                send(.progress("Оценка качества · \(phase) · \(seen + 1) из \(turnCount)",
                               Double(offset + seen) / (2 * Double(turnCount))))
                let reply: Reply?
                var rejectedCall = false
                do {
                    reply = try await engine.generate(file: model, family: .auto,
                                                      messages: prompt, tools: visible,
                                                      thinking: false, options: options) { _ in }
                } catch LocalEngineError.invalidToolCall {
                    reply = nil
                    rejectedCall = true
                } catch LocalEngineError.invalidToolArguments {
                    reply = nil
                    rejectedCall = true
                } catch LocalEngineError.emptyReply {
                    reply = nil
                } catch LocalEngineError.promptTooLong {
                    throw SuperGemError("Отложенный сценарий \(rowIndex + 1), сообщение \(index + 1), не помещается в контекст модели.")
                }
                let result = QualityTurnResult.score(expected: expected, reply: reply, tools: visible,
                                                     final: index == turns.count - 1,
                                                     followsToolResult: index > 0 && turns[index - 1].role == "tool",
                                                     rejectedCall: rejectedCall)
                if let baseline {
                    let currentMenu = Set(visible.map(\.name))
                    comparison.record(baseline[seen], result, needsTool: !expected.calls.isEmpty,
                                      followUp: prompt.count(where: { $0.role == "user" }) > 1,
                                      changedMenu: precedingMenu.map { $0 != currentMenu } ?? false)
                    precedingMenu = currentMenu
                } else {
                    steps.append(result)
                }
                if result.valid { metrics.validTurns += 1 }
                else { metrics.invalidTurns += 1 }
                if expected.calls.isEmpty {
                    if result.madeCall { metrics.falseCallTurns += 1 }
                } else {
                    if result.exactNames { metrics.exactToolNameTurns += 1 }
                    if result.exactCalls { metrics.exactToolTurns += 1 }
                }
                scenarioExact = scenarioExact && result.exactCalls
                textTotal += result.textSimilarity ?? 0
                toolResultTextTotal += result.toolResultTextSimilarity ?? 0
                seen += 1
            }
            if scenarioExact { metrics.exactToolScenarios += 1 }
        }
        metrics.textSimilarity = textCount == 0 ? nil : textTotal / Double(textCount)
        metrics.toolResultTextSimilarity = toolResultTextCount == 0 ? nil : toolResultTextTotal / Double(toolResultTextCount)
        send(.progress("Оценка качества · \(phase)", Double(offset + seen) / (2 * Double(turnCount))))
        return (metrics, steps, comparison)
    }
}
