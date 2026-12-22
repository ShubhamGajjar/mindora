import Foundation
import Logging

/// An entry of the typing history, opened for the "Show typing history" window (M3.4). Only the UI
/// asks for these, and only while it shows them.
public struct TypingHistoryEntry: Sendable, Equatable, Identifiable {
    public var id: Int64
    public var bundleID: String
    public var appName: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var accepted: Bool
    /// nil when it can't be opened (the key changed): it can still be deleted.
    public var text: String?

    public init(id: Int64, bundleID: String, appName: String?, createdAt: Date, updatedAt: Date, accepted: Bool, text: String?) {
        self.id = id
        self.bundleID = bundleID
        self.appName = appName
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.accepted = accepted
        self.text = text
    }
}

/// The typing history and the word counts built from it (M3.4).
///
/// - Recording keeps one entry per field per visit: the first recording of a field inserts it, and
///   later ones (after a pause, when focus leaves) replace its text. Never a keystroke log.
/// - Text is sealed with `TypingHistoryCrypting` before it reaches the store, and opened only for
///   `entries(for:)` (the UI) and to rebuild the word counts in memory.
/// - Word counts (`WordCounts`) live in memory only: rebuilt from the history (and the vault, when
///   that's on) at start, then kept in step with the stored rows as fields are recorded.
/// - Nothing here logs text.
public actor TypingHistory {
    private let store: any TypingHistoryStoring
    private let crypto: any TypingHistoryCrypting
    private let now: @Sendable () -> Date
    private let log = Logger(label: "typing-history")

    /// The open entry of each field visited, by field key.
    private var open: [String: (id: Int64, text: String)] = [:]
    /// Each field's writes run one after another (review fix): a pause's recording and the one
    /// when focus leaves can't both insert a row, and `endVisit` waits for writes before it.
    private var chains: [String: (id: Int, task: Task<Void, Never>)] = [:]
    private var nextChain = 0
    /// Rises when a field's visit ends, so a write that was waiting can't reopen it.
    private var epochs: [String: Int] = [:]
    private var counts = WordCounts()
    /// The vault's share of the counts, kept apart so deleting history doesn't drop it.
    private var vaultCounts = WordCounts()
    /// The counts per kind of app (MQ5), for word choice that sounds like you in each.
    private var categoryCounts: [AppCategory: WordCounts] = [:]
    /// Changes made to the counts while a rebuild runs off the actor, replayed onto its result.
    private var pendingChanges: [(remove: String?, add: String?, category: AppCategory?)]?
    private var rebuildGeneration = 0
    /// Rows read when rebuilding the counts at most.
    static let rebuildLimit = 5_000

    public init(store: any TypingHistoryStoring, crypto: any TypingHistoryCrypting, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.crypto = crypto
        self.now = now
    }

    // MARK: Recording

    /// Records a field's text (already bounded by `RecordingRules.text`), replacing what this
    /// field's visit recorded before. Text that's empty or unchanged is skipped.
    public func record(_ text: String, bundleID: String, appName: String?, field: String, accepted: Bool) async {
        await inOrder(field) { history in
            await history.write(text, bundleID: bundleID, appName: appName, field: field, accepted: accepted)
        }
    }

    /// The field lost focus: its next visit starts a new entry. Runs after the field's pending writes.
    public func endVisit(_ field: String) async {
        await inOrder(field) { history in history.close(field) }
    }

    /// Runs `work` after the field's earlier work has finished.
    private func inOrder(_ field: String, _ work: @escaping @Sendable (isolated TypingHistory) async -> Void) async {
        let previous = chains[field]?.task
        nextChain += 1
        let id = nextChain
        let task = Task {
            await previous?.value
            await work(self)
        }
        chains[field] = (id, task)
        await task.value
        if chains[field]?.id == id {
            chains[field] = nil
            // Nothing pending and the visit over: the field's epoch can go (Q3: one stayed for every
            // field ever visited). A later visit starts again from 0, with no write left to confuse.
            if open[field] == nil { epochs[field] = nil }
        }
    }

    private func close(_ field: String) {
        open[field] = nil
        epochs[field, default: 0] += 1
    }

    private func write(_ text: String, bundleID: String, appName: String?, field: String, accepted: Bool) async {
        let text = String(text.suffix(RecordingRules.maxCharacters))
        guard text.contains(where: { !$0.isWhitespace }) else { return }
        if let entry = open[field], entry.text == text { return }
        let epoch = epochs[field] ?? 0
        do {
            let sealed = try crypto.seal(Data(text.utf8))
            let date = now()
            if let entry = open[field],
                try await store.updateTyping(id: entry.id, sealed: sealed, characters: text.count, accepted: accepted, at: date)
            {
                // The counts follow the stored rows: the entry's old text out, its new text in
                // (review fix: no word fragments, no relearning a long field's whole window).
                change(remove: entry.text, add: text, category: AppCategory.of(bundleID: bundleID))
                if epochs[field] ?? 0 == epoch, open[field]?.id == entry.id { open[field] = (entry.id, text) }
                return
            }
            let id = try await store.insertTyping(TypingHistoryRow(
                bundleID: bundleID, appName: appName, createdAt: date, updatedAt: date, characters: text.count, accepted: accepted,
                sealed: sealed))
            if epochs[field] ?? 0 == epoch { open[field] = (id, text) }
            change(remove: nil, add: text, category: AppCategory.of(bundleID: bundleID))
        } catch {
            log.error("A typing history entry couldn't be saved", metadata: ["error": "\(type(of: error))"])
        }
    }

    // MARK: Word counts

    /// Adds text to the word counts (in memory only).
    public func learn(_ text: String) {
        guard !text.isEmpty else { return }
        change(remove: nil, add: text)
    }

    private func change(remove: String?, add: String?, category: AppCategory? = nil) {
        if let remove { counts.subtract(remove) }
        if let add { counts.add(add) }
        if let category {
            if let remove { categoryCounts[category]?.subtract(remove) }
            if let add { categoryCounts[category, default: WordCounts()].add(add) }
        }
        pendingChanges?.append((remove, add, category))
    }

    public var wordCounts: WordCounts { counts }

    /// The word-choice nudges for a completion after `before` (none at strength 0). With a kind of
    /// app whose own counts hold enough words, its nudges weigh 70% (MQ5).
    public func bias(before: String, strength: Double, category: AppCategory? = nil) -> [CompletionBias] {
        let global = WordChoice.bias(before: before, counts: counts, strength: strength)
        guard let category, let local = categoryCounts[category], WordChoice.holdsEnough(local) else { return global }
        return WordChoice.blend(global: global, local: WordChoice.bias(before: before, counts: local, strength: strength))
    }

    /// Each kind of app's counts (MQ5), for the Personalization pane.
    public var countsByCategory: [AppCategory: WordCounts] { categoryCounts }

    /// The newest entries' text, opened in memory (MQ1's replay, MQ5's spellings); never stored or logged.
    public func openedTexts(limit: Int = 500) async -> [(bundleID: String, text: String)] {
        let rows = (try? await store.typingRows(bundleID: nil, limit: limit)) ?? []
        let crypto = crypto
        return rows.compactMap { row in
            (try? crypto.open(row.sealed)).map { (row.bundleID, String(decoding: $0, as: UTF8.self)) }
        }
    }

    /// Rebuilds the counts from the history, plus the vault's (`vault`: its notes' texts, or nil
    /// to keep the vault counts as they are; an empty list drops them). Opening the rows and
    /// counting run off the actor (review fix), so `bias` never waits for them; the result is
    /// swapped in, with whatever was recorded meanwhile replayed onto it.
    public func rebuildCounts(vault: [String]? = nil) async {
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let rows = (try? await store.typingRows(bundleID: nil, limit: Self.rebuildLimit)) ?? []
        guard generation == rebuildGeneration else { return }
        pendingChanges = []
        let crypto = crypto
        let built = await Task.detached(priority: .utility) { () -> (history: WordCounts, vault: WordCounts?, categories: [AppCategory: WordCounts]) in
            var history = WordCounts()
            var categories: [AppCategory: WordCounts] = [:]
            for row in rows {
                guard let data = try? crypto.open(row.sealed) else { continue }
                let text = String(decoding: data, as: UTF8.self)
                history.add(text)
                categories[AppCategory.of(bundleID: row.bundleID), default: WordCounts()].add(text)
            }
            let vaultCounts = vault.map { texts in
                var fresh = WordCounts()
                for text in texts { fresh.add(text) }
                return fresh
            }
            return (history, vaultCounts, categories)
        }.value
        guard generation == rebuildGeneration else { return }
        if let fresh = built.vault { vaultCounts = fresh }
        var fresh = built.history
        var categories = built.categories
        fresh.merge(vaultCounts)
        for change in pendingChanges ?? [] {
            if let remove = change.remove { fresh.subtract(remove) }
            if let add = change.add { fresh.add(add) }
            if let category = change.category {
                if let remove = change.remove { categories[category]?.subtract(remove) }
                if let add = change.add { categories[category, default: WordCounts()].add(add) }
            }
        }
        pendingChanges = nil
        counts = fresh
        categoryCounts = categories
    }

    // MARK: Viewing and deleting

    public func apps() async throws -> [TypingHistoryApp] {
        try await store.typingApps()
    }

    /// One app's entries, newest first, opened for display.
    public func entries(for bundleID: String, limit: Int = 500) async throws -> [TypingHistoryEntry] {
        try await store.typingRows(bundleID: bundleID, limit: limit).compactMap { row in
            guard let id = row.id else { return nil }
            let text = (try? crypto.open(row.sealed)).map { String(decoding: $0, as: UTF8.self) }
            return TypingHistoryEntry(
                id: id, bundleID: row.bundleID, appName: row.appName, createdAt: row.createdAt, updatedAt: row.updatedAt,
                accepted: row.accepted, text: text)
        }
    }

    public func delete(id: Int64) async throws {
        try await store.deleteTyping(id: id)
        open = open.filter { $0.value.id != id }
        await rebuildCounts()
    }

    public func delete(bundleID: String) async throws {
        try await store.deleteTyping(bundleID: bundleID)
        open = [:]
        await rebuildCounts()
    }

    /// Deletes every entry and forgets the key, so nothing recorded so far could ever be opened.
    public func deleteAll() async throws {
        try await store.deleteAllTyping()
        open = [:]
        rebuildGeneration += 1
        pendingChanges = nil
        counts = vaultCounts
        categoryCounts = [:]
        try? crypto.destroyKey()
    }

    /// Applies the retention settings.
    @discardableResult
    public func prune(_ settings: MindoraConfig.Autocomplete.Personalization) async -> Int {
        let cutoff = now().addingTimeInterval(-Double(settings.retentionDays) * 86_400)
        let removed = (try? await store.pruneTyping(before: cutoff, maxPerApp: settings.maxEntriesPerApp)) ?? 0
        if removed > 0 {
            // The counts follow the rows that are left (Q3: the removed rows' words stayed counted).
            // Open entries stay open: a write to one whose row went inserts a new row by itself, and
            // forgetting them all made a field still being typed in count its text twice.
            await rebuildCounts()
        }
        return removed
    }
}

// MARK: - The vault

/// The user's own writing in their vault (M3.4, "Learn from my vault writing"): Markdown notes,
/// read on this Mac only to add to the word counts, never stored. Skipped:
/// - Mindora's own folder (meeting notes hold other people's words), `.obsidian`, `.trash` and
///   other hidden folders, and attachments;
/// - frontmatter, Mindora's generated regions, and code blocks.
public enum VaultWriting {
    /// Newest notes first, at most this many…
    public static let maxNotes = 2_000
    /// …and this many characters in all.
    public static let maxCharacters = 4_000_000
    /// A single note is read up to this size.
    static let maxNoteBytes = 512 * 1024

    /// The texts of the notes under `vault`, skipping `excludedFolders` (vault-relative).
    public static func texts(vault: URL, excludedFolders: [String]) -> [String] {
        let excluded = excludedFolders.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }.filter { !$0.isEmpty }
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: vault, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return []
        }
        let root = vault.standardizedFileURL.path
        var notes: [(url: URL, modified: Date)] = []
        for case let url as URL in walker {
            let path = url.standardizedFileURL.path
            let relative = path.hasPrefix(root) ? String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : path
            let lower = relative.lowercased()
            if excluded.contains(where: { lower == $0 || lower.hasPrefix($0 + "/") }) {
                walker.skipDescendants()
                continue
            }
            guard url.pathExtension.lowercased() == "md", let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                (values.fileSize ?? 0) <= maxNoteBytes
            else { continue }
            notes.append((url, values.contentModificationDate ?? .distantPast))
        }
        var texts: [String] = []
        var total = 0
        for note in notes.sorted(by: { $0.modified > $1.modified }).prefix(maxNotes) {
            guard let raw = try? String(contentsOf: note.url, encoding: .utf8) else { continue }
            let text = ownWriting(raw)
            guard !text.isEmpty else { continue }
            total += text.count
            if total > maxCharacters { break }
            texts.append(text)
        }
        return texts
    }

    /// A note's own prose: no frontmatter, no Mindora regions, no code blocks.
    public static func ownWriting(_ note: String) -> String {
        var lines = note.components(separatedBy: "\n")
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
            let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        {
            lines.removeSubrange(0...end)
        }
        var kept: [String] = []
        var inRegion = false
        var inCode = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("%% mindora:begin") {
                inRegion = true
                continue
            }
            if trimmed.hasPrefix("%% mindora:end") {
                inRegion = false
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCode.toggle()
                continue
            }
            if inRegion || inCode { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
