import Foundation
import GRDB

// M4.3: the knowledge index's tables. It lives in Mindora's database, outside the vault (PLAN.md
// §10): sources (a note, a meeting, a document), their chunks with a full-text index, and each
// chunk's embedding.

/// What was indexed: one note, meeting or document.
public struct KnowledgeSource: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "kb_source"

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case note, meeting, document
    }

    /// "note:<vault path>", "meeting:<id>" or "doc:<file path>".
    public var id: String
    public var kind: Kind
    public var title: String
    /// The vault-relative path, the meeting's id, or the file's path.
    public var location: String
    /// Changes when the source does (modification date and size, or a meeting's lines).
    public var signature: String
    /// When it was written or held (for recency).
    public var date: Date
    public var indexedAt: Date
    /// A document's collection.
    public var collection: String?
    /// A document's note in the vault.
    public var notePath: String?

    public init(
        id: String, kind: Kind, title: String, location: String, signature: String, date: Date, indexedAt: Date = Date(), collection: String? = nil,
        notePath: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.location = location
        self.signature = signature
        self.date = date
        self.indexedAt = indexedAt
        self.collection = collection
        self.notePath = notePath
    }
}

/// A piece of a source, as made before it's stored.
public struct KnowledgeChunkDraft: Sendable, Equatable {
    /// The heading path ("Decisions › Budget"), "page 3", or "at 12:03": where it is, for citing.
    public var cite: String
    public var text: String

    public init(cite: String, text: String) {
        self.cite = cite
        self.text = text
    }
}

/// A stored chunk with its source, for showing a result.
public struct KnowledgeChunkRow: Sendable, Equatable {
    public var id: Int64
    public var cite: String
    public var text: String
    public var source: KnowledgeSource
}

/// How big the index is.
public struct KnowledgeCounts: Codable, Sendable, Equatable {
    public var notes: Int
    public var meetings: Int
    public var documents: Int
    public var chunks: Int
    /// Chunks with an embedding from the current model.
    public var embedded: Int

    public init(notes: Int = 0, meetings: Int = 0, documents: Int = 0, chunks: Int = 0, embedded: Int = 0) {
        self.notes = notes
        self.meetings = meetings
        self.documents = documents
        self.chunks = chunks
        self.embedded = embedded
    }
}

extension Store {
    static func registerKnowledgeMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v19: knowledge index") { db in
            try db.create(table: "kb_source") { t in
                t.primaryKey("id", .text)
                t.column("kind", .text).notNull().indexed()
                t.column("title", .text).notNull()
                t.column("location", .text).notNull()
                t.column("signature", .text).notNull()
                t.column("date", .datetime).notNull()
                t.column("indexedAt", .datetime).notNull()
                t.column("collection", .text)
                t.column("notePath", .text)
            }
            try db.create(table: "kb_chunk") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("source", inTable: "kb_source", onDelete: .cascade).notNull()
                t.column("ord", .integer).notNull()
                t.column("cite", .text).notNull()
                t.column("text", .text).notNull()
                t.column("embedding", .blob)
                t.column("model", .text)
            }
            try db.create(virtualTable: "kb_chunk_ft", using: FTS5()) { t in
                t.synchronize(withTable: "kb_chunk")
                t.tokenizer = .porter(wrapping: .unicode61(diacritics: .remove))
                t.column("text")
                t.column("cite")
            }
        }
    }

    /// Every indexed source's signature, by id.
    public func knowledgeSignatures() async throws -> [String: String] {
        try await writer.read { db in
            try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT id, signature FROM kb_source").map { ($0["id"] as String, $0["signature"] as String) })
        }
    }

    /// Replaces a source and its chunks (their embeddings go with them).
    public func replaceKnowledgeSource(_ source: KnowledgeSource, chunks: [KnowledgeChunkDraft]) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM kb_chunk WHERE sourceId = ?", arguments: [source.id])
            try source.save(db)
            for (order, chunk) in chunks.enumerated() {
                try db.execute(
                    sql: "INSERT INTO kb_chunk (sourceId, ord, cite, text) VALUES (?, ?, ?, ?)", arguments: [source.id, order, chunk.cite, chunk.text])
            }
        }
    }

    public func removeKnowledgeSources(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await writer.write { db in
            for id in ids { try db.execute(sql: "DELETE FROM kb_source WHERE id = ?", arguments: [id]) }
        }
    }

    public func knowledgeSource(id: String) async throws -> KnowledgeSource? {
        try await writer.read { try KnowledgeSource.fetchOne($0, key: id) }
    }

    public func knowledgeSources(kind: KnowledgeSource.Kind) async throws -> [KnowledgeSource] {
        try await writer.read { try KnowledgeSource.filter(Column("kind") == kind.rawValue).fetchAll($0) }
    }

    /// Chunks still to be embedded by `model`, oldest first (one source's only, given `source`).
    /// Ones the model refused (`failedMark`) are passed over.
    public func chunksToEmbed(model: String, limit: Int, source: String? = nil) async throws -> [(id: Int64, text: String)] {
        try await writer.read { db in
            var sql = "SELECT id, text FROM kb_chunk WHERE (model IS NULL OR (model != ? AND model != ?))"
            var arguments: StatementArguments = [model, Self.failedMark(model)]
            if let source {
                sql += " AND sourceId = ?"
                arguments += [source]
            }
            sql += " ORDER BY id LIMIT ?"
            arguments += [limit]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { ($0["id"], $0["text"]) }
        }
    }

    /// Marks chunks `model` refused, so the ones after them still get embedded (review fix).
    public func markEmbeddingFailed(_ ids: [Int64], model: String) async throws {
        try await writer.write { db in
            for id in ids { try db.execute(sql: "UPDATE kb_chunk SET embedding = NULL, model = ? WHERE id = ?", arguments: [Self.failedMark(model), id]) }
        }
    }

    static func failedMark(_ model: String) -> String { model + "!failed" }

    public func setEmbeddings(_ vectors: [(id: Int64, vector: [Float])], model: String) async throws {
        try await writer.write { db in
            for (id, vector) in vectors {
                try db.execute(sql: "UPDATE kb_chunk SET embedding = ?, model = ? WHERE id = ?", arguments: [Self.data(vector), model, id])
            }
        }
    }

    /// Every chunk's embedding from `model`.
    public func knowledgeVectors(model: String) async throws -> [(id: Int64, vector: [Float])] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, embedding FROM kb_chunk WHERE model = ? AND embedding IS NOT NULL", arguments: [model]).map { row in
                (row["id"], Self.floats(row["embedding"]))
            }
        }
    }

    /// Chunks matching `query`'s words, best first (BM25).
    public func searchKnowledgeText(_ query: String, limit: Int) async throws -> [Int64] {
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count >= 2 }
        guard !words.isEmpty else { return [] }
        // Any of the words; BM25 ranks chunks holding more of them, and rarer ones, higher.
        let pattern = words.prefix(16).map { "\"\($0)\"" }.joined(separator: " OR ")
        return try await writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT rowid FROM kb_chunk_ft WHERE kb_chunk_ft MATCH ? ORDER BY bm25(kb_chunk_ft) LIMIT ?", arguments: [pattern, limit])
        }
    }

    /// The chunks with these ids, with their sources.
    public func knowledgeChunks(_ ids: [Int64]) async throws -> [KnowledgeChunkRow] {
        guard !ids.isEmpty else { return [] }
        return try await writer.read { db in
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try Row.fetchAll(
                db, sql: "SELECT c.id AS chunkId, c.cite, c.text AS chunkText, s.* FROM kb_chunk c JOIN kb_source s ON s.id = c.sourceId WHERE c.id IN (\(marks))",
                arguments: StatementArguments(ids))
            return try rows.map { row in
                KnowledgeChunkRow(id: row["chunkId"], cite: row["cite"], text: row["chunkText"], source: try KnowledgeSource(row: row))
            }
        }
    }

    public func knowledgeCounts(model: String?) async throws -> KnowledgeCounts {
        try await writer.read { db in
            func count(_ kind: KnowledgeSource.Kind) throws -> Int {
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM kb_source WHERE kind = ?", arguments: [kind.rawValue]) ?? 0
            }
            let chunks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM kb_chunk") ?? 0
            let embedded = try model.map { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM kb_chunk WHERE model = ?", arguments: [$0]) ?? 0 } ?? 0
            return KnowledgeCounts(notes: try count(.note), meetings: try count(.meeting), documents: try count(.document), chunks: chunks, embedded: embedded)
        }
    }

    /// For indexing meetings: each finished meeting's id, title, start and a signature of its lines.
    public func meetingsForIndex() async throws -> [(id: String, title: String, start: Date, signature: String)] {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT m.id, m.title, m.start, m.status, COUNT(s.id) AS lines, COALESCE(MAX(s."end"), 0) AS lastEnd,
                      COALESCE(GROUP_CONCAT(DISTINCT s.name), '') AS names
                    FROM meeting m LEFT JOIN segment s ON s.meetingId = m.id AND s.isEcho = 0
                    WHERE m.trashedAt IS NULL AND m.status != 'recording'
                    GROUP BY m.id
                    """
            ).map { row in
                let title: String? = row["title"]
                // Its title and speakers' names are in its chunks, so renaming either changes it (review fix).
                let names: String = row["names"]
                let signature = "\(row["status"] as String)-\(row["lines"] as Int)-\(row["lastEnd"] as Double)-\(Self.hash((title ?? "") + "|" + names))"
                return (row["id"], title ?? "Meeting", row["start"], signature)
            }
        }
    }

    /// A stable hash (FNV-1a) for signatures.
    static func hash(_ text: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { value = (value ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(value, radix: 36)
    }

    static func data(_ vector: [Float]) -> Data { vector.withUnsafeBufferPointer { Data(buffer: $0) } }

    static func floats(_ data: Data?) -> [Float] {
        guard let data, data.count % MemoryLayout<Float>.size == 0 else { return [] }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}
