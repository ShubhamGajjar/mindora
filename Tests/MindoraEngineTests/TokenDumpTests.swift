import Foundation
import MindoraCore
import Testing
@testable import MindoraEngine

/// Diagnostics, not a check: `MINDORA_TOKEN_DUMP=/path/to/model.gguf swift test --filter TokenDumpTests`
/// prints, for a few chat-box prefixes, the exact prompt tokens (BOS counted), the reply with
/// autocomplete's own stop rules and gate, and the top 5 candidates at each greedy step.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MINDORA_TOKEN_DUMP"] != nil, "set MINDORA_TOKEN_DUMP to a GGUF file"))
struct TokenDumpTests {
    @Test func dump() throws {
        let path = ProcessInfo.processInfo.environment["MINDORA_TOKEN_DUMP"]!
        let model = try LlamaModel.load(CompletionModelLoad(path: path))
        let bos = model.addsBOS ? model.tokenize("").first : nil
        func show(_ token: Int32) -> String { String(decoding: model.piece(token), as: UTF8.self).debugDescription }
        let prompts = [
            "Can you help me write a",
            "Can you help me write a l",
            "What is the difference between a list and a tup",
            "Explain how transformers work in simple ",
            "hey can you summarize this article for me and make it ",
        ]
        print("addsBOS \(model.addsBOS), BOS id \(bos.map(String.init) ?? "none"), chat format \(String(describing: model.chatFormat)); sampler: greedy (argmax), no temperature, no top-k/p")
        for (index, text) in prompts.enumerated() {
            let sessions = CompletionSessions(model: model, maxSessions: 2)
            var request = CompletionRequest(requestID: UInt64(index + 1), sessionID: "s", textBeforeCaret: text, maxTokens: CompletionLength.medium.maxTokens)
            request.stop = CompletionLength.medium.stopRules
            let reply = try sessions.complete(request, isCancelled: { false })
            let cached = sessions.cachedTokens("s") ?? []
            let prompt = Array(cached.prefix(reply.timings.promptTokens))
            print("\n== \(text.debugDescription)")
            print("   prompt sent (\(prompt.count) tokens, BOS ×\(prompt.filter { $0 == bos }.count)): \(prompt.map(String.init).joined(separator: " "))")
            print("   pieces: \(prompt.map(show).joined(separator: " "))")
            let p = reply.timings.firstProbability.map { String(format: "%.3f", $0) } ?? "-"
            print("   reply: \(reply.text.debugDescription) [\(reply.stopReason.rawValue), first p \(p)]")
            // The greedy steps from the same prompt, unconstrained (no healing), top 5 each.
            let context = try model.makeContext() as! LlamaContext
            try context.decode(prompt[...], at: 0)
            var position = prompt.count
            for step in 0..<5 {
                let top = context.topTokens(5)
                print("   step \(step): " + top.map { "\(show($0.token)) \(String(format: "%.2f", $0.probability))" }.joined(separator: " | "))
                guard let next = top.first?.token, !model.isEndOfGeneration(next) else { break }
                try context.decode([next][...], at: position)
                position += 1
            }
        }
    }
}
