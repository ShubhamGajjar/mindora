import Foundation

/// The answer to `status`: what Mindora is doing right now.
public struct StatusReport: Codable, Sendable, Equatable {
    public var version: String
    public var engine: String
    public var speech: String
    public var recording: String?
    public var vault: String?
    public var modelServer: String
    public var queuedJobs: Int
    public var failedJobs: Int
    /// The routing mode, so clients needn't ask every backend just to learn it.
    public var routing: RoutingMode

    public init(
        version: String, engine: String, speech: String, recording: String?, vault: String?, modelServer: String,
        queuedJobs: Int, failedJobs: Int, routing: RoutingMode = .localOnly
    ) {
        self.routing = routing
        self.version = version
        self.engine = engine
        self.speech = speech
        self.recording = recording
        self.vault = vault
        self.modelServer = modelServer
        self.queuedJobs = queuedJobs
        self.failedJobs = failedJobs
    }
}

/// The answer to `doctor`: one line per check, with what to do when one fails.
public struct DoctorReport: Codable, Sendable, Equatable {
    public struct Check: Codable, Sendable, Equatable {
        public var name: String
        public var ok: Bool
        public var detail: String

        public init(name: String, ok: Bool, detail: String) {
            self.name = name
            self.ok = ok
            self.detail = detail
        }
    }

    public var checks: [Check]
    public var ok: Bool { checks.allSatisfy(\.ok) }

    public init(checks: [Check]) {
        self.checks = checks
    }

    public var text: String {
        (checks.map { "\($0.ok ? "✓" : "✗") \($0.name.padding(toLength: 16, withPad: " ", startingAt: 0))\($0.detail)" }
            + [ok ? "All good." : "Something needs attention."]).joined(separator: "\n")
    }

    enum CodingKeys: String, CodingKey { case checks, ok }

    public init(from decoder: any Decoder) throws {
        checks = try decoder.container(keyedBy: CodingKeys.self).decode([Check].self, forKey: .checks)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(checks, forKey: .checks)
        try c.encode(ok, forKey: .ok)
    }
}

/// Checks `doctor` can run anywhere; platform checks (speech models, permissions) are added by the app.
public enum DoctorChecks {
    public static func engine(_ client: EngineClient) async -> DoctorReport.Check {
        let report = await EngineDiagnostics(client: client, pingCount: 3).run()
        let detail = report.checks.map { "\($0.step.rawValue): \($0.detail)" }.joined(separator: "; ")
        return .init(name: "engine helper", ok: report.passed, detail: detail)
    }

    public static func vault(_ config: MindoraConfig) -> DoctorReport.Check {
        let status = VaultStatus.check(config.vault)
        guard let path = status.path else {
            return .init(name: "vault", ok: false, detail: "No vault chosen: use Vault… in Mindora's menu or Settings.")
        }
        guard status.ready else { return .init(name: "vault", ok: false, detail: status.problems.joined(separator: " ")) }
        let kind = status.conventions?.isObsidianVault == true ? "Obsidian vault" : "folder (not opened in Obsidian yet)"
        return .init(name: "vault", ok: true, detail: "\(path)/\(status.mainFolder), \(kind)")
    }

    /// Which model a chat would use right now, checked against its server's model list
    /// without spending a token. Cloud servers are asked only when `contactCloud` is true
    /// (`doctor`), not for `status`.
    public static func models(_ router: ModelRouter, mode: RoutingMode, contactCloud: Bool = true) async -> DoctorReport.Check {
        let name = "models"
        let waiting = " Summaries wait in the queue until a model answers."
        let candidates: [(any ModelProvider, String)]
        do {
            candidates = try await router.plan(for: ChatRequest(messages: [.user("ping")], purpose: .test))
        } catch {
            return .init(name: name, ok: false, detail: "\(mode.rawValue): \(error).\(waiting)")
        }
        let (provider, model) = candidates[0]
        let route = "\(mode.rawValue): \(provider.name), \(model)"
        guard provider.kind == .local || contactCloud else { return .init(name: name, ok: true, detail: route) }
        do {
            guard try await provider.models().contains(model) else {
                return .init(name: name, ok: false, detail: "\(route), but \(provider.name) doesn't have that model.\(waiting)")
            }
            return .init(name: name, ok: true, detail: route)
        } catch {
            return .init(name: name, ok: false, detail: "\(route), but \(provider.name) isn't answering (\(error)).\(waiting)")
        }
    }

    public static func freeSpace(at url: URL, minimum: Int64 = 2_000_000_000) -> DoctorReport.Check {
        let free = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let gigabytes = String(format: "%.1f GB free", Double(free) / 1e9)
        return .init(name: "disk space", ok: free >= minimum, detail: free >= minimum ? gigabytes : "\(gigabytes); free up some space")
    }
}

/// The answer to `models.list`: the routing mode and every backend.
public struct ModelsReport: Codable, Sendable, Equatable {
    public var mode: RoutingMode
    public var providers: [ProviderStatus]
}

/// `chat`'s params: `{"messages": [{"role": "user", "content": "…"}], "model": "ollama/gemma4:26b"}`.
public struct ChatParams: Codable, Sendable {
    public var messages: [ChatMessage]
    /// "provider/model". Left out, the router picks one; either way the routing mode decides what's allowed.
    public var model: String?
    public var purpose: ChatPurpose?
    public var privacy: ChatPrivacy?
    public var maxTokens: Int?
    /// Send the reply as `chat.delta` notifications (`{"requestId", "text"}`) before the result.
    public var stream: Bool?
}

/// `models.setMode`'s params and result.
public struct ModeParams: Codable, Sendable {
    public var mode: RoutingMode
}

/// `usage`'s params: the number of days to total, 30 when left out.
public struct UsageParams: Codable, Sendable {
    public var days: Int?
}

extension JSONRPCError {
    /// Model failures, with server-defined codes (JSON-RPC leaves -32000 to -32099 to servers).
    public static func model(_ error: any Error) -> JSONRPCError {
        let code = switch error {
        case ModelError.blocked: -32_001
        case ModelError.noModelAvailable: -32_002
        case ModelError.refused: -32_003
        default: -32_004  // The backend failed.
        }
        return JSONRPCError(code: code, message: String(describing: error))
    }
}

extension JSONRPCRouter {
    /// Registers `status` and `doctor`, the calls the terminal UI's `mindora status` and `mindora doctor` make.
    public func installLocalAPI(
        status: @escaping @Sendable () async -> StatusReport,
        doctor: @escaping @Sendable () async -> DoctorReport
    ) {
        register("status") { await status() }
        register("doctor") { await doctor() }
    }

    /// Registers `vault.status` (M0.4): the vault, what stops Mindora writing there, and
    /// its conventions. Only settings; never note contents.
    public func installVaultAPI(config: ConfigStore) {
        register("vault.status") {
            let vault = await config.config.vault
            return await Task.detached { VaultStatus.check(vault) }.value
        }
    }

    /// Registers `chats.save` (M0.5): the terminal UI's chats, saved in the vault.
    public func installChatAPI(config: ConfigStore, writer: VaultWriter) {
        register("chats.save", params: ChatSaveParams.self) { params in
            guard let vault = Vault(await config.config.vault) else {
                throw JSONRPCError(code: -32_010, message: "No vault chosen yet: choose one in Mindora's Settings → Vault.")
            }
            do {
                return try await ChatNotebook(vault: vault, writer: writer).save(params)
            } catch {
                throw JSONRPCError(code: -32_011, message: "The chat couldn't be saved: \(error)")
            }
        }
    }

    /// Registers `models.list`, `models.discover`, `chat` and `usage` (M0.3). Chats go
    /// through the router, so the routing mode applies to API clients too.
    public func installModelAPI(
        router: ModelRouter, config: ConfigStore, store: Store, discover: @escaping @Sendable () async -> DiscoveryReport
    ) {
        register("models.list") { ModelsReport(mode: await config.config.models.routing, providers: await router.status()) }
        register("models.discover") { await discover() }
        registerStreaming("chat", params: ChatParams.self) { params, notify in
            guard params.messages.allSatisfy({ ["system", "user", "assistant"].contains($0.role) }) else {
                throw JSONRPCError.invalidParams("each message's role must be system, user or assistant")
            }
            guard params.messages.allSatisfy({ !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw JSONRPCError.invalidParams("a message has no content")
            }
            // Every backend can answer a conversation that ends with you; not every one can continue its own turn.
            guard params.messages.last(where: { $0.role != "system" })?.role == "user" else {
                throw JSONRPCError.invalidParams("the last message must be from the user")
            }
            var model: ModelChoice?
            if let name = params.model {
                guard let choice = ModelChoice(name) else {
                    throw JSONRPCError.invalidParams(#"model must be "provider/model", such as "ollama/gemma4:26b""#)
                }
                model = choice
            }
            let request = ChatRequest(
                messages: params.messages, purpose: params.purpose ?? .chat, privacy: params.privacy ?? .normal,
                maxTokens: min(max(params.maxTokens ?? 16_000, 1), 128_000), model: model)
            do {
                guard params.stream == true else { return try await router.complete(request) }
                var reply: ChatReply?
                for try await event in router.stream(request) {
                    switch event {
                    case .text(let text): await notify("chat.delta", ["text": .string(text)])
                    case .done(let done): reply = done
                    }
                }
                guard let reply else { throw ChatClientError.badResponse("the reply ended early") }
                return reply
            } catch let error as JSONRPCError {
                throw error
            } catch {
                throw JSONRPCError.model(error)
            }
        }
        register("models.setMode", params: ModeParams.self) { params in
            try await config.update { $0.models.routing = params.mode }
            return params
        }
        register("usage", params: UsageParams.self) { params in
            let days = max(params.days ?? 30, 1)
            return try await store.usageTotals(since: Date().addingTimeInterval(-Double(days) * 86_400))
        }
    }
}
