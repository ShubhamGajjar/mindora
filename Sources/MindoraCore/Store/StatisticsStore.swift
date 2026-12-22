import Foundation
import GRDB
import Synchronization

/// One day's count of one thing (`stat_counter`, B4): counts only, never text. Dictation's
/// history is purged after 30 days and keeps its text sealed; these counts stay, so Today ›
/// Statistics can sum any range without opening a word anyone said.
public struct StatCounter: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "stat_counter"

    /// The local day, "2026-12-20".
    public var day: String
    /// "dictation.words", "dictation.words.Hinglish", "meetings.questions", "assistant.runs"…
    public var name: String
    public var count: Int

    public init(day: String, name: String, count: Int) {
        self.day = day
        self.name = name
        self.count = count
    }
}

/// The names Mindora counts under (B4).
public enum StatName {
    public static let dictationSessions = "dictation.sessions"
    public static let dictationWords = "dictation.words"
    /// Milliseconds of speech, for words a minute.
    public static let dictationSpeechMs = "dictation.speechMs"
    /// Words in one language: "dictation.words.Hinglish".
    public static func dictationWords(in language: String) -> String { "\(dictationWords).\(language)" }
    public static let meetingQuestions = "meetings.questions"
    public static let assistantRuns = "assistant.runs"
    public static let assistantApprovals = "assistant.approvals"
    public static let assistantAlwaysAllow = "assistant.alwaysAllow"
}

/// A meeting's day and length, for Statistics (no titles, no words).
public struct MeetingTally: Sendable, Equatable {
    public var start: Date
    public var duration: TimeInterval
}

/// An agent call's day and how it ended, for Statistics.
public struct ActionTally: Sendable, Equatable {
    public var at: Date
    public var outcome: String
}

/// A model call's day, where it ran, what for and how long it took, for Statistics.
public struct ModelCallTally: Sendable, Equatable {
    public var at: Date
    public var provider: String
    public var model: String
    public var purpose: String
    public var durationMs: Int
    public var ok: Bool
}

extension Store {
    static func registerStatisticsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v22: statistics") { db in
            try db.alter(table: "dictation") { t in
                t.add(column: "language", .text)
            }
            try db.create(table: "stat_counter") { t in
                t.column("day", .text).notNull()
                t.column("name", .text).notNull()
                t.column("count", .integer).notNull().defaults(to: 0)
                t.primaryKey(["day", "name"])
            }
            // The dictations kept from before counting began: counted once, later, when their key
            // can open them (`backfillDictationCounts`). Counts never hold anything but numbers.
            try db.create(table: "stat_meta") { t in
                t.primaryKey("key", .text)
                t.column("value", .integer).notNull()
            }
            try db.execute(sql: "INSERT INTO stat_meta (key, value) SELECT 'dictationBackfillMaxID', COALESCE(MAX(id), 0) FROM dictation")
        }
    }

    /// Adds `amount` to today's count of `name`.
    public func countStat(_ name: String, by amount: Int = 1, at date: Date = Date(), calendar: Calendar = .statsDays) async throws {
        guard amount != 0 else { return }
        let day = AutocompleteStatsDelta.day(of: date, calendar: calendar)
        try await writer.write { db in
            try Self.count(db, name: name, amount: amount, day: day)
        }
    }

    /// Adds to a count inside a write that's already open.
    static func count(_ db: Database, name: String, amount: Int, day: String) throws {
        try db.execute(
            sql: """
                INSERT INTO stat_counter (day, name, count) VALUES (?, ?, ?)
                ON CONFLICT(day, name) DO UPDATE SET count = count + excluded.count
                """,
            arguments: [day, name, amount])
    }

    /// The dictations kept from before v22, counted once into `stat_counter` so the week and
    /// Statistics don't start empty (B3 review). Only rows that existed when counting began, each
    /// opened in memory to count its words. All or nothing: if one can't be opened yet (the key
    /// isn't readable), nothing is counted and it's tried again next launch. Returns how many
    /// were counted; 0 once done.
    @discardableResult
    public func backfillDictationCounts() async throws -> Int {
        let crypto = dictationCrypto.withLock { $0?.crypto }
        let pending: (maxID: Int64, rows: [StoredDictation])? = try await writer.read { db in
            guard let maxID = try Int64.fetchOne(db, sql: "SELECT value FROM stat_meta WHERE key = 'dictationBackfillMaxID'") else { return nil }
            // Only dictations with speech: the local API's test inserts had none. Command-mode rows
            // from before can't be told apart and are counted (B5 review: said in B-plan).
            return (maxID, try StoredDictation.filter(Column("id") <= maxID && Column("speech") > 0).fetchAll(db))
        }
        guard let pending else { return 0 }
        var opened: [StoredDictation] = []
        for var row in pending.rows {
            if let sealed = row.sealed {
                guard let text = crypto.flatMap({ try? $0.open(sealed) }).flatMap({ String(data: $0, encoding: .utf8) }) else { return 0 }
                row.text = text
            }
            opened.append(row)
        }
        let rows = opened
        return try await writer.write { db in
            for row in rows { try Self.countDictation(db, row) }
            try db.execute(sql: "DELETE FROM stat_meta WHERE key = 'dictationBackfillMaxID'")
            return rows.count
        }
    }

    /// Per-day sums of `name` from `day` on: "2026-12-20" → 640.
    public func statTotals(_ name: String, from day: String) async throws -> [String: Int] {
        try await writer.read { db in
            let rows = try StatCounter.filter(Column("name") == name && Column("day") >= day).fetchAll(db)
            return Dictionary(rows.map { ($0.day, $0.count) }, uniquingKeysWith: +)
        }
    }

    /// Every count from `day` on (nil: all of them), oldest first.
    public func statCounters(from day: String?) async throws -> [StatCounter] {
        try await writer.read { db in
            var request = StatCounter.order(Column("day"), Column("name"))
            if let day { request = request.filter(Column("day") >= day) }
            return try request.fetchAll(db)
        }
    }

    /// Meetings that started since `date` (nil: all), recordings in progress left out.
    public func meetingTallies(since date: Date?) async throws -> [MeetingTally] {
        try await writer.read { db in
            var sql = "SELECT start, duration FROM meeting WHERE status != 'recording' AND trashedAt IS NULL"
            var arguments: StatementArguments = []
            if let date {
                sql += " AND start >= ?"
                arguments = [date]
            }
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { MeetingTally(start: $0["start"], duration: $0["duration"]) }
        }
    }

    /// Agent calls since `date` (nil: all): when, and ran, denied, failed or undone.
    public func actionTallies(since date: Date?) async throws -> [ActionTally] {
        try await writer.read { db in
            var sql = "SELECT at, outcome FROM agent_action"
            var arguments: StatementArguments = []
            if let date {
                sql += " WHERE at >= ?"
                arguments = [date]
            }
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { ActionTally(at: $0["at"], outcome: $0["outcome"]) }
        }
    }

    /// Model calls since `date` (nil: all), without their errors.
    public func modelCallTallies(since date: Date?) async throws -> [ModelCallTally] {
        try await writer.read { db in
            var sql = "SELECT at, provider, model, purpose, durationMs, ok FROM usage"
            var arguments: StatementArguments = []
            if let date {
                sql += " WHERE at >= ?"
                arguments = [date]
            }
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map {
                ModelCallTally(at: $0["at"], provider: $0["provider"], model: $0["model"], purpose: $0["purpose"], durationMs: $0["durationMs"], ok: $0["ok"])
            }
        }
    }

    /// Forgets a feature's counts (Reset statistics…): the counters under `prefix`, and for
    /// autocomplete its daily rows. Meetings, actions and model calls are records, not counts: their
    /// statistics start again from `resetAt` instead (`StatisticsResets`).
    public func clearStatCounters(prefix: String) async throws {
        try await writer.write { db in
            _ = try StatCounter.filter(Column("name").like("\(prefix)%")).deleteAll(db)
            if prefix == "autocomplete" {
                _ = try AutocompleteStatsRow.deleteAll(db)
            }
        }
    }
}

/// A rough guess at a dictation's language from its words (B4), for "words by language". Mixed
/// and Automatic don't say which language you spoke, so: Devanagari is Hindi, Gujarati script is
/// Gujarati, and Roman text with common Hindi or Gujarati words is Hinglish or Gujlish; anything
/// else is English. A chosen language is taken as said.
public enum LanguageGuess {
    static let gujaratiWords: Set<String> = [
        "che", "chhe", "chhu", "chu", "mane", "tame", "tamne", "joiye", "joie", "sudhi", "nathi", "kem", "shu", "su", "hu", "maru", "taru",
        "pan", "etle", "karvanu", "jaiye", "aavje", "thai", "gayu", "rahyo",
    ]
    static let hindiWords: Set<String> = [
        "hai", "hain", "ko", "ki", "ka", "ke", "nahi", "nahin", "kya", "kyun", "main", "mein", "hum", "aap", "tum", "karunga", "karenge",
        "karte", "karo", "kal", "aaj", "abhi", "baje", "baat", "thoda", "accha", "acha", "theek", "kaise", "kab", "kahan", "raha", "rahe",
        "gaya", "wala", "wali", "bhi", "sab",
    ]

    /// - Parameter spoken: the languages you speak; with others besides English and the Indian
    ///   ones, an unmatched sentence stays "Automatic" rather than "English" (B7 review).
    public static func label(for text: String, configured: String, spoken: [String] = ["en", "hi", "gu"]) -> String {
        guard configured == "Mixed" || configured == "Automatic" else { return configured }
        let other = DictationLanguages.hasOtherLanguages(spoken)
        if text.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) { return "Hindi" }
        if text.unicodeScalars.contains(where: { (0x0A80...0x0AFF).contains($0.value) }) { return "Gujarati" }
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard !words.isEmpty else { return other ? configured : "English" }
        let gujarati = words.filter(gujaratiWords.contains).count
        let hindi = words.filter(hindiWords.contains).count
        // One borrowed word doesn't make a sentence Hinglish: at least two, or a sixth of the words.
        let threshold = max(2, words.count / 6)
        if gujarati >= threshold, gujarati >= hindi { return "Gujlish" }
        if hindi >= threshold { return "Hinglish" }
        return other ? configured : "English"
    }
}
