import Foundation

/// `agent.run`'s params.
public struct AgentRunParams: Codable, Sendable {
    public var task: String
    /// "provider/model"; the router's pick (or `agent.model`) when left out.
    public var model: String?
    /// Which agent (M4.5): "researcher"…; the conductor when left out.
    public var agent: String?
}

/// One agent, for `agent.list` (M4.5): no instructions, which can be personal.
public struct AgentListItem: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    /// nil: every tool.
    public var tools: Int?
    public var model: String?
    public var localOnly: Bool
}

/// `agent.run`'s result, after its events.
public struct AgentRunResult: Codable, Sendable, Equatable {
    public var runID: String
    public var ok: Bool
    public var text: String
}

/// `agent.approve`'s params: `answer` is once, session or deny; `text` answers a question.
public struct AgentApproveParams: Codable, Sendable {
    public var id: String
    public var answer: String?
    public var text: String?
}

public struct AgentRunIDParams: Codable, Sendable {
    public var runID: String?
}

public struct AgentLogParams: Codable, Sendable {
    public var limit: Int?
}

extension AgentEvent {
    /// The event as an `agent.event` notification's params.
    public var json: [String: JSONValue] {
        switch self {
        case .text(let text): ["kind": .string("text"), "text": .string(text)]
        case .toolCall(let id, let tool, let arguments, let risk):
            ["kind": .string("toolCall"), "id": .string(id), "tool": .string(tool), "arguments": .string(arguments), "risk": .string(risk.rawValue)]
        case .approvalNeeded(let request):
            [
                "kind": .string("approval"), "id": .string(request.id), "type": .string(request.kind.rawValue), "tool": .string(request.tool),
                "arguments": .string(request.arguments), "risk": .string(request.risk.rawValue), "reason": .string(request.reason),
                "question": request.question.map(JSONValue.string) ?? .null,
            ]
        case .toolResult(let id, let tool, let outcome, let preview):
            ["kind": .string("toolResult"), "id": .string(id), "tool": .string(tool), "outcome": .string(outcome), "preview": .string(preview)]
        case .done(let text): ["kind": .string("done"), "text": .string(text)]
        case .failed(let message): ["kind": .string("failed"), "message": .string(message)]
        case .trust(let untrusted, let localOnly): ["kind": .string("trust"), "untrusted": .bool(untrusted), "localOnly": .bool(localOnly)]
        }
    }
}

extension JSONRPCError {
    public static let agentOff = JSONRPCError(
        code: -32_001, message: "The agent is turned off for scripts. Turn on Settings → Permissions → AI apps → Let the terminal run the agent to use it.")
}

extension JSONRPCRouter {
    /// Registers `agent.run`, `agent.approve`, `agent.stop`, `agent.undo` and `agent.log` (M4.1).
    /// They work only while `agent.allowFromScripts` is on. A run's approvals are answered with ids
    /// sent only to the client that started it (or in Mindora's own windows), so another process
    /// can't approve them.
    public func installAgentAPI(agent: AgentService, config: ConfigStore, servers: (@Sendable () async -> [String: String])? = nil) {
        @Sendable func allowed() async throws {
            guard await config.config.agent.allowFromScripts else { throw JSONRPCError.agentOff }
        }
        registerStreaming("agent.run", params: AgentRunParams.self) { params, notify in
            try await allowed()
            let task = params.task.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { throw JSONRPCError.invalidParams("task is empty") }
            var model: ModelChoice?
            if let name = params.model {
                guard let choice = ModelChoice(name) else {
                    throw JSONRPCError.invalidParams(#"model must be "provider/model", such as "ollama/gemma4:26b""#)
                }
                model = choice
            }
            let runID = UUID().uuidString
            var result = AgentRunResult(runID: runID, ok: false, text: "Stopped.")
            for await event in await agent.run(String(task.prefix(20_000)), runID: runID, model: model, agent: params.agent) {
                var params = event.json
                params["runID"] = .string(runID)
                await notify("agent.event", params)
                switch event {
                case .done(let text): result = AgentRunResult(runID: runID, ok: true, text: text)
                case .failed(let message): result = AgentRunResult(runID: runID, ok: false, text: message)
                default: break
                }
            }
            return result
        }
        register("agent.approve", params: AgentApproveParams.self) { params in
            try await allowed()
            let answer: ApprovalAnswer
            switch (params.answer, params.text) {
            case ("once"?, _): answer = .once
            case ("session"?, _): answer = .session
            case ("deny"?, _): answer = .deny
            case (nil, let text?): answer = .text(String(text.prefix(4_000)))
            default: throw JSONRPCError.invalidParams(#"answer must be "once", "session" or "deny", or give text ("always" is a click in the app)"#)
            }
            return ["answered": await agent.broker.answer(params.id, answer)]
        }
        register("agent.stop", params: AgentRunIDParams.self) { params in
            try await allowed()
            return ["stopped": await agent.stop(params.runID)]
        }
        register("agent.undo", params: AgentRunIDParams.self) { params in
            try await allowed()
            return ["undone": await agent.undo(runID: params.runID)]
        }
        register("agent.list") { () async throws -> [AgentListItem] in
            try await allowed()
            return await agent.profiles.all().map {
                AgentListItem(name: $0.name, description: $0.description, tools: $0.tools?.count, model: $0.model?.description, localOnly: $0.localOnly)
            }
        }
        // Each MCP server's state (M4.6a): its tool count, or why it isn't working.
        register("agent.servers") { () async throws -> [String: String] in
            try await allowed()
            return await servers?() ?? [:]
        }
        register("agent.log", params: AgentLogParams.self) { params in
            try await allowed()
            return try await agent.recent(limit: min(max(params.limit ?? 30, 1), 500))
        }
    }
}

/// `knowledge.search`'s params.
public struct KnowledgeSearchParams: Codable, Sendable {
    public var query: String
    public var limit: Int?
}

/// One `knowledge.search` result.
public struct KnowledgeSearchResult: Codable, Sendable, Equatable {
    public var citation: String
    public var kind: String
    public var text: String
}

extension JSONRPCRouter {
    /// Registers `knowledge.status` and `knowledge.reindex` (counts and a scan: no text), and
    /// `knowledge.search`, which returns your notes' text and so works only while
    /// `agent.allowFromScripts` is on (M4.3).
    public func installKnowledgeAPI(index: KnowledgeIndex, config: ConfigStore) {
        register("knowledge.status") { await index.status() }
        register("knowledge.reindex") { () async -> [String: Bool] in
            Task { await index.scan() }
            return ["started": true]
        }
        register("knowledge.search", params: KnowledgeSearchParams.self) { params in
            guard await config.config.agent.allowFromScripts else { throw JSONRPCError.agentOff }
            let query = params.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw JSONRPCError.invalidParams("query is empty") }
            return try await index.search(String(query.prefix(2_000)), limit: min(max(params.limit ?? 8, 1), 30)).map {
                KnowledgeSearchResult(citation: $0.citation(), kind: $0.source.kind.rawValue, text: $0.text)
            }
        }
    }
}

/// One skill, for `skills.list` (M4.6c).
public struct SkillListItem: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var path: String
}

/// `gateway.status` (M4.6c): whether the model gateway is on, and where.
public struct GatewayStatus: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var url: String
    /// Only while the terminal agent is allowed.
    public var token: String?
    /// Why it isn't listening (its port taken).
    public var problem: String?
}

extension JSONRPCRouter {
    /// Registers `skills.list`, `skills.link` and `gateway.status` (M4.6c). Linking and the
    /// gateway's token need `agent.allowFromScripts`.
    public func installSkillsAndGatewayAPI(
        skills: Skills, config: ConfigStore, token: @escaping @Sendable () async -> String?, problem: @escaping @Sendable () async -> String? = { nil }
    ) {
        register("skills.list") { () async -> [SkillListItem] in
            await skills.all().map { SkillListItem(name: $0.name, description: $0.description, path: $0.file.deletingLastPathComponent().path) }
        }
        register("skills.link") { () async throws -> [String: String] in
            guard await config.config.agent.allowFromScripts else { throw JSONRPCError.agentOff }
            switch try await skills.link() {
            case .linked(let path): return ["result": "linked", "path": path]
            case .alreadyLinked: return ["result": "already linked"]
            case .taken(let path): return ["result": "taken", "path": path]
            }
        }
        register("gateway.status") { () async -> GatewayStatus in
            let now = await config.config
            let shown = now.agent.allowFromScripts && now.agent.gateway.enabled ? await token() : nil
            return GatewayStatus(
                enabled: now.agent.gateway.enabled, url: "http://127.0.0.1:\(now.agent.gateway.port)/v1", token: shown,
                problem: now.agent.gateway.enabled ? await problem() : nil)
        }
    }
}

public struct ScheduleRunParams: Codable, Sendable {
    public var name: String
}

extension JSONRPCRouter {
    /// Registers `schedules.list` (names, times, last runs; never answers) and `schedules.run`
    /// (needs `agent.allowFromScripts`) (M4.7).
    public func installScheduleAPI(scheduler: Scheduler, config: ConfigStore) {
        register("schedules.list") { () async -> [ScheduleStatus] in await scheduler.status() }
        register("schedules.run", params: ScheduleRunParams.self) { params in
            guard await config.config.agent.allowFromScripts else { throw JSONRPCError.agentOff }
            do {
                return ["answer": try await scheduler.runNow(params.name)]
            } catch let error as AgentToolError {
                throw JSONRPCError.invalidParams(error.message)
            }
        }
    }

    /// `assistant.ask` (M5.1): asks the voice assistant as if you'd said `text`, spoken aloud unless
    /// `"speak": false`; answers with what it said. Off unless the terminal may run the agent.
    public func installAssistantAPI(assistant: VoiceAssistant, config: ConfigStore) {
        register("assistant.ask", params: AssistantAskParams.self) { params in
            guard await config.config.agent.allowFromScripts else { throw JSONRPCError.agentOff }
            let text = params.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw JSONRPCError.invalidParams("assistant.ask needs \"text\".") }
            let outcome = await assistant.askTimed(text, language: params.language, speak: params.speak ?? true)
            var answer = AssistantAnswer(outcome.state)
            answer.timing = outcome.timing
            return answer
        }
        register("assistant.stop") { () async throws -> [String: Bool] in
            guard await config.config.agent.allowFromScripts else { throw JSONRPCError.agentOff }
            await assistant.interrupt()
            return ["stopped": true]
        }
    }
}

struct AssistantAskParams: Decodable, Sendable {
    var text: String
    var language: String?
    var speak: Bool?
}

struct AssistantAnswer: Encodable, Sendable {
    var ok: Bool
    var answer: String
    /// How long it took (M5.3).
    var timing: VoiceTiming?

    init(_ state: VoiceAssistantState) {
        switch state {
        case .answered(_, let answer), .speaking(_, let answer): (ok, self.answer) = (true, answer)
        case .failed(_, let reason): (ok, answer) = (false, reason)
        case .thinking, .idle: (ok, answer) = (false, "It was stopped.")
        }
    }
}
