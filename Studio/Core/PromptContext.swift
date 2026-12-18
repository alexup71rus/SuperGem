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
        var prefix = Array(ordered[..<index])
        guard phone != nil || ordered[index].guidance != nil else { return prefix }
        if prefix.first?.role != .system {
            let rule = ordered[index].guidance ?? ChatGuidance(atLimit: reachedLimit(before: index))
            prefix.insert(StudioMessage(role: .system, text: rule.instruction(tools: visible)), at: 0)
        }

        // Match ContextMemory.historicalTurns. When the menu is empty only
        // the current request keeps tool evidence. Past discovery results
        // are temporary and do not belong in the next request.
        guard let latest = prefix.lastIndex(where: { $0.role == .user }), latest > 1 else { return prefix }
        var previous = [StudioMessage]()
        var retained = Set<String>()
        for var message in prefix[..<latest] {
            if !message.calls.isEmpty {
                guard !visible.isEmpty else { continue }
                message.calls.removeAll {
                    $0.name == ToolSpec.loaderName || $0.name == SkillCatalogSpecs.listing.name ||
                        $0.name == ToolSpec.activationName
                }
                guard !message.calls.isEmpty else { continue }
                retained.formUnion(message.calls.map(\.id))
                message.text = ""
            } else if message.role == .tool, !retained.contains(message.resultFor ?? "") {
                continue
            }
            previous.append(message)
        }
        return previous + prefix[latest...]
    }
}
