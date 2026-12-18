import Foundation

enum StudioInference {
    static func compare(url: URL, trial: Trial, send: @escaping StudioSink) async throws {
        guard trial.messages.last?.role == .user || trial.messages.last?.role == .tool else {
            throw SuperGemError("Задайте запрос для проверки.")
        }
        let engine = LocalEngine()
        let tools = try StudioRecord.blank(tools: trial.tools).checkedTools()
        let messages = try trial.messages.map { try $0.turn() }
        send(.progress("Проверка совместимости", 0))
        try await engine.prepareComparison(file: url, adapter: trial.adapter)
        for adapted in [false, true] {
            try Task.checkCancellation()
            await engine.resetConversation()
            send(.progress(adapted ? "С адаптером" : "Исходная модель", adapted ? 0.5 : 0))
            let adapter = adapted ? LocalAdapter(url: trial.adapter, scale: trial.scale) : nil
            let options = LocalOptions(contextLimit: 16_384, temperature: 0, maxOutputTokens: 1024,
                                       adapter: adapter, reviewToolCalls: true)
            let response: Reply
            do {
                response = try await engine.generate(file: url, family: .auto, messages: messages, tools: tools,
                                                     thinking: false, options: options) { send(.token($0)) }
            } catch let error as LocalEngineError {
                switch error {
                case .invalidToolCall, .invalidToolArguments, .emptyReply:
                    // An invalid base response is itself a useful comparison result.
                    send(.rejected(adapted, error.localizedDescription))
                    continue
                default: throw error
                }
            }
            do { try QualityTurnResult.checkCalls(response.calls, tools: tools) }
            catch {
                send(.rejected(adapted, error.localizedDescription))
            }
            var lines = response.text.isEmpty ? [String]() : [response.text]
            for call in response.calls {
                lines.append(try call.name + "\n" + StudioJSON.encode(call.arguments, pretty: true))
            }
            send(.comparison(adapted, lines.joined(separator: "\n\n")))
        }
        await engine.unload()
    }
}
