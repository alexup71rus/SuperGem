import Foundation

@MainActor enum PipelineTests {
    static func checkCompletionFormats() throws {
        let tool = ToolSpec(name: "lookup", summary: "Look up a value", schema: [
            "type": "object", "properties": ["key": ["type": "string"]], "required": ["key"]
        ])
        let user = Turn(role: "user", text: "Check A")
        let text = "Checking."
        let call = ToolCall(name: tool.name, arguments: ["key": "A"])
        let assistant = Turn(role: "assistant", text: text, calls: [call])
        let xml = "<tool_call>\n<function=lookup>\n<parameter=key>\nA\n</parameter>\n</function>\n</tool_call>"
        let gemma = #"<|tool_call>call:lookup{key:<|"|>A<|"|>}<tool_call|>"#
        let formats: [(family: ModelFamily, prefixEnd: String, toolTarget: String, textEnd: String)] = [
            (.lfm3, "<think></think>", text + xml + "<|im_end|>", "<|im_end|>"),
            (.qwen35, "<think>\n\n</think>\n\n", text + "\n\n" + xml + "<|im_end|>", "<|im_end|>"),
            (.gemma4, "<|turn>model\n", gemma + text + "<|tool_response>", "<turn|>")
        ]
        for format in formats {
            let prompt = LocalPrompt(family: format.family, thinking: false, lfmThinking: false)
            let prefix = try prompt.render(system: [], conversation: [user], tools: [tool])
            let target = try prompt.trainingCompletion(assistant)
            let textTarget = try prompt.trainingCompletion(Turn(role: "assistant", text: text))
            guard prefix.hasSuffix(format.prefixEnd), target == format.toolTarget, textTarget == text + format.textEnd else {
                throw SuperGemError("Wrong thinking-off training format for \(format.family.rawValue)")
            }
            if format.family == .gemma4 {
                let history = try prompt.render(system: [], conversation: [user, assistant], tools: [tool])
                guard history == prefix + target else { throw SuperGemError("Gemma 4 target differs from conversation format") }
            }
            if format.family == .lfm3 || format.family == .qwen35 {
                let value = "  ключ\n параметр  "
                let spaced = Turn(role: "assistant", text: "", calls: [ToolCall(name: tool.name, arguments: ["key": value])])
                let body = try prompt.trainingCompletion(spaced)
                var decoder = LocalOutput(prompt: prompt, tools: [tool])
                for byte in body.utf8 { try decoder.append([byte]) { _ in } }
                guard try decoder.finish(emit: { _ in }).calls.first?.arguments["key"] as? String == value else {
                    throw SuperGemError("XML tool argument lost whitespace")
                }
            }
            var output = LocalOutput(prompt: prompt, tools: [tool])
            for byte in target.utf8 { try output.append([byte]) { _ in } }
            let reply = try output.finish { _ in }
            guard output.stopped, reply.text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
                  reply.calls.count == 1, reply.calls.first?.name == tool.name,
                  reply.calls.first?.arguments["key"] as? String == "A" else {
                throw SuperGemError("Wrong parsed training completion for \(format.family.rawValue)")
            }
        }
    }

    private static func runJob(_ job: StudioJob) async throws -> [StudioEvent] {
        let connection = WorkerConnection()
        return try await withCheckedThrowingContinuation { pending in
            var events = [StudioEvent]()
            do {
                try connection.start(job) { event in
                    switch event {
                    case .failed(let reason): pending.resume(throwing: SuperGemError(reason))
                    case .done: pending.resume(returning: events)
                    case .progress(let message, _): print(message)
                    case .token: break
                    default: events.append(event)
                    }
                }
            } catch { pending.resume(throwing: error) }
        }
    }

    static func run(_ base: URL, export: URL? = nil) async throws {
        try checkCompletionFormats()
        let probe = UUID().uuidString
        let obj = ["prompt": probe, "completion": UUID().uuidString]
        let sourceText = try StudioJSON.encode(obj)
        guard var row = WireFormat.parse(sourceText).first, row.suitable else { throw SuperGemError("Invalid input row") }
        // Exercise the same edit/serialize/load path with opaque local test tokens.
        row.messages[0].text = UUID().uuidString
        let bytes = try WireFormat.jsonl([row])
        let source = WireFormat.parse(String(decoding: bytes, as: UTF8.self))
        guard source.count == 1, source.first?.title == row.title else { throw SuperGemError("Lost edits") }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        defer { try? FileManager.default.removeItem(at: path) }
        let validation = StudioRecord(messages: [.init(role: .user, text: UUID().uuidString),
                                                 .init(role: .assistant, text: UUID().uuidString)])
        let job = TrainingJob(settings: .init(epochs: 2), records: source, target: path, name: "test", validation: [validation])
        let finished = try await runJob(.train(base, job))
        guard case let .trained(s)? = finished.last, s.steps > 0,
              let selected = s.selectedEpoch, let scores = s.validationPerEpoch, scores.count == 2,
              s.validationBefore?.isFinite == true, scores.indices.contains(selected - 1),
              scores[selected - 1] == scores.min() else { throw SuperGemError("Missing or incorrect epoch selection") }
        let query = Trial(messages: [.init(role: .user, text: probe)], tools: [], adapter: path, scale: 1)
        let answers = try await runJob(.compare(base, query))
        guard case .comparison(false, _)? = answers.first, case .comparison(true, _)? = answers.last else {
            throw SuperGemError("Comparison failed")
        }
        let holdout = StudioRecord(messages: [.init(role: .user, text: probe), .init(role: .assistant, text: UUID().uuidString)])
        let reports = try await runJob(.evaluate(model: base, adapter: path, records: [holdout]))
        guard case let .evaluated(report)? = reports.last, report.records == 1, report.textTurns == 1,
              report.toolScenarios == 0, report.noCallTurns == 1,
              [report.before, report.after].allSatisfy({ $0.validTurns + $0.invalidTurns == 1 && $0.textSimilarity != nil }) else {
            throw SuperGemError("Missing before/after quality report")
        }
        if let export { try FileManager.default.copyItem(at: path, to: export) }
        print("PASS import -> edit -> JSONL -> training -> compare -> evaluate", s.tokens, s.steps, s.before, s.after)
    }
}
