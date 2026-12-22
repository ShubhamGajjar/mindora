import Foundation

// M4.6b: Mindora as an ACP agent (`mindora acp`): Zed, JetBrains or T3 Code send prompts, Mindora's
// agent runs them, its tool calls show in the client as they happen, and its approvals are asked
// with the client's own permission dialog (the notch can answer too). The relay renames ACP's
// `initialize` and `authenticate` to `acp/…`, which MCP's own `initialize` would otherwise take.

/// ACP sessions: each one's folder, its earlier turns, and the run in progress.
actor ACPSessions {
    struct Session {
        var cwd: String
        var turns: [(prompt: String, answer: String)] = []
        /// An earlier turn read untrusted text, or had to stay local: the next turns carry its answer,
        /// so they start the same way (A2 review).
        var untrusted = false
        var localOnly = false
        var runID: String?
        /// When a cancel came: one that comes just before its prompt starts still counts.
        var cancelledAt: Date?
    }

    private var sessions: [String: Session] = [:]
    /// Oldest first.
    private var order: [String] = []

    func open(cwd: String) -> String {
        let id = "sess_" + UUID().uuidString.lowercased()
        sessions[id] = Session(cwd: cwd)
        order.append(id)
        // At most 50 open at once: the oldest idle one goes (review fix: a random one went).
        if sessions.count > 50, let oldest = order.first(where: { sessions[$0]?.runID == nil && $0 != id }) {
            sessions[oldest] = nil
            order.removeAll { $0 == oldest }
        }
        return id
    }

    func session(_ id: String) -> Session? { sessions[id] }

    /// Starts a turn; false when a cancel for it already came (within the last 2 seconds).
    func begin(_ id: String, runID: String) -> Bool {
        let cancelled = sessions[id]?.cancelledAt.map { Date().timeIntervalSince($0) < 2 } ?? false
        sessions[id]?.cancelledAt = nil
        sessions[id]?.runID = runID
        return !cancelled
    }

    /// A cancel: the run in progress, or the one about to start.
    func cancel(_ id: String) -> String? {
        sessions[id]?.cancelledAt = Date()
        return sessions[id]?.runID
    }

    func isCancelled(_ id: String) -> Bool { sessions[id]?.cancelledAt != nil }

    func end(_ id: String, prompt: String, answer: String, trust: AgentRunTrust = AgentRunTrust()) {
        if trust.untrusted { sessions[id]?.untrusted = true }
        if trust.localOnly { sessions[id]?.localOnly = true }
        sessions[id]?.runID = nil
        // A cancel belongs to its turn: the next one starts clean (review fix).
        sessions[id]?.cancelledAt = nil
        sessions[id]?.turns.append((String(prompt.prefix(4_000)), String(answer.prefix(4_000))))
        if (sessions[id]?.turns.count ?? 0) > 10 { sessions[id]?.turns.removeFirst() }
    }

    func runID(_ id: String) -> String? { sessions[id]?.runID }
}

public struct ACPInitializeParams: Codable, Sendable {
    public var protocolVersion: Int?
}

public struct ACPNewSessionParams: Codable, Sendable {
    public var cwd: String
}

public struct ACPPromptParams: Codable, Sendable {
    public var sessionId: String
    public var prompt: JSONValue
}

public struct ACPSessionParams: Codable, Sendable {
    public var sessionId: String
}

extension JSONRPCRouter {
    /// Registers ACP's agent methods (M4.6b). They work only while `agent.allowFromScripts` is on,
    /// like `agent.run`.
    public func installACP(agent: AgentService, config: ConfigStore, version: String) {
        let sessions = ACPSessions()
        @Sendable func allowed() async throws {
            guard await config.config.agent.allowFromScripts else { throw JSONRPCError.agentOff }
        }
        register("acp/initialize", params: ACPInitializeParams.self) { _ in
            try await allowed()
            return JSONValue.object([
                "protocolVersion": .number(1),
                "agentCapabilities": .object([
                    "loadSession": .bool(false),
                    "promptCapabilities": .object(["image": .bool(false), "audio": .bool(false), "embeddedContext": .bool(true)]),
                    "mcpCapabilities": .object(["http": .bool(false), "sse": .bool(false)]),
                ]),
                "agentInfo": .object(["name": .string("mindora"), "title": .string("Mindora"), "version": .string(version)]),
                "authMethods": .array([]),
            ])
        }
        register("acp/authenticate") { () async -> JSONValue in .object([:]) }
        register("session/new", params: ACPNewSessionParams.self) { params in
            try await allowed()
            return JSONValue.object(["sessionId": .string(await sessions.open(cwd: params.cwd))])
        }
        register("session/cancel", params: ACPSessionParams.self) { params in
            if let runID = await sessions.cancel(params.sessionId) { await agent.stop(runID) }
            return JSONValue.null
        }
        registerPeer("session/prompt", params: ACPPromptParams.self) { params, peer in
            try await allowed()
            guard let session = await sessions.session(params.sessionId) else {
                throw JSONRPCError(code: -32_002, message: "There's no session \(params.sessionId).")
            }
            let asked = ACP.text(of: params.prompt)
            var task = asked
            if !session.turns.isEmpty {
                let earlier = session.turns.map { "Person: \($0.prompt)\nYou: \($0.answer)" }.joined(separator: "\n\n")
                task = "Earlier in this conversation:\n\(earlier)\n\nNow: \(asked)"
            }
            task += "\n\n(The person is working in \(session.cwd).)"
            let runID = UUID().uuidString
            let sessionID = params.sessionId
            // A cancel that came before the turn started ends it at once (review fix).
            guard await sessions.begin(sessionID, runID: runID) else {
                await sessions.end(sessionID, prompt: asked, answer: "")
                return JSONValue.object(["stopReason": .string("cancelled")])
            }
            func update(_ fields: [String: JSONValue]) async {
                await peer.notify("session/update", .object(["sessionId": .string(sessionID), "update": .object(fields)]))
            }
            var answer = ""
            var stop = "end_turn"
            var ended = AgentRunTrust()
            // Permission questions are the turn's children: they end with it (and the client is
            // told), or after 3 minutes (review fix: they waited forever).
            let (end, stopReason) = await withTaskGroup(of: Void.self) { group -> (String, String) in
            // Earlier answers carried: the run starts as they ended (untrusted, local-only).
            let carried = session.turns.isEmpty ? AgentRunTrust() : AgentRunTrust(untrusted: session.untrusted, localOnly: session.localOnly)
            for await event in await agent.run(task, runID: runID, untrusted: carried.untrusted, localOnly: carried.localOnly) {
                // A cancel that came while the run was starting reaches it now.
                if await sessions.isCancelled(sessionID) { await agent.stop(runID) }
                switch event {
                case .text(let text):
                    await update(["sessionUpdate": .string("agent_message_chunk"), "content": .object(["type": .string("text"), "text": .string(text + "\n\n")])])
                case .toolCall(let id, let tool, let arguments, let risk):
                    await update([
                        "sessionUpdate": .string("tool_call"), "toolCallId": .string(id), "title": .string(tool), "kind": .string(ACP.kind(of: tool, risk: risk)),
                        "status": .string("in_progress"), "rawInput": JSONValue.parse(arguments) ?? .object([:]),
                    ])
                case .toolResult(let id, _, let outcome, let preview):
                    await update([
                        "sessionUpdate": .string("tool_call_update"), "toolCallId": .string(id), "status": .string(outcome == "ran" ? "completed" : "failed"),
                        "content": .array([.object(["type": .string("content"), "content": .object(["type": .string("text"), "text": .string(preview)])])]),
                    ])
                case .approvalNeeded(let request):
                    // Asked with the client's own dialog, beside the notch; a question can't be
                    // typed there, so it goes unanswered.
                    let broker = agent.broker
                    guard request.kind == .toolCall else {
                        await broker.answer(request.id, .deny)
                        continue
                    }
                    group.addTask {
                        let params = JSONValue.object([
                            "sessionId": .string(sessionID),
                            "toolCall": .object([
                                "toolCallId": .string("approval-\(request.id)"), "title": .string("\(request.tool) (\(request.reason))"),
                                "kind": .string(ACP.kind(of: request.tool, risk: request.risk)), "status": .string("pending"),
                                "rawInput": JSONValue.parse(request.arguments) ?? .string(request.arguments),
                            ]),
                            "options": .array([
                                .object(["optionId": .string("once"), "name": .string("Allow"), "kind": .string("allow_once")]),
                                .object(["optionId": .string("session"), "name": .string("Allow for this session"), "kind": .string("allow_always")]),
                                .object(["optionId": .string("deny"), "name": .string("Deny"), "kind": .string("reject_once")]),
                            ]),
                        ])
                        let reply = await Self.withTimeout(180) { try await peer.request("session/request_permission", params) }
                        let chosen = reply?["outcome"]?["outcome"]?.stringValue == "selected" ? reply?["outcome"]?["optionId"]?.stringValue : nil
                        await broker.answer(request.id, chosen == "once" ? .once : chosen == "session" ? .session : .deny)
                    }
                case .done(let text):
                    answer = text
                    await update(["sessionUpdate": .string("agent_message_chunk"), "content": .object(["type": .string("text"), "text": .string(text)])])
                case .failed(let reason):
                    if reason == "Stopped." {
                        stop = "cancelled"
                    } else {
                        answer = reason
                        await update(["sessionUpdate": .string("agent_message_chunk"), "content": .object(["type": .string("text"), "text": .string(reason)])])
                    }
                case .trust(let untrusted, let localOnly):
                    ended = AgentRunTrust(untrusted: untrusted, localOnly: localOnly)  // Kept for the next turn; not for the client.
                }
            }
            group.cancelAll()
            return (answer, stop)
            }
            await sessions.end(sessionID, prompt: asked, answer: end, trust: ended)
            return JSONValue.object(["stopReason": .string(stopReason)])
        }
    }

    /// `work`'s result, or nil when it fails or takes longer than `seconds`.
    static func withTimeout(_ seconds: Double, _ work: @escaping @Sendable () async throws -> JSONValue) async -> JSONValue? {
        await withTaskGroup(of: JSONValue?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
