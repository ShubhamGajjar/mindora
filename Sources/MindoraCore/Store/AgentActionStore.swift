import Foundation
import GRDB

/// One agent call as the audit log keeps it (`agent_action`, M4.1).
public struct StoredAgentAction: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "agent_action"

    public var id: Int64?
    public var runID: String
    public var at: Date
    public var tool: String
    public var risk: String
    /// The call's arguments, compact JSON, at most 4,000 characters.
    public var arguments: String
    /// ran, denied, failed or undone.
    public var outcome: String
    /// The start of the result, or why it was denied or failed; at most 300 characters.
    public var preview: String

    public init(id: Int64? = nil, runID: String, at: Date, tool: String, risk: String, arguments: String, outcome: String, preview: String) {
        self.id = id
        self.runID = runID
        self.at = at
        self.tool = tool
        self.risk = risk
        self.arguments = arguments
        self.outcome = outcome
        self.preview = preview
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension Store {
    static func registerAgentActionMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v18: agent actions") { db in
            try db.create(table: "agent_action") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("runID", .text).notNull()
                t.column("at", .datetime).notNull()
                t.column("tool", .text).notNull()
                t.column("risk", .text).notNull()
                t.column("arguments", .text).notNull()
                t.column("outcome", .text).notNull()
                t.column("preview", .text).notNull()
            }
            try db.create(index: "agent_action_at", on: "agent_action", columns: ["at"])
        }
    }

    /// Keeps one call; returns its row id.
    @discardableResult
    public func recordAgentAction(_ action: AgentAction) async throws -> Int64 {
        let row = StoredAgentAction(
            id: nil, runID: action.runID, at: action.at, tool: action.tool, risk: action.risk.rawValue,
            arguments: String(action.arguments.prefix(4_000)), outcome: action.outcome.rawValue, preview: String(action.preview.prefix(300)))
        return try await writer.write { db in
            var inserted = row
            try inserted.insert(db)
            return inserted.id ?? db.lastInsertedRowID
        }
    }

    /// Marks a call undone; returns it, or nil when there's no such row.
    @discardableResult
    public func markAgentActionUndone(_ id: Int64) async throws -> StoredAgentAction? {
        try await writer.write { db in
            guard var row = try StoredAgentAction.fetchOne(db, key: id) else { return nil }
            row.outcome = AgentAction.Outcome.undone.rawValue
            try row.update(db)
            return row
        }
    }

    /// The newest calls first.
    public func recentAgentActions(limit: Int = 50) async throws -> [StoredAgentAction] {
        try await writer.read { db in
            try StoredAgentAction.order(Column("at").desc, Column("id").desc).limit(max(limit, 1)).fetchAll(db)
        }
    }
}
