import Foundation

/// A catalog hit alone does not count as reusing a conversation. Exercise the
/// actual GGUF KV/recurrent cache. No function is executed and no LoRA is loaded.
enum CacheTests {
    private final class Counts: @unchecked Sendable {
        private let lock = NSLock()
        private var prompt = 0
        private var processed: Int?
        func context(_ n: Int) { lock.withLock { prompt = n } }
        func progress(_ n: Int) { lock.withLock { processed = n } }
        var values: (Int, Int?) { lock.withLock { (prompt, processed) } }
    }

    static func run(_ model: URL) async throws {
        let engine = LocalEngine()
        let tools = [NativeSkillDefinition.weather.spec, NativeSkillDefinition.reminderList.spec,
                     NativeSkillDefinition.reminderAdd.spec, NativeSkillDefinition.reminderEdit.spec,
                     NativeSkillDefinition.exchangeRates.spec] + CoreToolSpecs.facts + [
                        CoreToolSpecs.webSearch(hasSearchProvider: true),
                        SkillCatalogSpecs.activation(names: ["Рецепты", "Игра"]), SkillCatalogSpecs.listing
                     ]
        do {
            for mode in ["clock", "plain", "tools"] {
                let menu = mode == "plain" ? [] : tools
                await engine.resetConversation()
                var messages = [Turn(role: "system", text: ChatGuidance().instruction(tools: menu))]
                var costs = [Int]()
                for i in 0..<5 {
                    let lead = i == 0 ? String(repeating: "Я люблю деревянные домики и осенние походы. В лесу тихо и спокойно.\n", count: 21) : ""
                    let prompt = lead + "Скажи только число. Сколько будет \(i) плюс пять?"
                    messages.append(Turn(role: "user", text: prompt,
                                         sentAt: Date(timeIntervalSince1970: Double(1_797_689_700 + 60 * i)), utcOffset: 10_800))
                    if mode == "tools", i == 2 {
                        let call = ToolCall(name: "weather", arguments: ["city": "Тула"])
                        messages += [Turn(role: "assistant", text: "", calls: [call]),
                                     Turn(role: "tool", text: "-2, снег", callID: call.id)]
                    }
                    let counts = Counts()
                    let options = LocalOptions(contextLimit: 4096, temperature: 0, maxOutputTokens: 16,
                                               onPrefill: { done, _ in counts.progress(done) },
                                               onContext: { counts.context($0.tokens) })
                    let response = try await engine.generate(file: model, family: .auto, messages: messages,
                                                             tools: menu, thinking: false, options: options, onText: { _ in })
                    let reused = await engine.reusedTokenCount
                    let (total, processed) = counts.values
                    let incoming = total - reused
                    guard incoming > 0, processed == (incoming > 256 ? incoming : nil),
                          i == 0 ? (reused == 0 && total > 512) : (incoming < 256 && reused * 4 >= total * 3) else {
                        throw SuperGemError("\(mode), turn \(i + 1): reused \(reused)/\(total), pending \(incoming)")
                    }
                    costs.append(incoming)
                    messages.append(Turn(role: "assistant", text: response.text, calls: response.calls))
                }
                print("PASS", mode, "tokens processed", costs)
            }
            guard await engine.weightLoadCount == 1 else { throw SuperGemError("Reloaded weights during conversation") }
        } catch {
            await engine.unload()
            throw error
        }
        await engine.unload()
    }
}
