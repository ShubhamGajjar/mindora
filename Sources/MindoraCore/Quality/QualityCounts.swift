import Foundation
import GRDB

/// The names MQ1 counts under, in `stat_counter`: numbers only, never text. Each starts with its
/// feature's prefix, so Today › Statistics' Reset for that feature clears them too.
extension StatName {
    // MARK: Dictation: how much of what Mindora typed you changed (the post-edit rate).

    /// Dictations whose field was read back with the typed text still found in it.
    public static let dictationEditChecked = "dictation.edit.checked"
    /// Dictations whose field couldn't be read back, or no longer held the text (sent, cleared).
    public static let dictationEditUnread = "dictation.edit.unread"
    /// Words typed, in dictations that were read back.
    public static let dictationEditWords = "dictation.edit.words"
    /// Words you changed in those within 30 seconds.
    public static let dictationEditChanged = "dictation.edit.changed"
    /// The romanizer was asked to write Hindi or Gujarati in Latin letters.
    public static let dictationRomanized = "dictation.romanize.asked"
    /// It didn't answer in time or usably, so plain transliteration was typed.
    public static let dictationRomanizeFallback = "dictation.romanize.fallback"
    /// Romanized words swapped to the spelling you use (MQ5).
    public static let dictationRespelled = "dictation.romanize.respelled"

    /// "dictation.edit.words.cat.chat"
    public static func dictationEdit(_ base: String, category: AppCategory) -> String { "\(base).cat.\(category.rawValue)" }
    /// "dictation.edit.words.lang.Hinglish"
    public static func dictationEdit(_ base: String, language: String) -> String { "\(base).lang.\(counterPart(language))" }

    // MARK: Autocomplete: shown, taken, and still there 30 seconds later.

    public static let autocompleteShown = "autocomplete.q.shown"
    public static let autocompleteTaken = "autocomplete.q.taken"
    /// Taken suggestions whose field could be read again 30 seconds later.
    public static let autocompleteChecked = "autocomplete.q.checked"
    /// Of those, still there.
    public static let autocompleteKept = "autocomplete.q.kept"
    /// Replays of your typing (MQ1): cases tried, and the first word right.
    public static let replayCases = "autocomplete.replay.cases"
    public static let replayFirstWord = "autocomplete.replay.firstWord"
    /// Replays with no suggestion at all.
    public static let replayEmpty = "autocomplete.replay.empty"

    /// "autocomplete.q.shown.pos.midWord", ".cat.chat", ".model.gemma-4-e2b".
    public static func autocomplete(_ base: String, position: SuggestionPosition) -> String { "\(base).pos.\(position.rawValue)" }
    public static func autocomplete(_ base: String, category: AppCategory) -> String { "\(base).cat.\(category.rawValue)" }
    public static func autocomplete(_ base: String, model: String) -> String { "\(base).model.\(counterPart(model))" }

    // MARK: Meetings

    /// Summaries written (first ones and rewrites).
    public static let meetingSummaries = "meetings.q.summaries"
    /// Summaries you edited in the note (counted once a meeting).
    public static let meetingEdited = "meetings.q.edited"
    public static let meetingRewrites = "meetings.q.rewrites"
    public static let meetingRenames = "meetings.q.renames"
    public static let meetingTicked = "meetings.q.ticked"
    /// MQ4: points checked against the transcript, and those flagged.
    public static let meetingChecked = "meetings.q.checked"
    public static let meetingFlagged = "meetings.q.flagged"
    /// Flagged points the local model found supported (back in place) or corrected.
    public static let meetingRestored = "meetings.q.restored"
    public static let meetingCorrected = "meetings.q.corrected"
    /// Due dates taken off because no date was said near the task.
    public static let meetingDueDropped = "meetings.q.dueDropped"

    /// "meetings.q.edited.series": split by how the template was picked (MQ3).
    public static func meeting(_ base: String, reason: TemplateReason) -> String { "\(base).\(reason.rawValue)" }

    /// A model's or language's name made safe for a counter's name: letters, digits, "-", "_" and ".".
    static func counterPart(_ text: String) -> String {
        let cleaned = text.lowercased().map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "-" }
        return String(String(cleaned).prefix(60))
    }
}

/// Where a suggestion was asked for (MQ1), for splitting autocomplete's counts.
public enum SuggestionPosition: String, Codable, Sendable, CaseIterable {
    /// An empty line or a list marker (R5a's open start).
    case openStart
    /// Right after a space.
    case afterSpace
    /// In the middle of a word.
    case midWord
    /// Right after punctuation.
    case afterPunctuation

    public static func of(_ before: String) -> SuggestionPosition {
        if CompletionText.atOpenStart(before) { return .openStart }
        if SuggestionText.endsMidWord(before) { return .midWord }
        if let last = before.last, last.isWhitespace { return .afterSpace }
        return .afterPunctuation
    }
}

/// Adds counts up in memory and writes them in one go every so often (MQ1): a suggestion shown
/// while typing mustn't cost a database write of its own. Counts only.
public actor StatBatcher {
    private let store: Store
    private let now: @Sendable () -> Date
    private var pending: [String: Int] = [:]
    private var flushing: Task<Void, Never>?
    /// Written once this many names are waiting, else on the timer.
    static let limit = 48

    /// How long counts wait before they're written.
    private let interval: Duration

    public init(store: Store, now: @escaping @Sendable () -> Date = Date.init, interval: Duration = .seconds(30)) {
        self.store = store
        self.now = now
        self.interval = interval
    }

    public func add(_ name: String, _ amount: Int = 1) {
        guard amount != 0 else { return }
        pending[name, default: 0] += amount
        if pending.count >= Self.limit {
            Task { await flush() }
        } else if flushing == nil {
            scheduleFlush()
        }
    }

    private func scheduleFlush() {
        let interval = interval
        flushing = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            await self?.flush(fromTimer: true)
        }
    }

    /// Several names at once, each by `amount`.
    public func add(_ names: [String], _ amount: Int = 1) {
        for name in names { add(name, amount) }
    }

    /// Writes what's waiting now.
    public func flush() async { await flush(fromTimer: false) }

    /// The timer's own flush must not cancel the task it runs in: the write would then throw
    /// CancellationError and nothing would be written until the name limit (review fix).
    private func flush(fromTimer: Bool) async {
        if !fromTimer { flushing?.cancel() }
        flushing = nil
        guard !pending.isEmpty else { return }
        let counts = pending
        pending = [:]
        do {
            try await store.countStats(counts, at: now())
        } catch {
            // Kept for the next try rather than lost.
            for (name, amount) in counts { pending[name, default: 0] += amount }
            if flushing == nil { scheduleFlush() }
        }
    }

    /// For tests.
    var waiting: [String: Int] { pending }
}

extension Store {
    /// Adds several counts to today's in one write.
    public func countStats(_ counts: [String: Int], at date: Date = Date(), calendar: Calendar = .statsDays) async throws {
        let counts = counts.filter { $0.value != 0 }
        guard !counts.isEmpty else { return }
        let day = AutocompleteStatsDelta.day(of: date, calendar: calendar)
        try await writer.write { db in
            for (name, amount) in counts { try Self.count(db, name: name, amount: amount, day: day) }
        }
    }
}
