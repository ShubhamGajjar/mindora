import Foundation

// M4.5: handing a task to another agent, and asking another model.

public struct DelegationTools: Sendable {
    /// Runs a task within the run (`AgentRunner.runNested`).
    public typealias Nested = @Sendable (
        _ task: String, _ runID: String, _ setup: AgentSetup, _ depth: Int, _ emit: @escaping @Sendable (AgentEvent) -> Void
    ) async -> (ok: Bool, text: String, untrusted: Bool, localOnly: Bool, tokens: Int)
    /// Asks a model a question without tools: "provider/model", "fast", "strong" or nil (the usual).
    public typealias Ask = @Sendable (_ question: String, _ model: String?, _ localOnly: Bool) async throws -> String

    let profiles: AgentProfiles
    let setup: @Sendable (AgentProfile) async -> AgentSetup
    let nested: Nested
    let ask: Ask

    public init(profiles: AgentProfiles, setup: @escaping @Sendable (AgentProfile) async -> AgentSetup, nested: @escaping Nested, ask: @escaping Ask) {
        self.profiles = profiles
        self.setup = setup
        self.nested = nested
        self.ask = ask
    }

    public func tools() -> [AgentTool] {
        let profiles = profiles
        let setup = setup
        let nested = nested
        let ask = ask
        return [
            AgentTool(
                name: "delegate",
                description: "Hands a self-contained task to a specialist agent and gives back its answer: researcher (finds and cites from notes, meetings and documents), scribe (writes notes), operator (Mac automation), coder (coding work via a coding agent), meeting-analyst (meetings, digests, follow-ups), or one of the person's own agents in Mindora/Agents. Give it everything it needs in the task.",
                parameters: .schema([
                    "agent": .property("string", "The agent's name"), "task": .property("string", "The whole task, with what it needs to know"),
                ], required: ["agent", "task"]),
                risk: .read
            ) { arguments, context in
                // One level: an agent a task was handed to can't hand it on again.
                guard context.depth == 0 else { throw AgentToolError("an agent working on a handed-on task can't hand it on again") }
                let name = try MacTools.string(arguments, "agent")
                guard let profile = await profiles.named(name), profile.name != "conductor" else {
                    let names = await profiles.all().map(\.name).filter { $0 != "conductor" }
                    throw AgentToolError("there's no agent called \(name); there are: \(names.joined(separator: ", "))")
                }
                var plan = await setup(profile)
                // What the run has carries into the task (review fixes): someone else's words, local
                // only, the model you chose (for an agent without one), and what's left of its limits.
                plan.localOnly = plan.localOnly || context.localOnly
                plan.untrusted = plan.untrusted || context.untrusted
                if profile.model == nil, let model = context.model { plan.model = model }
                if let left = context.budgetLeft {
                    let own = plan.budget ?? AgentBudget()
                    plan.budget = AgentBudget(steps: min(own.steps, max(left.steps * 2, 4)), seconds: min(own.seconds, left.seconds), tokens: min(own.tokens, left.tokens))
                }
                let result = await nested(try MacTools.string(arguments, "task"), context.runID, plan, context.depth + 1, context.emit)
                let text = result.ok ? "The \(profile.name) agent answered:\n\(result.text)" : "The \(profile.name) agent couldn't finish: \(result.text)"
                return ToolResult(text: text, untrusted: result.untrusted, localOnly: result.localOnly, tokens: result.tokens)
            },
            AgentTool(
                name: "consult",
                description: "Asks another model a question, without tools, for a second opinion or harder reasoning. model: \"strong\" (the most capable allowed), \"fast\" (a small local one) or \"provider/model\"; the usual model when left out.",
                parameters: .schema([
                    "question": .property("string", "The question, with the context it needs"), "model": .property("string", "strong, fast or provider/model (optional)"),
                ], required: ["question"]),
                risk: .read
            ) { arguments, context in
                let answer = try await ask(try MacTools.string(arguments, "question"), arguments["model"]?.stringValue, context.localOnly)
                return ToolResult(text: answer.isEmpty ? "(no answer)" : answer)
            },
        ]
    }
}
