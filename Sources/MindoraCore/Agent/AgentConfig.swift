import Foundation

extension MindoraConfig {
    /// The agent (M4.1): the `agent` section of `config.json`. Read leniently: a bad hand edit costs
    /// only the value it broke.
    ///
    /// ```json
    /// "agent": {
    ///   "rules": { "read": "auto", "write": "oncePerSession", "destructive": "ask", "external": "ask", "system": "ask" },
    ///   "logToDailyNote": true, "allowFromScripts": false, "model": null, "wholeVault": false
    /// }
    /// ```
    public struct Agent: Codable, Sendable, Equatable {
        /// Your rule for each risk class, by its name; a class left out keeps the default.
        public var rules: [String: ApprovalRule] = [:]
        /// A line in today's daily note for each change the agent makes (writes and beyond).
        public var logToDailyNote = true
        /// Let the terminal and scripts run the agent over the local socket (`agent.*`). Off by
        /// default: any process running as you can reach the socket, and the agent reads your vault.
        public var allowFromScripts = false
        /// The model agent runs use; nil lets the router choose, as for chat.
        public var model: ModelChoice?
        /// Let the agent read your whole vault; off, only Mindora's main folder.
        public var wholeVault = false
        /// MCP servers whose tools the agent may use (M4.6a), by name, in Claude Desktop's shape.
        public var mcpServers: [String: MCPServer] = [:]
        /// Coding agents over ACP (M4.6b), over the known ones (`knownACPAgents`).
        public var acpAgents: [String: ACPAgent] = [:]
        /// The local model gateway for other agents (M4.6c).
        public var gateway = Gateway()
        /// Let scheduled tasks make changes you can undo without asking (M4.7); off, they ask in
        /// the notch like any run.
        public var schedulesMayWrite = false
        /// Tools you chose "Always Allow" for: they run without asking, across restarts (A1).
        /// Forget one in Agents › Overview.
        public var alwaysAllow: [String] = []

        public init(rules: [String: ApprovalRule] = [:], logToDailyNote: Bool = true, allowFromScripts: Bool = false, model: ModelChoice? = nil) {
            self.rules = rules
            self.logToDailyNote = logToDailyNote
            self.allowFromScripts = allowFromScripts
            self.model = model
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // One rule with a misspelled value shouldn't cost the others.
            let raw = (try? c.decodeIfPresent([String: String].self, forKey: .rules)) ?? [:]
            rules = raw.compactMapValues(ApprovalRule.init(rawValue:)).filter { RiskClass(rawValue: $0.key) != nil }
            logToDailyNote = (try? c.decodeIfPresent(Bool.self, forKey: .logToDailyNote)) ?? true
            allowFromScripts = (try? c.decodeIfPresent(Bool.self, forKey: .allowFromScripts)) ?? false
            model = try? c.decodeIfPresent(ModelChoice.self, forKey: .model)
            wholeVault = (try? c.decodeIfPresent(Bool.self, forKey: .wholeVault)) ?? false
            mcpServers = (try? c.decodeIfPresent([String: MCPServer].self, forKey: .mcpServers)) ?? [:]
            // Each entry on its own: one that doesn't read costs only itself (review fix).
            let rawAgents = (try? c.decodeIfPresent([String: JSONValue].self, forKey: .acpAgents)) ?? [:]
            acpAgents = rawAgents.compactMapValues { value in
                (try? JSONEncoder().encode(value)).flatMap { try? JSONDecoder().decode(ACPAgent.self, from: $0) }
            }
            gateway = (try? c.decodeIfPresent(Gateway.self, forKey: .gateway)) ?? Gateway()
            schedulesMayWrite = (try? c.decodeIfPresent(Bool.self, forKey: .schedulesMayWrite)) ?? false
            alwaysAllow = ((try? c.decodeIfPresent([String].self, forKey: .alwaysAllow)) ?? []).filter { !$0.isEmpty }
        }

        /// Your rules over the defaults.
        public var policy: AgentPolicy {
            // `alwaysAllow` isn't copied in: the runner reads it at each call (A1 review).
            AgentPolicy(rules: Dictionary(uniqueKeysWithValues: rules.compactMap { key, rule in RiskClass(rawValue: key).map { ($0, rule) } }))
        }

        public mutating func set(_ rule: ApprovalRule, for risk: RiskClass) {
            rules[risk.rawValue] = rule == AgentPolicy.defaults[risk] ? nil : rule
        }
    }
}
