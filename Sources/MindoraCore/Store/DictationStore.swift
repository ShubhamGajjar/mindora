import Foundation
import GRDB
import Synchronization

/// One dictation, kept 30 days (M2.1): for history, Copy, and seeing what works in which app.
public struct StoredDictation: Codable, Sendable, Equatable, Identifiable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "dictation"

    public var id: Int64?
    public var created: Date
    public var bundleID: String?
    public var appName: String?
    public var text: String
    /// How it went in; nil when it went to the clipboard instead.
    public var method: InsertionMethod?
    /// Why it's on the clipboard, when it is.
    public var note: String?
    /// Seconds of speech.
    public var speech: Double
    /// Milliseconds from letting go of the key to the text being in.
    public var latency: Int?
    /// The text, encrypted at rest (Q-leftover): `text` is stored empty then, and filled in again
    /// when it's read back with the key.
    public var sealed: Data?
    /// The language it was said in, as Mindora names it ("Hinglish"); nil from before v22 (B4).
    public var language: String?

    public init(
        id: Int64? = nil, created: Date = Date(), bundleID: String? = nil, appName: String? = nil, text: String,
        method: InsertionMethod? = nil, note: String? = nil, speech: Double = 0, latency: Int? = nil, sealed: Data? = nil,
        language: String? = nil
    ) {
        self.id = id
        self.created = created
        self.bundleID = bundleID
        self.appName = appName
        self.text = text
        self.method = method
        self.note = note
        self.speech = speech
        self.latency = latency
        self.sealed = sealed
        self.language = language
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension Store {
    static func registerDictationMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v10: dictation history") { db in
            try db.create(table: "dictation") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("created", .datetime).notNull().indexed()
                t.column("bundleID", .text)
                t.column("appName", .text)
                t.column("text", .text).notNull()
                t.column("method", .text)
                t.column("note", .text)
                t.column("speech", .double).notNull()
                t.column("latency", .integer)
            }
        }
    }

    /// After v15: the encrypted text column (Q-leftover).
    static func registerSealedDictationMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v16: sealed dictation text") { db in
            try db.alter(table: "dictation") { t in t.add(column: "sealed", .blob) }
        }
    }

    /// Encrypts dictated text from now on, like typed text (the key lives in the Keychain, in the
    /// app). Set once at launch; without it (tests, no Keychain) text is stored as before.
    public func useDictationCrypto(_ crypto: any TypingHistoryCrypting) {
        dictationCrypto.withLock { $0 = DictationCryptoBox(crypto: crypto) }
    }

    /// Encrypts dictations stored before encryption. Returns how many.
    @discardableResult
    public func sealPlainDictations() async throws -> Int {
        guard let crypto = dictationCrypto.withLock({ $0?.crypto }) else { return 0 }
        let sealed = try await writer.write { db in
            let plain = try StoredDictation.filter(Column("sealed") == nil && Column("text") != "").fetchAll(db)
            for var row in plain {
                row.sealed = try crypto.seal(Data(row.text.utf8))
                row.text = ""
                try row.update(db)
            }
            return plain.count
        }
        if sealed > 0 { await compact() }
        return sealed
    }

    /// Rewrites the database without its free pages and truncates the write-ahead log: plain text
    /// sealed in place, or deleted before secure deletes were on, still sat there (review fix).
    /// Best effort: a reader holding the log open only delays the truncation.
    public func compact() async {
        try? await writer.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM")
            _ = try? db.checkpoint(.truncate)
        }
    }

    /// - Parameter counting: whether it counts toward Today › Statistics (B4): dictation and voice
    ///   notes do; command mode's rewrites and the local API's test inserts don't.
    @discardableResult
    public func saveDictation(_ dictation: StoredDictation, counting: Bool = true) async throws -> StoredDictation {
        let crypto = dictationCrypto.withLock { $0?.crypto }
        let stored = try await writer.write { db in
            var row = dictation
            if let crypto {
                row.sealed = try crypto.seal(Data(dictation.text.utf8))
                row.text = ""
            }
            try row.insert(db)
            if counting { try Self.countDictation(db, dictation) }
            return row
        }
        var returned = stored
        returned.text = dictation.text
        returned.sealed = nil
        return returned
    }

    /// Today › Statistics' counts for one dictation (B4): words, a session, seconds of speech and
    /// words in its language. Never the text, and nothing for a password field.
    static func countDictation(_ db: Database, _ dictation: StoredDictation, calendar: Calendar = .statsDays) throws {
        guard dictation.note != "password field" else { return }
        let words = dictation.text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        guard words > 0 else { return }
        let day = AutocompleteStatsDelta.day(of: dictation.created, calendar: calendar)
        try count(db, name: StatName.dictationSessions, amount: 1, day: day)
        try count(db, name: StatName.dictationWords, amount: words, day: day)
        try count(db, name: StatName.dictationSpeechMs, amount: Int((dictation.speech * 1_000).rounded()), day: day)
        if let language = dictation.language {
            try count(db, name: StatName.dictationWords(in: language), amount: words, day: day)
        }
    }

    /// Newest first.
    public func recentDictations(limit: Int = 50) async throws -> [StoredDictation] {
        let rows = try await writer.read { db in
            try StoredDictation.order(Column("created").desc).limit(limit).fetchAll(db)
        }
        let crypto = dictationCrypto.withLock { $0?.crypto }
        return rows.map { row in
            guard let sealed = row.sealed else { return row }
            var opened = row
            // Sealed with a key that's gone (the Keychain item was deleted): shown empty, never garbage.
            opened.text = crypto.flatMap { try? $0.open(sealed) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            opened.sealed = nil
            return opened
        }
    }

    /// Clear History… (B6): every dictation kept, gone. Today's counts stay (they hold no text).
    @discardableResult
    public func clearDictations() async throws -> Int {
        try await writer.write { db in try StoredDictation.deleteAll(db) }
    }

    /// Deletes dictations older than `days`. Returns how many.
    @discardableResult
    public func purgeDictations(olderThan days: Double = 30, now: Date = Date()) async throws -> Int {
        try await writer.write { db in
            try StoredDictation.filter(Column("created") < now.addingTimeInterval(-days * 86_400)).deleteAll(db)
        }
    }
}

/// The dictation key, held for the store's lifetime.
struct DictationCryptoBox: Sendable {
    let crypto: any TypingHistoryCrypting
}
