import Foundation
import GRDB

/// One model call, as the usage log keeps it.
public struct UsageRecord: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "usage"

    public var id: Int64?
    public var at: Date
    public var provider: String
    public var model: String
    public var purpose: String
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var durationMs: Int
    public var ok: Bool
    public var error: String?

    public init(
        at: Date, provider: String, model: String, purpose: String, inputTokens: Int?, outputTokens: Int?,
        durationMs: Int, ok: Bool, error: String?
    ) {
        self.at = at
        self.provider = provider
        self.model = model
        self.purpose = purpose
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.durationMs = durationMs
        self.ok = ok
        self.error = error
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// Calls and tokens per provider and model over a period.
public struct UsageTotal: Codable, Sendable, Equatable {
    public var provider: String
    public var model: String
    public var calls: Int
    public var failures: Int
    public var inputTokens: Int
    public var outputTokens: Int
}

extension Store {
    static func registerUsageMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v2: usage log") { db in
            try db.create(table: "usage") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("at", .datetime).notNull().indexed()
                t.column("provider", .text).notNull()
                t.column("model", .text).notNull()
                t.column("purpose", .text).notNull()
                t.column("inputTokens", .integer)
                t.column("outputTokens", .integer)
                t.column("durationMs", .integer).notNull()
                t.column("ok", .boolean).notNull()
                t.column("error", .text)
            }
        }
    }

    public func recordUsage(_ record: UsageRecord) async throws {
        try await writer.write { db in
            var record = record
            try record.insert(db)
        }
    }

    /// Totals since `date`, busiest first.
    public func usageTotals(since date: Date) async throws -> [UsageTotal] {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT provider, model, COUNT(*) AS calls, SUM(CASE WHEN ok THEN 0 ELSE 1 END) AS failures,
                           COALESCE(SUM(inputTokens), 0) AS inputTokens, COALESCE(SUM(outputTokens), 0) AS outputTokens
                    FROM usage WHERE at >= ? GROUP BY provider, model ORDER BY calls DESC, provider, model
                    """,
                arguments: [date]
            ).map { row in
                UsageTotal(
                    provider: row["provider"], model: row["model"], calls: row["calls"], failures: row["failures"],
                    inputTokens: row["inputTokens"], outputTokens: row["outputTokens"])
            }
        }
    }
}
