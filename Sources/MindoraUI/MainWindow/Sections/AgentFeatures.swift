import Foundation
import MindoraCore

/// What the Assistant, Agents and Context sections read and do with Phase 4 and 5's parts: the
/// agent and its approvals, your agents, MCP servers, coding agents, skills, schedules, the model
/// gateway, the knowledge index and memory. The app fills it from its real services; previews and
/// tests leave it out (or fake it).
public nonisolated struct AgentFeatures: Sendable {
    /// The model gateway's state: whether it's on and listening, its base URL, and its key.
    public nonisolated struct Gateway: Sendable, Equatable {
        public var enabled: Bool
        public var url: String
        public var problem: String?
        public var token: String?

        public init(enabled: Bool, url: String, problem: String?, token: String?) {
            self.enabled = enabled
            self.url = url
            self.problem = problem
            self.token = token
        }
    }

    /// A skill row: its name, what it's for, and whether it's from your vault.
    public nonisolated struct SkillRow: Sendable, Equatable, Identifiable {
        public var name: String
        public var description: String
        public var own: Bool
        public var id: String { name }

        public init(name: String, description: String, own: Bool) {
            self.name = name
            self.description = description
            self.own = own
        }
    }

    /// A coding agent (ACP): its name, the command that starts it, and whether it's on and installed.
    public nonisolated struct CodingAgent: Sendable, Equatable, Identifiable {
        public var name: String
        public var command: String
        public var enabled: Bool
        public var installed: Bool
        public var id: String { name }

        public init(name: String, command: String, enabled: Bool, installed: Bool) {
            self.name = name
            self.command = command
            self.enabled = enabled
            self.installed = installed
        }
    }

    // The assistant.
    /// `trust`: what the task carries from earlier (A2): untrusted text, or a local-only run's findings.
    public var run: @Sendable (_ task: String, _ runID: String, _ agent: String?, _ trust: AgentRunTrust) async -> AsyncStream<AgentEvent>
    public var stop: @Sendable (_ runID: String) async -> Void
    public var undo: @Sendable (_ runID: String) async -> [String]
    /// Runs whose changes can still be undone (D8); set after init.
    public var undoableRuns: @Sendable () async -> Set<String> = { [] }
    public var broker: ApprovalBroker
    public var agents: @Sendable () async -> [AgentProfile]
    /// The agent's recent tool calls (the audit log), newest first.
    public var recentActions: @Sendable () async -> [StoredAgentAction]

    // Agents.
    /// MCP server name → its state ("3 tools", "off", "failed: …").
    public var mcpServers: @Sendable () async -> [String: String]
    public var codingAgents: @Sendable () async -> [CodingAgent]
    public var skills: @Sendable () async -> [SkillRow]
    /// Shares your skills as ~/.agents/skills: what happened, in a sentence.
    public var linkSkills: @Sendable () async -> String
    public var schedules: @Sendable () async -> [ScheduleStatus]
    /// Runs a schedule now: its answer.
    public var runSchedule: @Sendable (_ name: String) async throws -> String
    public var gateway: @Sendable () async -> Gateway

    // Context.
    public var knowledge: @Sendable () async -> KnowledgeStatus
    public var reindex: @Sendable () async -> Void
    public var memoryFacts: @Sendable () async -> [MemoryFact]
    /// Lines waiting in Memory/Review.md.
    public var reviewCount: @Sendable () async -> Int

    public init(
        run: @escaping @Sendable (_ task: String, _ runID: String, _ agent: String?, _ trust: AgentRunTrust) async -> AsyncStream<AgentEvent>,
        stop: @escaping @Sendable (_ runID: String) async -> Void, undo: @escaping @Sendable (_ runID: String) async -> [String],
        broker: ApprovalBroker, agents: @escaping @Sendable () async -> [AgentProfile],
        recentActions: @escaping @Sendable () async -> [StoredAgentAction],
        mcpServers: @escaping @Sendable () async -> [String: String], codingAgents: @escaping @Sendable () async -> [CodingAgent],
        skills: @escaping @Sendable () async -> [SkillRow], linkSkills: @escaping @Sendable () async -> String,
        schedules: @escaping @Sendable () async -> [ScheduleStatus], runSchedule: @escaping @Sendable (_ name: String) async throws -> String,
        gateway: @escaping @Sendable () async -> Gateway, knowledge: @escaping @Sendable () async -> KnowledgeStatus,
        reindex: @escaping @Sendable () async -> Void, memoryFacts: @escaping @Sendable () async -> [MemoryFact],
        reviewCount: @escaping @Sendable () async -> Int
    ) {
        self.run = run
        self.stop = stop
        self.undo = undo
        self.broker = broker
        self.agents = agents
        self.recentActions = recentActions
        self.mcpServers = mcpServers
        self.codingAgents = codingAgents
        self.skills = skills
        self.linkSkills = linkSkills
        self.schedules = schedules
        self.runSchedule = runSchedule
        self.gateway = gateway
        self.knowledge = knowledge
        self.reindex = reindex
        self.memoryFacts = memoryFacts
        self.reviewCount = reviewCount
    }
}
