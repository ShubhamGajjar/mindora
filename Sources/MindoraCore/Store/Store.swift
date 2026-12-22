import Foundation
import GRDB
import Synchronization

/// A meeting as the database keeps it.
public struct StoredMeeting: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meeting"

    public enum Status: String, Codable, Sendable {
        case recording, transcribed, summarized, failed
    }

    public var id: String
    public var app: String
    public var title: String?
    public var start: Date
    public var duration: Double
    public var status: Status
    /// The meeting's folder for audio and safety copies.
    public var folder: String
    public var notePath: String?
    public var summary: MeetingSummary?
    /// From the calendar event, when there is one (M1.1).
    public var attendees: [String]?
    public var eventID: String?
    /// When it was moved to the Trash (M1.7); deleted for good 30 days later.
    public var trashedAt: Date? = nil
    /// Where an imported meeting came from ("yogurt", "granola"…) and its ID there (M1.7).
    public var source: String? = nil
    public var sourceID: String? = nil
    /// The title is yours (rename_meeting) or the source's: summaries don't replace it.
    public var customTitle: Bool = false

    public init(
        id: String, app: String, title: String? = nil, start: Date, duration: Double = 0, status: Status = .recording,
        folder: String, notePath: String? = nil, summary: MeetingSummary? = nil, attendees: [String]? = nil, eventID: String? = nil,
        source: String? = nil, sourceID: String? = nil
    ) {
        self.source = source
        self.sourceID = sourceID
        self.attendees = attendees
        self.eventID = eventID
        self.id = id
        self.app = app
        self.title = title
        self.start = start
        self.duration = duration
        self.status = status
        self.folder = folder
        self.notePath = notePath
        self.summary = summary
    }
}

/// One transcribed line. Echoes stay in the database, flagged, so a better filter can re-run later.
public struct StoredSegment: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "segment"

    public var id: Int64?
    public var meetingId: String
    public var speaker: Speaker
    public var start: Double
    public var end: Double
    public var text: String
    public var isEcho: Bool
    /// The text as heard, when `text` was rewritten (romanized, M1.3); echoes are judged on it,
    /// so a Me echo and its Them twin match even when only one of them got converted.
    public var raw: String? = nil
    /// The voice it belongs to (M1.4): "S1", "S2"…
    public var speakerLabel: String? = nil
    /// Who said it, once known.
    public var name: String? = nil

    public var segment: TranscriptSegment {
        TranscriptSegment(speaker: speaker, start: start, end: end, text: text, name: name)
    }

    /// The line as heard, for echo matching.
    var heard: TranscriptSegment {
        TranscriptSegment(speaker: speaker, start: start, end: end, text: raw ?? text)
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// A unit of background work that survives relaunches (see `JobQueue`).
public struct StoredJob: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "job"

    public enum State: String, Codable, Sendable {
        case queued, running, done, failed
    }

    public var id: Int64?
    public var kind: String
    public var payload: String
    public var state: State
    public var attempts: Int
    public var runAfter: Date
    public var lastError: String?
    public var createdAt: Date
    public var updatedAt: Date

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// A search result: the line and the meeting it came from.
public struct SearchHit: Sendable, Equatable {
    public var meetingID: String
    public var segment: TranscriptSegment
}

/// Mindora's database, `mindora.db` (PLAN.md §4.4, D4): meetings, their transcript
/// lines with full-text search, and background jobs.
public final class Store: Sendable {
    public let writer: any DatabaseWriter
    /// Encrypts dictated text when set (`useDictationCrypto`).
    let dictationCrypto = Mutex<DictationCryptoBox?>(nil)

    /// Opens, creating it if needed, the database at `url` in WAL mode.
    public convenience init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            // The write-ahead log shrinks back to 8 MB after a checkpoint (Q5): it stayed at its
            // largest size for good.
            try db.execute(sql: "PRAGMA journal_size_limit = 8388608")
            // Freed space is zeroed: a deleted or rewritten row (a dictation sealed in place, a meeting
            // purged from the Trash) doesn't linger in free pages (review fix).
            try db.execute(sql: "PRAGMA secure_delete = ON")
        }
        try self.init(writer: DatabasePool(path: url.path, configuration: configuration))
    }

    /// Deletes what's past its use (Q5: these tables only grew): model usage after 180 days, finished
    /// and failed jobs after 30, detected calls after 180, autocomplete's daily counts and the agent's
    /// audit log after a year.
    /// Returns how many rows went.
    @discardableResult
    public func pruneHistory(now: Date = Date()) async throws -> Int {
        let day: TimeInterval = 86_400
        let statsCutoff = AutocompleteStatsDelta.day(of: now.addingTimeInterval(-365 * day))
        return try await writer.write { db in
            var removed = 0
            try db.execute(sql: "DELETE FROM usage WHERE at < ?", arguments: [now.addingTimeInterval(-180 * day)])
            removed += db.changesCount
            try db.execute(sql: "DELETE FROM job WHERE state IN ('done', 'failed') AND updatedAt < ?", arguments: [now.addingTimeInterval(-30 * day)])
            removed += db.changesCount
            try db.execute(sql: "DELETE FROM call WHERE started < ?", arguments: [now.addingTimeInterval(-180 * day)])
            removed += db.changesCount
            try db.execute(sql: "DELETE FROM autocomplete_stats WHERE day < ?", arguments: [statsCutoff])
            removed += db.changesCount
            try db.execute(sql: "DELETE FROM agent_action WHERE at < ?", arguments: [now.addingTimeInterval(-365 * day)])
            removed += db.changesCount
            return removed
        }
    }

    /// An in-memory database, for tests.
    public static func inMemory() throws -> Store {
        try Store(writer: DatabaseQueue())
    }

    public init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// Every schema change is a new, append-only migration.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1: meetings, segments, jobs") { db in
            try db.create(table: "meeting") { t in
                t.primaryKey("id", .text)
                t.column("app", .text).notNull()
                t.column("title", .text)
                t.column("start", .datetime).notNull().indexed()
                t.column("duration", .double).notNull().defaults(to: 0)
                t.column("status", .text).notNull()
                t.column("folder", .text).notNull()
                t.column("notePath", .text)
                t.column("summary", .jsonText)
            }
            try db.create(table: "segment") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("meeting", onDelete: .cascade).notNull()
                t.column("speaker", .text).notNull()
                t.column("start", .double).notNull()
                t.column("end", .double).notNull()
                t.column("text", .text).notNull()
                t.column("isEcho", .boolean).notNull().defaults(to: false)
            }
            try db.create(virtualTable: "segment_ft", using: FTS5()) { t in
                t.synchronize(withTable: "segment")
                t.tokenizer = .unicode61()
                t.column("text")
            }
            try db.create(table: "job") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("kind", .text).notNull()
                t.column("payload", .text).notNull()
                t.column("state", .text).notNull().indexed()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("runAfter", .datetime).notNull()
                t.column("lastError", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
        }
        registerUsageMigration(&migrator)
        registerCallMigration(&migrator)
        migrator.registerMigration("v4: segment text as heard") { db in
            try db.alter(table: "segment") { t in t.add(column: "raw", .text) }
        }
        registerPeopleMigration(&migrator)
        registerSlideMigration(&migrator)
        registerMemoryMigration(&migrator)
        registerTrashMigration(&migrator)
        registerDictationMigration(&migrator)
        registerFolderMigration(&migrator)
        registerAutocompleteStatsMigration(&migrator)
        registerTypingHistoryMigration(&migrator)
        registerSpellingStatsMigration(&migrator)
        migrator.registerMigration("v15: named speakers index") { db in
            // The library lists each meeting's named voices on every reload (Q3): this index holds
            // just those lines, so the query no longer reads the whole transcript table.
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS segment_named_speakers ON segment(meetingId, name, start)
                WHERE name IS NOT NULL AND isEcho = 0 AND speaker = 'them'
                """)
        }
        registerSealedDictationMigration(&migrator)
        registerTakenStatsMigration(&migrator)
        registerAgentActionMigration(&migrator)
        registerKnowledgeMigration(&migrator)
        registerScheduleMigration(&migrator)
        registerAssistantChatMigration(&migrator)
        registerStatisticsMigration(&migrator)
        // Model quality (MQ1–MQ5), `v23-mq: …`.
        registerMeetingSeriesMigration(&migrator)
        registerDictationEditMigration(&migrator)
        return migrator
    }

    // MARK: Meetings

    public func save(_ meeting: StoredMeeting) async throws {
        try await writer.write { try meeting.save($0) }
    }

    /// Changes one meeting in a single transaction, starting from its row as it is now (Q2). A copy
    /// read before a long wait (a transcription, a model's summary, a note write) and saved whole
    /// would undo a rename, a trash or a tick made meanwhile, and bring back a deleted row. Nothing
    /// happens when the row is gone. Returns the row as saved.
    @discardableResult
    public func updateMeeting(id: String, _ change: @escaping @Sendable (inout StoredMeeting) throws -> Void) async throws -> StoredMeeting? {
        try await writer.write { db in
            guard var meeting = try StoredMeeting.fetchOne(db, key: id) else { return nil }
            try change(&meeting)
            try meeting.update(db)
            return meeting
        }
    }

    public func meeting(id: String) async throws -> StoredMeeting? {
        try await writer.read { try StoredMeeting.fetchOne($0, key: id) }
    }

    /// Newest first, Trash left out.
    public func recentMeetings(limit: Int = 50, before: Date? = nil) async throws -> [StoredMeeting] {
        try await writer.read { db in
            var request = StoredMeeting.filter(Column("trashedAt") == nil)
            if let before { request = request.filter(Column("start") < before) }
            return try request.order(Column("start").desc).limit(limit).fetchAll(db)
        }
    }

    /// Meetings in one state, oldest first: `.recording` ones at launch were interrupted.
    public func meetings(status: StoredMeeting.Status) async throws -> [StoredMeeting] {
        try await writer.read { db in
            try StoredMeeting.filter(Column("status") == status.rawValue).order(Column("start")).fetchAll(db)
        }
    }

    /// Removes the meeting and, through the foreign key, its segments.
    public func deleteMeeting(id: String) async throws {
        _ = try await writer.write { try StoredMeeting.deleteOne($0, key: id) }
    }

    // MARK: Segments

    @discardableResult
    public func append(_ segment: TranscriptSegment, to meetingID: String, isEcho: Bool = false) async throws -> StoredSegment {
        try await writer.write { db in
            var row = StoredSegment(
                id: nil, meetingId: meetingID, speaker: segment.speaker, start: segment.start, end: segment.end,
                text: segment.text, isEcho: isEcho)
            try row.insert(db)
            return row
        }
    }

    /// Replaces all of a meeting's lines in one transaction, so an interrupted write leaves
    /// either the old lines or every new one (the after-call transcription, M1.3).
    public func replaceSegments(of meetingID: String, with segments: [TranscriptSegment]) async throws {
        try await writer.write { db in
            try StoredSegment.filter(Column("meetingId") == meetingID).deleteAll(db)
            for segment in segments {
                var row = StoredSegment(
                    id: nil, meetingId: meetingID, speaker: segment.speaker, start: segment.start, end: segment.end,
                    text: segment.text, isEcho: false)
                row.name = segment.name
                try row.insert(db)
            }
        }
    }

    /// A meeting's stored rows (with their IDs) in time order, echoes left out.
    public func storedSegments(of meetingID: String) async throws -> [StoredSegment] {
        try await writer.read { db in
            try StoredSegment.filter(Column("meetingId") == meetingID).filter(Column("isEcho") == false)
                .order(Column("start"), Column("speaker")).fetchAll(db)
        }
    }

    /// Rewrites one line's text, keeping the first text as heard (the search index follows).
    public func updateText(ofSegment id: Int64, to text: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE segment SET raw = COALESCE(raw, text), text = ? WHERE id = ?", arguments: [text, id])
        }
    }

    /// A meeting's lines in time order; echoes only when asked for.
    public func segments(of meetingID: String, includingEchoes: Bool = false) async throws -> [TranscriptSegment] {
        try await writer.read { db in
            var request = StoredSegment.filter(Column("meetingId") == meetingID)
            if !includingEchoes {
                request = request.filter(Column("isEcho") == false)
            }
            return try request.order(Column("start"), Column("speaker")).fetchAll(db).map(\.segment)
        }
    }

    /// Re-runs `filter` over all of a meeting's lines and stores the result in `isEcho`.
    public func markEchoes(of meetingID: String, using filter: EchoFilter = EchoFilter()) async throws {
        try await writer.write { db in
            let rows = try StoredSegment.filter(Column("meetingId") == meetingID).fetchAll(db)
            let them = rows.filter { $0.speaker == .them }.map(\.heard)
            for var row in rows {
                let echo = filter.isEcho(row.heard, against: them)
                if row.isEcho != echo {
                    row.isEcho = echo
                    try row.update(db)
                }
            }
        }
    }

    /// Lines whose words start with every word of `query`, best match first. Echoes are left out.
    public func search(_ query: String, limit: Int = 50) async throws -> [SearchHit] {
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: query) else { return [] }
        return try await writer.read { db in
            let rows = try StoredSegment.fetchAll(
                db,
                sql: """
                    SELECT segment.* FROM segment
                    JOIN segment_ft ON segment_ft.rowid = segment.id AND segment_ft MATCH ?
                    JOIN meeting ON meeting.id = segment.meetingId AND meeting.trashedAt IS NULL
                    WHERE segment.isEcho = 0
                    ORDER BY rank LIMIT ?
                    """,
                arguments: [pattern, limit])
            return rows.map { SearchHit(meetingID: $0.meetingId, segment: $0.segment) }
        }
    }
}
