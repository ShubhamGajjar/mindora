import Foundation

/// Mindora's agent (M4.1): one runner for the app's session (so "for this session" approvals and
/// undo last until quit), the router as its model, your policy from settings, and the broker every
/// surface answers through.
public actor AgentService {
    public nonisolated let broker: ApprovalBroker
    /// The agents (M4.5): your notes in `Mindora/Agents/`, over the built-in ones.
    public nonisolated let profiles: AgentProfiles
    /// The read-only tools AI apps may use over MCP (M4.6a), while `agent.allowFromScripts` is on.
    public nonisolated let shared: [MCPTool]
    private let runner: AgentRunner
    private let config: ConfigStore
    private let store: Store
    private let router: ModelRouter

    /// `extraTools`: the platform's (M4.2's Mac tools), beside the vault, daily-note, question and
    /// meeting tools.
    public init(
        router: ModelRouter, store: Store, config: ConfigStore, writer: VaultWriter, meetings: MeetingTools? = nil, extraTools: [AgentTool] = [],
        memory: AgentMemory? = nil, skills: Skills? = nil, liveTools: @escaping @Sendable () async -> [AgentTool] = { [] },
        broker: ApprovalBroker = ApprovalBroker()
    ) {
        self.broker = broker
        self.config = config
        self.store = store
        self.router = router
        // Approvals and Always Allow, counted for Today › Statistics (B4); never what was asked.
        Task {
            await broker.observeAnswers { answer in
                Task {
                    try? await store.countStat(StatName.assistantApprovals)
                    if answer == .always { try? await store.countStat(StatName.assistantAlwaysAllow) }
                }
            }
        }
        let settings: AgentToolbox.Settings = {
            let now = await config.config
            return (Vault(now.vault), now.agent, now.meetings.allowCloud)
        }
        let toolbox = AgentToolbox(settings: settings, writer: writer, meetings: meetings)
        let audit = AgentAuditLog(store: store, writer: writer) {
            let now = await config.config
            return (Vault(now.vault), now.agent.logToDailyNote)
        }
        let profiles = AgentProfiles(vault: { Vault(await config.config.vault) }, writer: writer)
        self.profiles = profiles
        // The delegation tools reach the runner made just below.
        let box = RunnerBox()
        let delegation = DelegationTools(
            profiles: profiles,
            setup: { profile in await Self.setup(profile, router: router, config: config) },
            nested: { task, runID, setup, depth, emit in
                guard let runner = box.runner else { return (false, "the agent isn't ready", false, false, 0) }
                return await runner.runNested(task, runID: runID, setup: setup, depth: depth, emit: emit)
            },
            ask: { question, model, localOnly in try await Self.consult(question, model: model, localOnly: localOnly, router: router, config: config) })
        let fixed = toolbox.tools() + extraTools
        shared = Self.mcpTools(fixed, broker: broker)
        runner = AgentRunner(
            model: Self.model(router: router, config: config, choice: nil), tools: fixed + delegation.tools(), broker: broker,
            audit: audit,
            background: { tools in
                // Your profile, and the skills it can follow (when it can read them).
                let parts = [await memory?.background(), tools.contains("skill_read") ? await skills?.background() : nil].compactMap { $0 }
                return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
            }, liveTools: liveTools,
            remembered: { Set(await config.config.agent.alwaysAllow) },
            remember: { tool in
                // "Always Allow": kept in config.json, so it holds after a restart (A1).
                try? await config.update { config in
                    if !config.agent.alwaysAllow.contains(tool) { config.agent.alwaysAllow.append(tool) }
                }
            })
        box.runner = runner
    }

    /// The router as the agent's model: the chosen model (or `agent.model`, or the router's pick),
    /// local only once the run holds text that must stay on this Mac.
    static func model(router: ModelRouter, config: ConfigStore, choice: ModelChoice?) -> AgentModel {
        { messages, tools, localOnly in
            var chosen = choice
            if chosen == nil { chosen = await config.config.agent.model }
            let request = ChatRequest(
                messages: [], purpose: .chat, privacy: localOnly ? .local : .normal, maxTokens: 8_000, model: chosen)
            return try await router.completeWithTools(messages, tools: tools, request: request)
        }
    }

    /// Starts `task` with `agent` (or the agent its first word names, "@researcher …", or the
    /// conductor); its events stream until `.done` or `.failed`.
    /// - Parameters:
    ///   - untrusted: the task carries text that came from outside (an earlier answer in a chat, a
    ///     meeting's transcript): external and destructive calls ask first (A2 review).
    ///   - localOnly: the task carries what a local-only run found: it stays on this Mac.
    public func run(
        _ task: String, runID: String = UUID().uuidString, model: ModelChoice? = nil, agent: String? = nil, allowWrites: Bool = false,
        untrusted: Bool = false, localOnly: Bool = false
    ) async -> AsyncStream<AgentEvent> {
        await profiles.writeBuiltIns()
        var name = agent
        var text = task
        // "@researcher …": an agent's name up to the first space or line break. A name that isn't
        // an agent's ("@Priya asked…") is part of the task, for the conductor (review fix).
        if name == nil, task.hasPrefix("@"), let end = task.firstIndex(where: \.isWhitespace) {
            let candidate = String(task[task.index(after: task.startIndex)..<end])
            if await profiles.named(candidate) != nil {
                name = candidate
                text = String(task[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard let profile = await profiles.named(name ?? "conductor") ?? (name == nil ? AgentProfile.conductor : nil) else {
            let names = await profiles.all().map(\.name).joined(separator: ", ")
            return AsyncStream { continuation in
                continuation.yield(.failed("There's no agent called \(name ?? ""); there are: \(names)."))
                continuation.finish()
            }
        }
        var setup = await Self.setup(profile, router: router, config: config)
        if let model { setup.model = Self.model(router: router, config: config, choice: model) }
        if untrusted { setup.untrusted = true }
        if localOnly { setup.localOnly = true }
        // A scheduled run you allowed to make changes you can undo (M4.7): writes run without asking.
        if allowWrites, var policy = setup.policy, policy.rules[.write] != .deny {
            policy.rules[.write] = .auto
            setup.policy = policy
        }
        // Counted for Today › Statistics (B4): a run, never what it was asked.
        try? await store.countStat(StatName.assistantRuns)
        return await runner.run(text, runID: runID, setup: setup)
    }

    /// Runs `task` to its end: whether it finished, and its answer (or why not). For schedules.
    public func runToEnd(_ task: String, agent: String? = nil, allowWrites: Bool = false, model spec: String? = nil) async -> (ok: Bool, text: String) {
        var outcome = (false, "it ended without an answer")
        // "fast", "strong" or "provider/model" (the voice assistant's choice, M5.3); nil or one that
        // isn't there: the usual model.
        let model = await Self.resolve(spec, router: router, config: config)
        for await event in await run(task, model: model, agent: agent, allowWrites: allowWrites) {
            switch event {
            case .done(let text): outcome = (true, text)
            case .failed(let reason): outcome = (false, reason)
            default: break
            }
        }
        return outcome
    }

    /// Tools AI apps may call over MCP: reads of your knowledge, memory and vault only (never one
    /// that changes or sends anything), the vault as the agent may read it.
    static let sharedNames: Set<String> = ["knowledge_search", "memory_recall", "vault_search", "vault_read"]

    static func mcpTools(_ tools: [AgentTool], broker: ApprovalBroker) -> [MCPTool] {
        let readOnly = JSONValue.object(["readOnlyHint": .bool(true), "destructiveHint": .bool(false), "openWorldHint": .bool(false)])
        return tools.filter { sharedNames.contains($0.name) && $0.risk == .read && !$0.alwaysAsk }.map { tool in
            MCPTool(name: tool.name, description: tool.description, inputSchema: tool.parameters, annotations: readOnly) { arguments in
                do {
                    return try await tool.handler(.object(arguments), ToolContext(runID: "mcp", broker: broker)).text
                } catch let error as MCPToolError {
                    throw error
                } catch {
                    throw MCPToolError("\(error)")
                }
            }
        }
    }

    /// How a run with `profile` works: its tools and text, your policy with its rules, its model.
    static func setup(_ profile: AgentProfile, router: ModelRouter, config: ConfigStore) async -> AgentSetup {
        let policy = await config.config.agent.policy
        return profile.setup(model: profile.model.map { model(router: router, config: config, choice: $0) }, policy: policy, budget: AgentBudget())
    }

    /// One answer from a model, without tools (`consult`).
    static func consult(_ question: String, model: String?, localOnly: Bool, router: ModelRouter, config: ConfigStore) async throws -> String {
        let choice = await resolve(model, router: router, config: config)
        let request = ChatRequest(
            messages: [.system("Answer the question plainly and briefly. Say so when you aren't sure."), .user(String(question.prefix(30_000)))],
            privacy: localOnly ? .local : .normal, maxTokens: 4_000, model: choice)
        return try await router.complete(request).text
    }

    /// "provider/model" as is; "strong": the cloud fallback when the routing mode allows it; "fast":
    /// the smallest good local model installed; anything else: the usual choice.
    static func resolve(_ spec: String?, router: ModelRouter, config: ConfigStore) async -> ModelChoice? {
        guard let spec = spec?.trimmingCharacters(in: .whitespaces), !spec.isEmpty else { return nil }
        if spec.contains("/"), let choice = ModelChoice(spec) { return choice }
        let now = await config.config
        switch spec.lowercased() {
        case "strong":
            return now.models.routing == .localOnly ? nil : now.models.cloudFallback
        case "fast":
            // Small models that can call tools (gemma3 can't: review fix).
            let small = ["qwen3.5:4b", "gemma4:e4b", "llama3.2:3b", "qwen3.5:9b"]
            for provider in await router.status() where provider.kind == .local && provider.reachable {
                if let model = small.first(where: { wanted in provider.models.contains(wanted) }) { return ModelChoice(provider: provider.id, model: model) }
            }
            return nil
        default:
            return nil
        }
    }

    /// Every agent: yours from `Mindora/Agents`, then the built-in ones (the Assistant and Agents
    /// sections).
    public func agents() async -> [AgentProfile] {
        await profiles.writeBuiltIns()
        return await profiles.all()
    }

    @discardableResult
    public func stop(_ runID: String? = nil) async -> Bool { await runner.stop(runID) }

    /// Undoes the last run's reversible calls (or `runID`'s), newest first: what was undone.
    public func undo(runID: String? = nil) async -> [String] { await runner.undo(runID: runID) }

    public func recent(limit: Int = 50) async throws -> [StoredAgentAction] { try await store.recentAgentActions(limit: limit) }

    public var running: [String] { get async { await runner.running } }

    /// Runs whose changes can still be undone (D8: Agents › Activity).
    public var undoableRuns: Set<String> { get async { await runner.undoableRuns } }

    /// The path policy for file tools: your home, never your vault (read from settings each time).
    public static func paths(config: ConfigStore) -> @Sendable () async -> AgentPaths {
        {
            let vault = await config.config.vault
            return AgentPaths(blocked: Vault(vault).map { [$0.root] } ?? [])
        }
    }
}

/// The runner, for tools made before it.
final class RunnerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AgentRunner?
    var runner: AgentRunner? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
