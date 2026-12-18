import Foundation

@MainActor enum PipelineTests {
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
        let job = TrainingJob(settings: .init(epochs: 2), records: source, target: path, name: "test")
        let finished = try await runJob(.train(base, job))
        guard case let .trained(s)? = finished.last, s.steps > 0 else { throw SuperGemError("No training summary") }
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
