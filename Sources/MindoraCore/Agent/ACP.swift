import Foundation

// M4.6b: the Agent Client Protocol (ACP v1, JSON-RPC over stdio). Mindora as a client runs coding
// agents (OpenCode, Claude, Codex, Gemini CLI, Hermes) as sub-agents, their permission requests
// becoming Mindora's approvals; as an agent, `mindora acp` lets Zed, JetBrains or T3 Code use
// Mindora's agent.

extension MindoraConfig.Agent {
    /// One ACP agent Mindora may run.
    public struct ACPAgent: Codable, Sendable, Equatable {
        public var command: String
        public var args: [String]
        public var env: [String: String]
        public var enabled: Bool

        public init(command: String, args: [String] = [], env: [String: String] = [:], enabled: Bool = true) {
            self.command = command
            self.args = args
            self.env = env
            self.enabled = enabled
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // Left out: a known agent's own command (so `{"enabled": false}` alone turns it off).
            command = (try? c.decodeIfPresent(String.self, forKey: .command)) ?? ""
            args = (try? c.decodeIfPresent([String].self, forKey: .args)) ?? []
            env = (try? c.decodeIfPresent([String: String].self, forKey: .env)) ?? [:]
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        }
    }

    /// The coding agents Mindora knows how to start (PLAN.md §12), tried in this order.
    public static let knownACPAgents: [(name: String, agent: ACPAgent)] = [
        ("claude", ACPAgent(command: "claude-code-acp")),
        ("codex", ACPAgent(command: "codex-acp")),
        ("opencode", ACPAgent(command: "opencode", args: ["acp"])),
        ("gemini", ACPAgent(command: "gemini", args: ["--experimental-acp"])),
        ("hermes", ACPAgent(command: "hermes", args: ["acp"])),
    ]

    /// The known agents with yours over them (yours can add, change or turn one off).
    public var allACPAgents: [String: ACPAgent] {
        var all = Dictionary(uniqueKeysWithValues: Self.knownACPAgents.map { ($0.name, $0.agent) })
        for (name, agent) in acpAgents {
            var merged = agent
            if merged.command.isEmpty, let known = all[name] {
                merged.command = known.command
                if merged.args.isEmpty { merged.args = known.args }
            }
            all[name] = merged
        }
        return all.filter { $0.value.enabled && !$0.value.command.isEmpty }
    }
}

/// One way the agent lets a permission request go.
public struct ACPPermissionOption: Sendable, Equatable {
    public var optionId: String
    public var name: String
    /// allow_once, allow_always, reject_once, reject_always.
    public var kind: String

    public init(optionId: String, name: String, kind: String) {
        self.optionId = optionId
        self.name = name
        self.kind = kind
    }

    public static func list(_ value: JSONValue?) -> [ACPPermissionOption] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap { item in
            guard let id = item["optionId"]?.stringValue, let kind = item["kind"]?.stringValue else { return nil }
            return ACPPermissionOption(optionId: id, name: item["name"]?.stringValue ?? id, kind: kind)
        }
    }
}

/// What Mindora answers when an agent it runs asks something.
public struct ACPHandlers: Sendable {
    /// A `session/update`'s `update` object.
    public var update: @Sendable (JSONValue) async -> Void
    /// A permission request: the chosen option's id, or nil (cancelled).
    public var permission: @Sendable (_ toolCall: JSONValue, _ options: [ACPPermissionOption]) async -> String?
    public var readFile: @Sendable (_ path: String, _ line: Int?, _ limit: Int?) async throws -> String
    public var writeFile: @Sendable (_ path: String, _ content: String) async throws -> Void

    public init(
        update: @escaping @Sendable (JSONValue) async -> Void, permission: @escaping @Sendable (JSONValue, [ACPPermissionOption]) async -> String?,
        readFile: @escaping @Sendable (String, Int?, Int?) async throws -> String, writeFile: @escaping @Sendable (String, String) async throws -> Void
    ) {
        self.update = update
        self.permission = permission
        self.readFile = readFile
        self.writeFile = writeFile
    }
}

/// Runs ACP agents (the platform's stdio client).
public protocol ACPAgentLaunching: Sendable {
    /// Whether the agent's program is installed.
    func isInstalled(_ agent: MindoraConfig.Agent.ACPAgent) -> Bool
    /// One prompt in a new session in `cwd`: the agent's answer and why it stopped.
    func prompt(_ text: String, agent: MindoraConfig.Agent.ACPAgent, cwd: URL, handlers: ACPHandlers) async throws -> (text: String, stopReason: String)
}

public enum ACP {
    /// The class of an agent's tool call, from its kind.
    public static func risk(ofKind kind: String?) -> RiskClass {
        switch kind {
        case "read", "search", "think": .read
        case "edit", "move", "switch_mode": .write
        case "delete": .destructive
        case "fetch": .external
        case "execute": .system
        default: .write
        }
    }

    /// The ACP kind for one of Mindora's tools (as an agent).
    public static func kind(of tool: String, risk: RiskClass) -> String {
        switch risk {
        case .read: tool.contains("search") || tool.contains("list") ? "search" : "read"
        case .write: "edit"
        case .destructive: "delete"
        case .external: "other"
        case .system: "execute"
        }
    }

    /// The option for an answer: allow once, allow always (for the session), or reject once; the
    /// nearest one the agent offers.
    public static func option(for answer: ApprovalAnswer, in options: [ACPPermissionOption]) -> String? {
        func first(_ kinds: [String]) -> String? { kinds.lazy.compactMap { kind in options.first { $0.kind == kind }?.optionId }.first }
        switch answer {
        case .once: return first(["allow_once", "allow_always"])
        case .session, .always: return first(["allow_always", "allow_once"])
        case .deny, .text: return first(["reject_once", "reject_always"])
        }
    }

    /// A prompt's content blocks as text: text as is, a linked resource named, an embedded one's
    /// text included (at most 20,000 characters each).
    public static func text(of prompt: JSONValue?) -> String {
        guard case .array(let blocks)? = prompt else { return "" }
        return blocks.compactMap { block -> String? in
            switch block["type"]?.stringValue {
            case "text": return block["text"]?.stringValue
            case "resource_link":
                return "[Linked: \(block["name"]?.stringValue ?? "") \(block["uri"]?.stringValue ?? "")]"
            case "resource":
                guard let resource = block["resource"], let text = resource["text"]?.stringValue else { return nil }
                return "[File \(resource["uri"]?.stringValue ?? ""):]\n\(String(text.prefix(20_000)))"
            default: return nil
            }
        }.joined(separator: "\n\n")
    }
}
