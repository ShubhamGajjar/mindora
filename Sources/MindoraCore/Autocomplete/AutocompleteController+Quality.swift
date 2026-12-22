import Foundation

/// Where autocomplete's MQ1 counts go: numbers only, never text (`StatBatcher` in the app).
public protocol AutocompleteQualityRecording: Sendable {
    func record(_ names: [String]) async
}

extension StatBatcher: AutocompleteQualityRecording {
    public func record(_ names: [String]) async { add(names) }
}

/// A taken suggestion waiting to be looked for again 30 seconds on (MQ1's "kept").
struct KeptCheck: Sendable {
    var field: String
    var chunk: String
    var at: Double
    /// The counter names it was taken under, as "autocomplete.q.taken…".
    var names: [String]
}

extension AutocompleteController {
    /// How long a taken suggestion must last to count as kept.
    static let keptAfter: Double = 30

    /// Counts shown, taken and kept suggestions (MQ1), by position, kind of app and model.
    public func useQuality(_ recorder: any AutocompleteQualityRecording) {
        qualityRecorder = recorder
    }

    func applyQuality(_ settings: MindoraConfig.Quality) {
        quality = settings
    }

    /// "autocomplete.q.shown", and the same split by where it was asked, the app's kind and the model.
    func qualityNames(_ base: String, context: TextContext, model: String?) -> [String] {
        var names = [
            base, StatName.autocomplete(base, position: SuggestionPosition.of(context.before)),
            StatName.autocomplete(base, category: AppCategory.of(bundleID: context.bundleID, url: context.host)),
        ]
        if let model, !model.isEmpty { names.append(StatName.autocomplete(base, model: model)) }
        return names
    }

    func noteShown(_ context: TextContext, model: String?) {
        guard quality.measure, let recorder = qualityRecorder else { return }
        let names = qualityNames(StatName.autocompleteShown, context: context, model: model)
        Task { await recorder.record(names) }
    }

    /// A suggestion taken: counted, and looked for again in 30 seconds.
    func noteTaken(_ context: TextContext, chunk: String, model: String?, at now: Double) {
        guard quality.measure, let recorder = qualityRecorder else { return }
        let names = qualityNames(StatName.autocompleteTaken, context: context, model: model)
        Task { await recorder.record(names) }
        let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        keptChecks.append(KeptCheck(field: Self.fieldKey(context), chunk: trimmed, at: now, names: names))
        if keptChecks.count > 20 { keptChecks.removeFirst(keptChecks.count - 20) }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.keptAfter + 0.5))
            await self?.checkKept()
        }
    }

    /// The taken suggestions now 30 seconds old: still in their field (counted kept), or gone. One
    /// whose field isn't focused any more can't be read again, so it isn't counted either way.
    func checkKept() {
        guard let now = currentFieldText() else {
            keptChecks.removeAll { _ in true }
            return
        }
        var names: [String] = []
        keptChecks.removeAll { check in
            guard now.now - check.at >= Self.keptAfter else { return false }
            guard check.field == now.field else { return true }
            let checked = check.names.map { $0.replacingOccurrences(of: StatName.autocompleteTaken, with: StatName.autocompleteChecked) }
            names += checked
            if now.text.contains(check.chunk) {
                names += check.names.map { $0.replacingOccurrences(of: StatName.autocompleteTaken, with: StatName.autocompleteKept) }
            }
            return true
        }
        guard !names.isEmpty, let recorder = qualityRecorder else { return }
        let found = names
        Task { await recorder.record(found) }
    }

    /// Your "About you" lines, with this kind of app's own (MQ5).
    func instructions(for context: TextContext) -> String {
        let base = settings(\.personalization.instructions)
        let category = AppCategory.of(bundleID: context.bundleID, url: context.host)
        guard let extra = quality.autocompleteInstructions[category.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty
        else { return base }
        return base.isEmpty ? extra : base + "\n" + extra
    }

    /// The kind of app whose word counts weigh in, when that's on (MQ5).
    func wordChoiceCategory(_ context: TextContext) -> AppCategory? {
        quality.categoryWordCounts ? AppCategory.of(bundleID: context.bundleID, url: context.host) : nil
    }
}
