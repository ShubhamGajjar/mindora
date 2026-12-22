import Foundation
import GRDB
import Synchronization

/// One dictation as heard, as typed and as you kept it (MQ5), sealed with the dictation key and
/// purged with the dictation after 30 days (`dictation_edit`, deleted with its `dictation` row).
/// Never stored without the key.
public struct StoredDictationEdit: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "dictation_edit"

    public var dictationId: Int64
    public var created: Date
    public var category: AppCategory
    /// The language label ("Hinglish").
    public var language: String?
    public var heard: Data
    public var typed: Data
    public var kept: Data
    /// Words typed and words you changed (also counted, MQ1).
    public var words: Int
    public var changed: Int
}

/// A dictation pair, opened in memory for MQ5's style card, examples and rules.
public struct DictationPair: Sendable, Equatable {
    public var dictationID: Int64
    public var created: Date
    public var category: AppCategory
    public var language: String?
    public var heard: String
    public var typed: String
    public var kept: String

    public init(dictationID: Int64, created: Date, category: AppCategory, language: String?, heard: String, typed: String, kept: String) {
        self.dictationID = dictationID
        self.created = created
        self.category = category
        self.language = language
        self.heard = heard
        self.typed = typed
        self.kept = kept
    }
}

extension Store {
    static func registerDictationEditMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v23-mq: dictation edits") { db in
            try db.create(table: "dictation_edit") { t in
                t.primaryKey("dictationId", .integer).references("dictation", onDelete: .cascade)
                t.column("created", .datetime).notNull().indexed()
                t.column("category", .text).notNull()
                t.column("language", .text)
                t.column("heard", .blob).notNull()
                t.column("typed", .blob).notNull()
                t.column("kept", .blob).notNull()
                t.column("words", .integer).notNull().defaults(to: 0)
                t.column("changed", .integer).notNull().defaults(to: 0)
            }
        }
    }

    /// Whether dictated text is sealed now (the key is set).
    public var sealsDictations: Bool { dictationCrypto.withLock { $0 != nil } }

    /// Keeps a dictation's heard, typed and kept text, sealed. False, keeping nothing, without the
    /// dictation key or when the dictation is gone.
    @discardableResult
    public func saveDictationEdit(
        dictationID: Int64, category: AppCategory, language: String?, heard: String, typed: String, kept: String, words: Int, changed: Int,
        at date: Date = Date()
    ) async throws -> Bool {
        guard let crypto = dictationCrypto.withLock({ $0?.crypto }) else { return false }
        let row = StoredDictationEdit(
            dictationId: dictationID, created: date, category: category, language: language, heard: try crypto.seal(Data(heard.utf8)),
            typed: try crypto.seal(Data(typed.utf8)), kept: try crypto.seal(Data(kept.utf8)), words: words, changed: changed)
        return try await writer.write { db in
            guard try StoredDictation.exists(db, key: dictationID) else { return false }
            try row.save(db)
            return true
        }
    }

    /// The kept pairs, newest first, opened in memory; one that can't be opened (another key) is left out.
    public func dictationPairs(limit: Int = 2_000) async throws -> [DictationPair] {
        guard let crypto = dictationCrypto.withLock({ $0?.crypto }) else { return [] }
        let rows = try await writer.read { db in
            try StoredDictationEdit.order(Column("created").desc).limit(limit).fetchAll(db)
        }
        return rows.compactMap { row in
            func open(_ data: Data) -> String? { (try? crypto.open(data)).flatMap { String(data: $0, encoding: .utf8) } }
            guard let heard = open(row.heard), let typed = open(row.typed), let kept = open(row.kept) else { return nil }
            return DictationPair(
                dictationID: row.dictationId, created: row.created, category: row.category, language: row.language, heard: heard, typed: typed, kept: kept)
        }
    }

    /// How many pairs are kept, by category (no text).
    public func dictationPairCounts() async throws -> [AppCategory: Int] {
        try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT category, COUNT(*) AS n FROM dictation_edit GROUP BY category")
            var counts: [AppCategory: Int] = [:]
            for row in rows {
                if let category = AppCategory(rawValue: row["category"]) { counts[category] = row["n"] }
            }
            return counts
        }
    }

    /// Forgets every kept pair (deleting dictation history does this through the foreign key).
    public func deleteDictationEdits() async throws {
        _ = try await writer.write { try StoredDictationEdit.deleteAll($0) }
    }
}
