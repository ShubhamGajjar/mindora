import Foundation
import Logging
import Synchronization

// M4.4: memory, transparent by design (PLAN.md §10). Everything is a note you can edit or delete in
// Obsidian:
// - `Memory/Profile.md`: about you, curated by you, in the agent's instructions every run;
// - `Memory/Facts/<fact>.md`: one fact each, with where it came from, how sure, and when confirmed;
// - `Memory/Review.md`: what waits for your OK: sensitive facts, ones proposed while someone else's
//   words were in the run, and the memories meeting summaries propose. Tick one to keep it.

/// One remembered fact.
public struct MemoryFact: Sendable, Equatable {
    /// Vault-relative.
    public var path: String
    public var text: String
    public var confidence: Double?
    public var confirmed: String?
    public var from: String?
}

public actor AgentMemory {
    private let log = Logger(label: "memory")

    public enum Saved: Sendable, Equatable {
        /// A note in `Memory/Facts/`.
        case fact(path: String)
        /// Already known: its confirmed date moved on.
        case confirmed(path: String)
        /// Waiting in `Memory/Review.md`; `added` is false when it was there already (no undo then).
        case queued(line: String, added: Bool)
    }

    let vault: @Sendable () async -> Vault?
    let writer: VaultWriter
    let store: Store?
    let clock: @Sendable () -> Date
    let timeZone: TimeZone

    public init(
        vault: @escaping @Sendable () async -> Vault?, writer: VaultWriter, store: Store? = nil, clock: @escaping @Sendable () -> Date = Date.init,
        timeZone: TimeZone = .current
    ) {
        self.vault = vault
        self.writer = writer
        self.store = store
        self.clock = clock
        self.timeZone = timeZone
    }

    static let profileLimit = 2_000

    func folder(_ vault: Vault) -> String { "\(vault.mainFolder)/Memory" }

    // MARK: Profile

    /// Your profile's text (front matter left out), at most 2,000 characters; nil without one.
    public func profile() async -> String? {
        guard let vault = await vault(), let url = vault.url(for: "\(folder(vault))/Profile.md"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        let body = Self.body(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : String(body.prefix(Self.profileLimit))
    }

    /// The profile as the agent's instructions put it.
    public func background() async -> String? {
        guard let profile = await profile() else { return nil }
        return "About the person, from their profile note (written by them):\n" + profile
    }

    // MARK: Facts

    /// Every fact, newest file first.
    public func facts() async -> [MemoryFact] {
        guard let vault = await vault(), let url = vault.url(for: "\(folder(vault))/Facts") else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        return files.filter { $0.pathExtension == "md" }.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.prefix(2_000).compactMap { file in
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            let front = FrontMatter.read(text)
            return MemoryFact(
                path: "\(folder(vault))/Facts/\(file.lastPathComponent)", text: Self.body(text).trimmingCharacters(in: .whitespacesAndNewlines),
                confidence: front?.text("confidence").flatMap(Double.init), confirmed: front?.text("confirmed"), from: front?.text("from"))
        }
    }

    /// Words that make a fact sensitive: it waits for your OK.
    static let sensitiveWords = [
        "health", "medical", "diagnos", "illness", "disease", "medication", "therapy", "therapist", "pregnan", "disab", "salary", "income", "debt",
        "loan", "bank", "account number", "credit card", "password", "passcode", "pin ", "social security", "ssn", "passport", "address", "religio",
        "politic", "sexual", "divorce", "lawsuit", "arrest", "immigration", "visa status",
    ]

    public static func isSensitive(_ text: String) -> Bool {
        let lower = " " + text.lowercased() + " "
        return sensitiveWords.contains { lower.contains($0) }
    }

    /// Remembers `text`: a fact note, the old one confirmed again when it's already known, or the
    /// review queue when it's sensitive or `untrusted` (someone else's words were in the run).
    public func remember(_ text: String, confidence: Double = 0.7, from source: String? = nil, sensitive: Bool = false, untrusted: Bool = false) async throws -> Saved {
        let fact = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard fact.count >= 3 else { throw AgentToolError("the fact is empty") }
        guard fact.count <= 500 else { throw AgentToolError("a fact is one short statement (at most 500 characters)") }
        guard let vault = await vault(), vault.problems().isEmpty else { throw AgentToolError("No vault is chosen, or Mindora can't write to it.") }
        let confidence = min(max(confidence, 0), 1)
        if sensitive || untrusted || Self.isSensitive(fact) {
            let queued = try await queue(fact, from: source, confidence: confidence, vault: vault, why: untrusted && !sensitive ? "someone else's words" : "sensitive")
            return .queued(line: queued.line, added: queued.added)
        }
        let key = Self.normalized(fact)
        if let known = await facts().first(where: { Self.normalized($0.text) == key }), let url = vault.url(for: known.path) {
            let today = Calendar.dateParts(of: clock(), in: timeZone).day
            try await writer.update(url) { existing in
                guard let existing else { return nil }
                return FrontMatter.update(existing) { $0.set("confirmed", .raw(today)) }
            }
            return .confirmed(path: known.path)
        }
        let name = Vault.safeFileName(String(fact.split(separator: " ").prefix(8).joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)), limit: 80)
        let url = AgentPaths.freeName(for: vault.root.appending(path: "\(folder(vault))/Facts/\(name.isEmpty ? "Fact" : name).md"))
        let content = Self.factNote(fact, confidence: confidence, from: source, date: clock(), timeZone: timeZone)
        try await writer.update(url) { existing in existing ?? content }
        return .fact(path: "\(folder(vault))/Facts/\(url.lastPathComponent)")
    }

    static func factNote(_ fact: String, confidence: Double, from source: String?, date: Date, timeZone: TimeZone) -> String {
        var front = FrontMatter()
        front.set("type", .text("fact"))
        front.set("confidence", .raw(String(format: "%.2f", confidence)))
        front.set("confirmed", .raw(Calendar.dateParts(of: date, in: timeZone).day))
        front.set("created", .raw(MeetingNote.dateTime(date, in: timeZone)))
        if let source, !source.isEmpty { front.set("from", .text(source)) }
        front.set("source", .text("mindora"))
        return front.rendered() + "\n\n" + fact + "\n"
    }

    /// Moves a fact note to the vault's `.trash` (Obsidian's); returns where, for putting it back.
    public func forget(_ path: String) async throws -> (from: URL, to: URL) {
        guard let vault = await vault() else { throw AgentToolError("No vault is chosen.") }
        guard path.hasPrefix("\(folder(vault))/Facts/"), path.hasSuffix(".md"), let url = vault.url(for: path), FileManager.default.fileExists(atPath: url.path) else {
            throw AgentToolError("\(path) isn't a fact in \(folder(vault))/Facts")
        }
        let trash = vault.root.appending(path: ".trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let target = AgentPaths.freeName(for: trash.appending(path: url.lastPathComponent))
        try FileManager.default.moveItem(at: url, to: target)
        return (url, target)
    }

    // MARK: Review

    static let reviewHeader = """
        # Memory review

        Facts Mindora would remember. Tick one to keep it (it becomes a note in Facts), or delete its line.

        """

    /// The separator between a review line's parts; taken out of what goes in it, so a line reads
    /// back one way only (review fix: a source with parentheses split the fact).
    static let separator = " · "

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "·", with: "-").split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// `- [ ] fact · from [[Note]] · confidence 0.70 · sensitive`.
    static func reviewLine(_ fact: String, from source: String?, confidence: Double, why: String) -> String {
        var parts = ["- [ ] \(clean(fact))"]
        if let source = source.map(clean), !source.isEmpty { parts.append("from \(source)") }
        parts.append(String(format: "confidence %.2f", confidence))
        parts.append(clean(why))
        return parts.joined(separator: separator)
    }

    /// Adds a line to `Memory/Review.md`, once: not when it's queued already or already a fact.
    /// Returns the line and whether this call added it.
    func queue(_ fact: String, from source: String?, confidence: Double, vault: Vault, why: String) async throws -> (line: String, added: Bool) {
        guard let url = vault.url(for: "\(folder(vault))/Review.md") else { throw AgentToolError("the review note's path isn't valid") }
        let entry = Self.reviewLine(fact, from: source, confidence: confidence, why: why)
        let key = Self.normalized(Self.clean(fact))
        if await facts().contains(where: { Self.normalized($0.text) == key }) { return (entry, false) }
        let added = SetOnce()
        try await writer.update(url) { existing in
            var text = existing ?? Self.reviewHeader
            if text.components(separatedBy: "\n").contains(where: { Self.reviewItem($0).map { Self.normalized($0.fact) == key } == true }) { return nil }
            if !text.hasSuffix("\n") { text += "\n" }
            added.set()
            return text + entry + "\n"
        }
        return (entry, added.value)
    }

    /// How many lines wait in `Memory/Review.md`, not yet ticked (the Context section, M4.4).
    public func reviewCount() async -> Int {
        guard let vault = await vault(), let url = vault.url(for: "\(folder(vault))/Review.md"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return 0 }
        return text.components(separatedBy: "\n").compactMap(Self.reviewItem).filter { !$0.ticked }.count
    }

    /// Removes one line from the review queue (undoing a proposal).
    public func unqueue(_ line: String) async throws {
        guard let vault = await vault(), let url = vault.url(for: "\(folder(vault))/Review.md") else { return }
        try await writer.update(url) { existing in
            guard let existing else { return nil }
            var lines = existing.components(separatedBy: "\n")
            guard let index = lines.lastIndex(of: line) else { return nil }
            lines.remove(at: index)
            return lines.joined(separator: "\n")
        }
    }

    /// A review line's parts and whether it's ticked; nil for other lines.
    static func reviewItem(_ line: String) -> (fact: String, from: String?, confidence: Double, ticked: Bool)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let ticked: Bool
        if trimmed.hasPrefix("- [ ] ") { ticked = false } else if trimmed.lowercased().hasPrefix("- [x] ") { ticked = true } else { return nil }
        let parts = trimmed.dropFirst(6).components(separatedBy: separator)
        let fact = parts[0].trimmingCharacters(in: .whitespaces)
        guard !fact.isEmpty else { return nil }
        let from = parts.dropFirst().first { $0.hasPrefix("from ") }.map { String($0.dropFirst(5)) }
        let confidence = parts.dropFirst().first { $0.hasPrefix("confidence ") }.flatMap { Double($0.dropFirst(11)) } ?? 0.7
        return (fact, from, confidence, ticked)
    }

    /// Ticked review lines become facts and leave the queue; meetings' proposed memories join it.
    /// Returns how many facts were kept.
    @discardableResult
    public func processReview() async -> Int {
        // One pass at a time (review fix: two at once made one ticked line two notes); one asked for
        // meanwhile runs after.
        guard !processing else {
            reviewAgain = true
            return 0
        }
        processing = true
        defer { processing = false }
        var total = 0
        repeat {
            reviewAgain = false
            total += await reviewOnce()
        } while reviewAgain
        return total
    }

    private var processing = false
    private var reviewAgain = false

    private func reviewOnce() async -> Int {
        guard let vault = await vault(), vault.problems().isEmpty else { return 0 }
        await queueMeetingMemories(vault: vault)
        // Ticked template drafts move into the templates (MQ3); they never become facts.
        await TemplateDrafts.promoteTicked(vault: vault, writer: writer, review: "\(folder(vault))/Review.md")
        guard let url = vault.url(for: "\(folder(vault))/Review.md"), let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        let ticked = text.components(separatedBy: "\n").compactMap { line -> (line: String, fact: String, from: String?, confidence: Double)? in
            guard let item = Self.reviewItem(line), item.ticked, !TemplateDrafts.isDraftLine(line) else { return nil }
            return (line, item.fact, item.from, item.confidence)
        }
        var kept: [String] = []
        for item in ticked {
            // You approved it: saved as a fact whatever its words (or the known one confirmed).
            if (try? await saveApproved(item.fact, confidence: item.confidence, from: item.from, vault: vault)) != nil { kept.append(item.line) }
        }
        guard !kept.isEmpty else { return 0 }
        let done = kept
        do {
            try await writer.update(url) { existing in
                guard let existing else { return nil }
                return existing.components(separatedBy: "\n").filter { !done.contains($0) }.joined(separator: "\n")
            }
        } catch {
            // The lines stay ticked: the next pass finds their facts known and only confirms them.
            log.notice("The approved memories couldn't be taken off the review list yet", metadata: ["error": "\(error)"])
        }
        return done.count
    }

    /// Saves an approved fact, or confirms the known one (review fix: approving a known fact made a
    /// second note). Returns the note's file name.
    func saveApproved(_ fact: String, confidence: Double, from source: String?, vault: Vault) async throws -> String {
        let key = Self.normalized(fact)
        if let known = await facts().first(where: { Self.normalized($0.text) == key }), let url = vault.url(for: known.path) {
            let today = Calendar.dateParts(of: clock(), in: timeZone).day
            try await writer.update(url) { existing in
                guard let existing else { return nil }
                return FrontMatter.update(existing) { $0.set("confirmed", .raw(today)) }
            }
            return url.lastPathComponent
        }
        let name = Vault.safeFileName(String(fact.split(separator: " ").prefix(8).joined(separator: " ").trimmingCharacters(in: .punctuationCharacters)), limit: 80)
        let url = AgentPaths.freeName(for: vault.root.appending(path: "\(folder(vault))/Facts/\(name.isEmpty ? "Fact" : name).md"))
        let content = Self.factNote(fact, confidence: confidence, from: source, date: clock(), timeZone: timeZone)
        try await writer.update(url) { existing in existing ?? content }
        return url.lastPathComponent
    }

    /// The memories meeting summaries proposed (M1.6), into the review queue with their meeting.
    /// One the same meeting already queued (a summary written again proposes afresh), or that's
    /// already a fact, isn't queued again (review fix).
    func queueMeetingMemories(vault: Vault) async {
        guard let store, let proposed = try? await store.memoriesToQueue(), !proposed.isEmpty else { return }
        var done: [Int64] = []
        for memory in proposed {
            guard let id = memory.id else { continue }
            let earlier = (try? await store.memories(of: memory.meetingId)) ?? []
            let key = Self.normalized(memory.text)
            if earlier.contains(where: { $0.status == .queued && Self.normalized($0.text) == key }) {
                done.append(id)
                continue
            }
            let meeting = try? await store.meeting(id: memory.meetingId)
            let link = meeting?.notePath.map { "[[\(URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent)]]" } ?? meeting?.title.map { "the meeting \($0)" }
            if (try? await queue(memory.text, from: link, confidence: 0.6, vault: vault, why: "a meeting's proposal")) != nil { done.append(id) }
        }
        do {
            try await store.markMemoriesQueued(done)
        } catch {
            log.notice("Proposed memories couldn't be marked queued", metadata: ["error": "\(error)"])
        }
    }

    // MARK: Watching

    private var pending: Task<Void, Never>?

    /// The vault changed: the review queue is looked at once, 10 s later.
    public func changed() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            await self?.runPending()
        }
    }

    private func runPending() async {
        pending = nil
        await processReview()
    }

    // MARK: Helpers

    /// A note's text without its front matter.
    static func body(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---", let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return text
        }
        return lines[(end + 1)...].joined(separator: "\n")
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }
}

/// True once set; read after.
final class SetOnce: Sendable {
    private let state = Mutex(false)
    func set() { state.withLock { $0 = true } }
    var value: Bool { state.withLock { $0 } }
}
