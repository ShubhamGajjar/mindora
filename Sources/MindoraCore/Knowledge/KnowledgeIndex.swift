import Foundation

// M4.3: the knowledge index. Your notes (the agent's vault scope), meetings and added documents,
// cut into chunks, kept up to date incrementally, embedded by a local model, and searched by words
// and meaning together, with a citation for every result.

/// One search result.
public struct KnowledgeHit: Sendable, Equatable {
    public var chunkID: Int64
    public var source: KnowledgeSource
    /// Where in the source: a heading path, "page 3", "at 12:03".
    public var cite: String
    public var text: String
    public var score: Double

    /// "Budget review › Decisions (Mindora/Meetings/…/Budget review.md)", "Weekly sync, 2026-12-15 at
    /// 12:03", "Contract.pdf, page 3".
    public func citation(timeZone: TimeZone = .current) -> String {
        switch source.kind {
        case .note: source.title + (cite.isEmpty ? "" : " › \(cite)") + " (\(source.location))"
        case .meeting: "\(source.title), \(Calendar.dateParts(of: source.date, in: timeZone).day)" + (cite.isEmpty ? "" : " \(cite)")
        case .document: source.title + (cite.isEmpty ? "" : ", \(cite)")
        }
    }
}

/// What the index holds and is doing.
public struct KnowledgeStatus: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var counts: KnowledgeCounts
    /// "ollama/nomic-embed-text:latest"; nil without a local embedding model (search by words only).
    public var model: String?
    public var scanning: Bool
    public var lastScan: Date?
    public var problem: String?

    public init(
        enabled: Bool, counts: KnowledgeCounts = KnowledgeCounts(), model: String? = nil, scanning: Bool = false, lastScan: Date? = nil,
        problem: String? = nil
    ) {
        self.enabled = enabled
        self.counts = counts
        self.model = model
        self.scanning = scanning
        self.lastScan = lastScan
        self.problem = problem
    }
}

public actor KnowledgeIndex {
    /// Embeds texts (the router: local models only).
    public typealias Embed = @Sendable (_ texts: [String], _ use: EmbeddingUse) async throws -> (model: String, vectors: [[Float]])
    /// The vault, whether the agent reads all of it, and whether the index is on; read each scan.
    public typealias Settings = @Sendable () async -> (vault: Vault?, wholeVault: Bool, enabled: Bool)
    /// A document's text by page (or slide) and which of the two; for refreshing a changed one.
    public typealias Pages = @Sendable (URL) async throws -> (pages: [String], unit: String)

    let store: Store
    let embed: Embed
    let settings: Settings
    let pages: Pages?
    /// True while indexing should wait (a meeting recording): embedding stops until the next scan.
    let busy: @Sendable () async -> Bool
    let clock: @Sendable () -> Date

    private var model: String?
    private var problem: String?
    /// One embedding loop at a time (review fix: a document's add ran a second one beside the scan's).
    private var embedding = false
    /// The vault the notes were last read from: notes from another one aren't answered from.
    private var scannedRoot: String?
    private var scanning = false
    private var again = false
    private var lastScan: Date?
    /// The current model's vectors, normalized, in one block (`ids[i]`'s vector at `i * dimensions`).
    private var cache: (model: String, ids: [Int64], vectors: [Float], dimensions: Int)?

    /// The most notes read in one scan, and the largest one.
    static let maxNotes = 20_000
    static let maxNoteBytes = 2 << 20
    static let batch = 32

    public init(
        store: Store, embed: @escaping Embed, settings: @escaping Settings, pages: Pages? = nil, busy: @escaping @Sendable () async -> Bool = { false },
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.embed = embed
        self.settings = settings
        self.pages = pages
        self.busy = busy
        self.clock = clock
    }

    public func status() async -> KnowledgeStatus {
        let enabled = await settings().enabled
        let counts = (try? await store.knowledgeCounts(model: model)) ?? KnowledgeCounts(notes: 0, meetings: 0, documents: 0, chunks: 0, embedded: 0)
        return KnowledgeStatus(enabled: enabled, counts: counts, model: model, scanning: scanning, lastScan: lastScan, problem: problem)
    }

    // MARK: Scanning

    private var pending: Task<Void, Never>?

    /// Something changed (a note saved): one scan after `delay`, however many changes come meanwhile.
    public func changed(after delay: Duration = .seconds(15)) {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.runPending()
        }
    }

    private func runPending() async {
        pending = nil
        await scan()
    }

    /// Brings the index up to date: new and changed notes, meetings and documents read again, gone
    /// ones dropped, then what's new embedded. A scan asked for during one runs right after it.
    public func scan() async {
        guard !scanning else {
            again = true
            return
        }
        scanning = true
        defer { scanning = false }
        repeat {
            again = false
            await scanOnce()
        } while again && !Task.isCancelled
    }

    private func scanOnce() async {
        let now = await settings()
        guard now.enabled else { return }
        problem = nil
        let signatures = (try? await store.knowledgeSignatures()) ?? [:]
        var seen = Set<String>()

        // Notes: the folder the agent may read (Mindora's, or the whole vault). A vault that isn't
        // there right now (a drive, iCloud) keeps its notes: only notes listed and found gone go
        // (review fix: a missing folder emptied the index).
        var notesListed = false
        if let vault = now.vault, FileManager.default.fileExists(atPath: vault.root.path) {
            let scope = now.wholeVault ? vault.root : vault.mainFolderURL
            let listing = await Task.detached { Self.notes(in: scope, root: vault.root) }.value
            notesListed = listing != nil || !FileManager.default.fileExists(atPath: scope.path)
            scannedRoot = vault.root.standardizedFileURL.path
            for file in listing ?? [] {
                if Task.isCancelled { return }
                let id = "note:" + file.path
                seen.insert(id)
                let signature = "\(Int(file.modified.timeIntervalSince1970))-\(file.size)"
                guard signatures[id] != signature else { continue }
                guard let data = try? Data(contentsOf: file.url), let text = String(data: data, encoding: .utf8) else { continue }
                let source = KnowledgeSource(
                    id: id, kind: .note, title: file.url.deletingPathExtension().lastPathComponent, location: file.path, signature: signature,
                    date: file.modified, indexedAt: clock())
                try? await store.replaceKnowledgeSource(source, chunks: KnowledgeChunker.note(text))
                cache = nil
            }
        } else if now.vault == nil {
            notesListed = true  // No vault chosen: its notes go.
            scannedRoot = nil
        }

        // Meetings: their transcripts (their notes are notes above).
        let meetings = try? await store.meetingsForIndex()
        for meeting in meetings ?? [] {
            if Task.isCancelled { return }
            let id = "meeting:" + meeting.id
            seen.insert(id)
            guard signatures[id] != meeting.signature else { continue }
            let segments = (try? await store.segments(of: meeting.id)) ?? []
            let source = KnowledgeSource(
                id: id, kind: .meeting, title: meeting.title, location: meeting.id, signature: meeting.signature, date: meeting.start, indexedAt: clock())
            try? await store.replaceKnowledgeSource(source, chunks: KnowledgeChunker.transcript(segments))
            cache = nil
        }

        // Documents: kept while their file is there, read again when it changed.
        for document in (try? await store.knowledgeSources(kind: .document)) ?? [] {
            seen.insert(document.id)
            let url = URL(filePath: document.location)
            guard let signature = Self.signature(of: url) else {
                try? await store.removeKnowledgeSources([document.id])
                continue
            }
            guard signature != document.signature, let pages, let read = try? await pages(url) else { continue }
            var source = document
            source.signature = signature
            source.indexedAt = clock()
            try? await store.replaceKnowledgeSource(source, chunks: KnowledgeChunker.document(read.pages, unit: read.unit))
        }

        let gone = signatures.keys.filter { id in
            guard !seen.contains(id) else { return false }
            if id.hasPrefix("note:") { return notesListed }
            if id.hasPrefix("meeting:") { return meetings != nil }
            return false
        }
        if !gone.isEmpty {
            try? await store.removeKnowledgeSources(Array(gone))
            cache = nil
        }
        await embedPending()
        lastScan = clock()
    }

    /// Every note under `scope`, hidden folders (`.obsidian`, `.trash`) left out; nil when the folder
    /// can't be listed.
    static func notes(in scope: URL, root: URL) -> [(url: URL, path: String, modified: Date, size: Int)]? {
        guard FileManager.default.fileExists(atPath: scope.path),
            let walker = FileManager.default.enumerator(
                at: scope, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return nil }
        let rootPath = root.standardizedFileURL.path
        var found: [(URL, String, Date, Int)] = []
        for case let url as URL in walker where url.pathExtension.lowercased() == "md" {
            guard found.count < maxNotes else { break }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
            guard values?.isRegularFile == true, let size = values?.fileSize, size <= maxNoteBytes else { continue }
            var path = url.standardizedFileURL.path
            guard path.hasPrefix(rootPath + "/") else { continue }
            path.removeFirst(rootPath.count + 1)
            found.append((url, path, values?.contentModificationDate ?? .distantPast, size))
        }
        return found
    }

    static func signature(of url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(Int(modified))-\((attributes[.size] as? NSNumber)?.intValue ?? 0)"
    }

    /// Embeds the chunks the current model hasn't (one source's only, given `source`), a batch at
    /// a time, until done, stopped or busy. Only one loop runs; another asking returns at once.
    func embedPending(source: String? = nil) async {
        guard !embedding else { return }
        embedding = true
        defer { embedding = false }
        let current: String
        do {
            current = try await embed([], .document).model
        } catch {
            model = nil
            problem = "\(error)"
            return
        }
        model = current
        while !Task.isCancelled {
            if await busy() { return }
            guard let batch = try? await store.chunksToEmbed(model: current, limit: Self.batch, source: source), !batch.isEmpty else { return }
            do {
                let result = try await embed(batch.map { String($0.text.prefix(2_000)) }, .document)
                guard result.model == current else { return }  // The model changed meanwhile: the next scan starts over.
                try await store.setEmbeddings(zip(batch, result.vectors).map { ($0.id, EmbeddingModels.normalized($1)) }, model: current)
                cache = nil
            } catch is CancellationError {
                return
            } catch {
                // One at a time, so a chunk the model refuses doesn't hold up the rest (review fix).
                guard await embedOneByOne(batch, model: current) else {
                    problem = "\(error)"
                    return
                }
            }
        }
    }

    /// Embeds each chunk alone, marking the ones the model refuses. False when none worked (the
    /// server is down, say), so the loop stops until the next scan.
    private func embedOneByOne(_ batch: [(id: Int64, text: String)], model current: String) async -> Bool {
        var worked = false
        var failed: [Int64] = []
        for chunk in batch {
            if Task.isCancelled { return worked }
            if let result = try? await embed([String(chunk.text.prefix(1_000))], .document), result.model == current, let vector = result.vectors.first {
                try? await store.setEmbeddings([(chunk.id, EmbeddingModels.normalized(vector))], model: current)
                worked = true
            } else {
                failed.append(chunk.id)
            }
        }
        if worked, !failed.isEmpty {
            try? await store.markEmbeddingFailed(failed, model: current)
            problem = "\(failed.count) passage\(failed.count == 1 ? "" : "s") couldn't be embedded; they're found by words"
        }
        cache = nil
        return worked
    }

    // MARK: Documents

    /// The note of a document already in the index, when it's still there (in `vault`).
    public func existingDocumentNote(_ url: URL, vault: Vault) async -> String? {
        guard let source = try? await store.knowledgeSource(id: "doc:" + url.path), let note = source.notePath else { return nil }
        return vault.url(for: note).map { FileManager.default.fileExists(atPath: $0.path) } == true ? note : nil
    }

    /// Adds a document (its text by page) to the index and embeds its chunks (only its own, and not
    /// while another embedding loop runs: that one takes them in turn). Returns its source id.
    @discardableResult
    public func addDocument(_ url: URL, title: String, collection: String?, notePath: String?, pages: [String], unit: String) async throws -> String {
        guard let signature = Self.signature(of: url) else { throw AgentToolError("\(url.lastPathComponent) isn't there") }
        let id = "doc:" + url.path
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? clock()
        let source = KnowledgeSource(
            id: id, kind: .document, title: title, location: url.path, signature: signature, date: modified, indexedAt: clock(), collection: collection,
            notePath: notePath)
        try await store.replaceKnowledgeSource(source, chunks: KnowledgeChunker.document(pages, unit: unit))
        cache = nil
        await embedPending(source: id)
        return id
    }

    public func remove(_ id: String) async throws {
        try await store.removeKnowledgeSources([id])
        cache = nil
    }

    // MARK: Search

    /// The chunks that best answer `query`: by words (BM25) and by meaning (the embedding), fused
    /// by rank, nudged towards recent things, at most three from one source.
    public func search(_ query: String, limit: Int = 8, kinds: Set<KnowledgeSource.Kind>? = nil) async throws -> [KnowledgeHit] {
        let byWords = try await store.searchKnowledgeText(query, limit: 60)
        var byMeaning: [Int64] = []
        if let result = try? await embed([query], .query), let vector = result.vectors.first {
            // A new model: its vectors so far, and a scan to embed the rest (review fix: search fell
            // back to words until the next scan).
            if let known = model, known != result.model { changed(after: .seconds(1)) }
            byMeaning = await nearest(EmbeddingModels.normalized(vector), model: result.model, limit: 60)
        }
        // Only notes the agent may read now (review fix: turning off the whole vault still answered
        // from it until the next scan).
        let current = await settings()
        let root = current.vault?.root.standardizedFileURL.path
        let mainFolder = current.vault.map { $0.mainFolder + "/" }
        let wholeVault = current.wholeVault
        let scannedRoot = scannedRoot
        func readable(_ source: KnowledgeSource) -> Bool {
            guard source.kind == .note else { return true }
            guard let root, root == scannedRoot || scannedRoot == nil, let mainFolder else { return false }
            return wholeVault || source.location.hasPrefix(mainFolder)
        }
        var fused: [Int64: Double] = [:]
        for (rank, id) in byWords.enumerated() { fused[id, default: 0] += 1 / (60 + Double(rank + 1)) }
        for (rank, id) in byMeaning.enumerated() { fused[id, default: 0] += 1 / (60 + Double(rank + 1)) }
        let candidates = fused.sorted { $0.value > $1.value }.prefix(limit * 5).map(\.key)
        let now = clock()
        var hits = try await store.knowledgeChunks(candidates).compactMap { row -> KnowledgeHit? in
            if let kinds, !kinds.contains(row.source.kind) { return nil }
            guard readable(row.source) else { return nil }
            let days = max(0, now.timeIntervalSince(row.source.date) / 86_400)
            let score = (fused[row.id] ?? 0) * (1 + 0.15 * exp(-days / 90))
            return KnowledgeHit(chunkID: row.id, source: row.source, cite: row.cite, text: row.text, score: score)
        }
        hits.sort { $0.score > $1.score }
        var perSource: [String: Int] = [:]
        hits = hits.filter { hit in
            perSource[hit.source.id, default: 0] += 1
            return perSource[hit.source.id]! <= 3
        }
        return Array(hits.prefix(limit))
    }

    /// The chunks nearest `vector` (cosine), at least loosely similar, best first.
    private func nearest(_ vector: [Float], model: String, limit: Int) async -> [Int64] {
        if cache?.model != model {
            let stored = (try? await store.knowledgeVectors(model: model)) ?? []
            let dimensions = stored.first?.vector.count ?? 0
            let usable = stored.filter { $0.vector.count == dimensions && dimensions > 0 }
            cache = (model, usable.map(\.id), usable.flatMap(\.vector), dimensions)
        }
        guard let cache, cache.dimensions == vector.count, cache.dimensions > 0 else { return [] }
        var scored: [(Int64, Float)] = []
        scored.reserveCapacity(cache.ids.count)
        cache.vectors.withUnsafeBufferPointer { block in
            vector.withUnsafeBufferPointer { query in
                for (index, id) in cache.ids.enumerated() {
                    var dot: Float = 0
                    let base = index * cache.dimensions
                    for d in 0..<cache.dimensions { dot += block[base + d] * query[d] }
                    // Below this, a match is noise: better none than a wrong one.
                    if dot >= 0.25 { scored.append((id, dot)) }
                }
            }
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }
}
