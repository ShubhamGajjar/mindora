import Foundation
import GRDB

/// Counts to add for one app on one day (M3.3). Counts only: what was suggested or typed is
/// never stored.
public struct AutocompleteStatsDelta: Sendable, Equatable {
    /// "2026-12-17", the local calendar day.
    public var day: String
    /// "" when the app is unknown.
    public var bundleID: String
    public var shown: Int
    public var accepted: Int
    public var words: Int
    public var characters: Int
    /// Spelling fixes shown and taken (M3.3b).
    public var fixesOffered: Int
    public var fixesAccepted: Int
    /// Suggestions taken at least in part: once per suggestion, where `accepted` counts every Tab
    /// (M3.10 review fix: their ratio to `shown` went past 100%).
    public var taken: Int

    public init(
        day: String, bundleID: String, shown: Int = 0, accepted: Int = 0, words: Int = 0, characters: Int = 0, fixesOffered: Int = 0,
        fixesAccepted: Int = 0, taken: Int = 0
    ) {
        self.day = day
        self.bundleID = bundleID
        self.shown = shown
        self.accepted = accepted
        self.words = words
        self.characters = characters
        self.fixesOffered = fixesOffered
        self.fixesAccepted = fixesAccepted
        self.taken = taken
    }

    public var isEmpty: Bool {
        shown == 0 && accepted == 0 && words == 0 && characters == 0 && fixesOffered == 0 && fixesAccepted == 0 && taken == 0
    }

    /// The local day of `date`, as stored.
    public static func day(of date: Date, calendar: Calendar = .statsDays) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// One app's counts for one day, as stored (`autocomplete_stats`), for M3.10's charts.
public struct AutocompleteStatsRow: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "autocomplete_stats"

    public var day: String
    public var bundleID: String
    public var shown: Int
    public var accepted: Int
    public var words: Int
    public var characters: Int
    public var fixesOffered: Int
    public var fixesAccepted: Int
    /// Suggestions taken (once each); 0 on days from before it was counted (v17).
    public var taken: Int = 0
}

/// Where autocomplete's counts go (the store; a fake in tests).
public protocol AutocompleteStatsRecording: Sendable {
    func recordAutocomplete(_ deltas: [AutocompleteStatsDelta]) async throws
}

extension Store: AutocompleteStatsRecording {
    static func registerAutocompleteStatsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v12: autocomplete stats") { db in
            try db.create(table: "autocomplete_stats") { t in
                t.column("day", .text).notNull()
                t.column("bundleID", .text).notNull()
                t.column("shown", .integer).notNull().defaults(to: 0)
                t.column("accepted", .integer).notNull().defaults(to: 0)
                t.column("words", .integer).notNull().defaults(to: 0)
                t.column("characters", .integer).notNull().defaults(to: 0)
                t.primaryKey(["day", "bundleID"])
            }
        }
    }

    /// M3.3b: spelling fix counts.
    static func registerSpellingStatsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v14: spelling fix counts") { db in
            try db.alter(table: "autocomplete_stats") { t in
                t.add(column: "fixesOffered", .integer).notNull().defaults(to: 0)
                t.add(column: "fixesAccepted", .integer).notNull().defaults(to: 0)
            }
        }
    }

    /// M3.10 review: suggestions taken, counted once each.
    static func registerTakenStatsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v17: suggestions taken") { db in
            try db.alter(table: "autocomplete_stats") { t in t.add(column: "taken", .integer).notNull().defaults(to: 0) }
        }
    }

    /// Adds each delta to its day and app's counts.
    public func recordAutocomplete(_ deltas: [AutocompleteStatsDelta]) async throws {
        let deltas = deltas.filter { !$0.isEmpty }
        guard !deltas.isEmpty else { return }
        try await writer.write { db in
            for delta in deltas {
                try db.execute(
                    sql: """
                        INSERT INTO autocomplete_stats (day, bundleID, shown, accepted, words, characters, fixesOffered, fixesAccepted, taken)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(day, bundleID) DO UPDATE SET
                          shown = shown + excluded.shown, accepted = accepted + excluded.accepted,
                          words = words + excluded.words, characters = characters + excluded.characters,
                          fixesOffered = fixesOffered + excluded.fixesOffered, fixesAccepted = fixesAccepted + excluded.fixesAccepted,
                          taken = taken + excluded.taken
                        """,
                    arguments: [
                        delta.day, delta.bundleID, delta.shown, delta.accepted, delta.words, delta.characters, delta.fixesOffered,
                        delta.fixesAccepted, delta.taken,
                    ])
            }
        }
    }

    /// Rows from the last `days` days (today included), oldest first.
    public func autocompleteStats(days: Int, now: Date = Date(), calendar: Calendar = .statsDays) async throws -> [AutocompleteStatsRow] {
        let start = calendar.date(byAdding: .day, value: -(max(days, 1) - 1), to: now) ?? now
        let first = AutocompleteStatsDelta.day(of: start, calendar: calendar)
        return try await writer.read { db in
            try AutocompleteStatsRow.filter(Column("day") >= first).order(Column("day"), Column("bundleID")).fetchAll(db)
        }
    }
}
