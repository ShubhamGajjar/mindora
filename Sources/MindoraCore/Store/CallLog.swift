import Foundation
import GRDB

/// Every call Mindora noticed and what happened, so detection can be measured against
/// M1.1's target (Teams, Meet and Zoom found in at least 95% of calls).
public struct CallRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "call"

    public enum Outcome: String, Codable, Sendable {
        /// Waiting for your answer.
        case asked
        /// A rule said to record, but recording hasn't started (yet): already recording, or stopped at a permission.
        case notRecorded
        case recorded
        case dismissed
        /// You chose never to record this app.
        case never
        /// A rule said not to ask.
        case ignored
    }

    public var id: String
    public var app: String
    public var bundleID: String
    public var title: String
    public var eventID: String?
    public var started: Date
    public var ended: Date?
    public var outcome: Outcome
    public var meetingID: String?

    public init(_ call: DetectedCall, outcome: Outcome) {
        id = call.id
        app = call.app.id
        bundleID = call.bundleID
        title = call.title
        eventID = call.event?.id
        started = call.started
        self.outcome = outcome
    }
}

extension Store {
    static func registerCallMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v3: calls, meeting attendees") { db in
            try db.create(table: "call") { t in
                t.primaryKey("id", .text)
                t.column("app", .text).notNull()
                t.column("bundleID", .text).notNull()
                t.column("title", .text).notNull()
                t.column("eventID", .text)
                t.column("started", .datetime).notNull().indexed()
                t.column("ended", .datetime)
                t.column("outcome", .text).notNull()
                t.column("meetingID", .text)
            }
            try db.alter(table: "meeting") { t in
                t.add(column: "attendees", .text)
                t.add(column: "eventID", .text)
            }
        }
    }

    public func saveCall(_ record: CallRecord) async throws {
        try await writer.write { db in try record.save(db) }
    }

    public func call(id: String) async throws -> CallRecord? {
        try await writer.read { db in try CallRecord.fetchOne(db, key: id) }
    }

    public func recentCalls(limit: Int = 50) async throws -> [CallRecord] {
        try await writer.read { db in
            try CallRecord.order(Column("started").desc).limit(limit).fetchAll(db)
        }
    }
}
