import Foundation

// M4.4: the agent's memory tools. Remembering a fact (or proposing it for your review), recalling
// what's known, and forgetting.

public struct MemoryTools: Sendable {
    let memory: AgentMemory
    let meetingsAllowCloud: @Sendable () async -> Bool

    public init(memory: AgentMemory, meetingsAllowCloud: @escaping @Sendable () async -> Bool) {
        self.memory = memory
        self.meetingsAllowCloud = meetingsAllowCloud
    }

    public func tools() -> [AgentTool] {
        let memory = memory
        let meetingsAllowCloud = meetingsAllowCloud
        return [
            AgentTool(
                name: "memory_remember",
                description: "Remembers one lasting fact about the person or their world (a preference, a person's role, a decision), as a note in their vault's Memory/Facts. Sensitive facts (health, money, addresses…), and any proposed while someone else's words are in this task, wait in Memory/Review.md for the person to approve. Say where it came from. Can be undone.",
                parameters: .schema([
                    "fact": .property("string", "One short statement, such as \"Priya prefers async updates to meetings\""),
                    "from": .property("string", "Where it came from: a note's [[link]], a meeting, or \"told me\""),
                    "confidence": .property("number", "How sure, 0 to 1 (default 0.7)"),
                    "sensitive": .property("boolean", "True for anything personal or private"),
                ], required: ["fact"]),
                risk: .write
            ) { arguments, context in
                let fact = try MacTools.string(arguments, "fact")
                let confidence = arguments["confidence"]?.numberValue.flatMap { $0.isFinite ? $0 : nil } ?? 0.7
                let saved = try await memory.remember(
                    fact, confidence: confidence, from: arguments["from"]?.stringValue, sensitive: arguments["sensitive"] == .bool(true),
                    untrusted: context.untrusted)
                switch saved {
                case .fact(let path):
                    return ToolResult(
                        text: "Remembered in \(path).", undo: { _ = try await memory.forget(path) }, undoSummary: "forget \"\(fact.prefix(60))\"")
                case .confirmed(let path):
                    return ToolResult(text: "Already known (\(path)); marked confirmed today.")
                case .queued(let line, let added):
                    // Undo only takes out a line this call added (review fix: it removed another run's).
                    guard added else { return ToolResult(text: "Already waiting for the person's OK in Memory/Review.md.") }
                    return ToolResult(
                        text: "Waiting for the person's OK in Memory/Review.md.", undo: { try await memory.unqueue(line) },
                        undoSummary: "take \"\(fact.prefix(60))\" out of the review queue")
                }
            },
            AgentTool(
                name: "memory_recall",
                description: "What's remembered: the person's facts (from Memory/Facts) matching the words given, or the newest ones without words.",
                parameters: .schema(["query": .property("string", "Words to match (optional)")]),
                risk: .read
            ) { arguments, _ in
                let words = (arguments["query"]?.stringValue ?? "").lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
                let facts = await memory.facts().filter { fact in
                    words.isEmpty || words.contains { fact.text.lowercased().contains($0) || (fact.from?.lowercased().contains($0) ?? false) }
                }.prefix(50)
                guard !facts.isEmpty else { return ToolResult(text: words.isEmpty ? "Nothing is remembered yet." : "Nothing remembered matches.") }
                let lines = facts.map { fact in
                    "- \(fact.text)" + (fact.from.map { " (from \($0))" } ?? "") + (fact.confirmed.map { " confirmed \($0)" } ?? "") + " [\(fact.path)]"
                }
                // Facts can come from meetings: they stay on this Mac while meetings do.
                return ToolResult(text: lines.joined(separator: "\n"), untrusted: true, localOnly: !(await meetingsAllowCloud()))
            },
            AgentTool(
                name: "memory_forget", description: "Forgets a remembered fact: its note (path from memory_recall) goes to the vault's .trash. Can be undone.",
                parameters: .schema(["path": .property("string", "The fact's path, from memory_recall")], required: ["path"]), risk: .write
            ) { arguments, _ in
                let moved = try await memory.forget(try MacTools.string(arguments, "path"))
                let undo: @Sendable () async throws -> Void = {
                    guard !FileManager.default.fileExists(atPath: moved.from.path) else { throw AgentToolError("a fact took its place") }
                    try FileManager.default.moveItem(at: moved.to, to: moved.from)
                }
                return ToolResult(text: "Forgotten (in the vault's .trash).", undo: undo, undoSummary: "bring the fact back")
            },
        ]
    }
}
