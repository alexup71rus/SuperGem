import Foundation

extension StudioRecord {
    // Older iPhone exports did not record the last round's empty tool menu.
    func reachedLimit(before index: Int) -> Bool {
        var rounds = 0, calls = 0
        for message in messages[..<index].reversed() {
            if message.role == .user { break }
            if !message.calls.isEmpty {
                rounds += 1
                calls += message.calls.count
            }
        }
        return rounds >= ToolSpec.maximumRounds || calls >= ToolSpec.maximumCallsPerRequest
    }

    /// The phone renders a separate system instruction for each generation.
    /// Keep it out of the editable chat and the next-token targets.
    func promptMessages(before index: Int, visible: [ToolSpec]) -> [StudioMessage] {
        let ordered = inferenceOrder
        let step = ordered[index].generation
        let prefix = Array(ordered[..<index])
        guard phone != nil || ordered[index].guidance != nil || step != nil else { return prefix }
        let rule = ordered[index].guidance ?? ChatGuidance(atLimit: reachedLimit(before: index))
        let instruction = rule.instruction(tools: visible, prefix: StudioToolCatalog.systemPrefix(step?.systemSkills))
        var result = [prefix.first?.role == .system ? prefix[0] : StudioMessage(role: .system, text: instruction)]
        let users = prefix.indices.filter { prefix[$0].role == .user }
        guard let latest = users.last else { return result }

        // The last request retains *all* evidence, even when the final menu
        // is empty. Previous exchanges have per-request discovery and budgets.
        let prior = users.dropLast()
        let count = min(prior.count, max(0, step?.historyCount ?? prior.count))
        for i in prior.indices.suffix(count) {
            let start = users[i], end = users[i + 1]
            let depth = prior.count - i
            let exchange = prefix[start..<end]
            var retained = [String: String]()
            var history = [StudioMessage]()
            for var message in exchange {
                if !message.calls.isEmpty {
                    guard !visible.isEmpty else { continue }
                    message.calls.removeAll { !ChatReplay.retains($0.name, live: depth == step?.liveCardDepth) }
                    guard !message.calls.isEmpty else { continue }
                    for call in message.calls { retained[call.id] = call.name }
                    message.text = ""
                } else if message.role == .tool, retained[message.resultFor ?? ""] == nil {
                    continue
                }
                history.append(message)
            }
            if retained.isEmpty, let last = history.indices.last, history[last].role == .assistant {
                let calls = exchange.flatMap(\.calls)
                let cards = exchange.compactMap { result -> String? in
                    guard let source = result.cardFallback,
                          let call = calls.first(where: { $0.id == result.resultFor }) else { return nil }
                    return source.text(call: call, result: result.text)
                }
                history[last].text = (cards + [history[last].text]).filter { !$0.isEmpty }.joined(separator: "\n")
            }
            // Match ContextMemory.historicalTurns. Without a retained tool or
            // a textual card fallback there is no exchange to replay.
            if let last = history.indices.last, history[last].role == .assistant,
               history[last].generation?.source == .automatic, history[last].text.isEmpty {
                guard !retained.isEmpty else { continue }
                history[last].text = "Карточка показана."
            }
            let budget = ChatReplay.resultBudget(count: history.count(where: { $0.role == .tool }),
                                                 brief: depth > (step?.briefBeforeDepth ?? Int.max))
            for var message in history {
                if message.role == .tool, let name = retained[message.resultFor ?? ""],
                   !ToolGroup.web.toolNames.contains(name), name != "kiwix_search" {
                    message.text = ChatReplay.excerpt(message.text, bytes: budget)
                }
                result.append(message)
            }
        }
        result += prefix[latest...]
        return result
    }
}
