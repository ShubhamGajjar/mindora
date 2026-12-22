import Foundation

struct QualityReportParams: Codable, Sendable {
    /// Days back, today included (30 when left out).
    var days: Int?
}

struct DraftTemplateParams: Codable, Sendable {
    var meetingID: String?
    /// "series", "person" or "type" ("series" when left out).
    var scope: String?
}

struct DraftTemplateResult: Codable, Sendable {
    /// The draft, vault-relative; it waits for a tick in `Memory/Review.md`.
    var path: String
}

/// A kind of app's measured style (MQ5): numbers and the card's rules, never a word you wrote.
struct StyleTraitsInfo: Codable, Sendable {
    var category: String
    var samples: Int
    var lowercaseStarts: Double
    var noFinalPeriod: Double
    var emoji: Double
    var mixedLanguage: Double
    var sentenceWords: Double
    var rules: [String]
}

extension QualityReport {
    /// The report as flat numbers for the local API: rates 0…1 and counts.
    public var numbers: [String: Double] {
        var numbers: [String: Double] = [
            "dictation.checked": Double(dictationsChecked), "dictation.unread": Double(dictationsUnread),
            "dictation.wordsTyped": Double(postEdit.total), "dictation.wordsChanged": Double(postEdit.part),
            "dictation.romanized": Double(romanizer.total), "dictation.romanizeFallbacks": Double(romanizer.part),
            "dictation.respelled": Double(respelled), "autocomplete.shown": Double(acceptance.total), "autocomplete.taken": Double(acceptance.part),
            "autocomplete.checked": Double(keeping.total), "autocomplete.kept": Double(keeping.part), "replay.cases": Double(replay.total),
            "replay.firstWord": Double(replay.part), "meetings.summaries": Double(summaries), "meetings.edited": Double(edited),
            "meetings.rewrites": Double(rewrites), "meetings.renames": Double(renames), "meetings.ticked": Double(ticked),
            "meetings.pointsChecked": Double(flags.total), "meetings.pointsFlagged": Double(flags.part), "meetings.restored": Double(restored),
            "meetings.corrected": Double(corrected), "meetings.dueDropped": Double(dueDropped),
        ]
        func rate(_ key: String, _ split: Split) { if let value = split.rate { numbers[key] = value } }
        rate("dictation.postEditRate", postEdit)
        rate("dictation.romanizeFallbackRate", romanizer)
        rate("autocomplete.acceptRate", acceptance)
        rate("autocomplete.keptRate", keeping)
        rate("replay.firstWordRate", replay)
        rate("meetings.flagRate", flags)
        for (category, split) in postEditByCategory { rate("dictation.postEditRate.\(category.rawValue)", split) }
        for (position, split) in acceptanceByPosition { rate("autocomplete.acceptRate.\(position.rawValue)", split) }
        for (category, split) in acceptanceByCategory { rate("autocomplete.acceptRate.\(category.rawValue)", split) }
        for (reason, split) in editedByReason { rate("meetings.editRate.\(reason.rawValue)", split) }
        return numbers
    }
}

extension JSONRPCRouter {
    /// Registers `quality.report` (MQ1's numbers for the last N days), `quality.style` (MQ5's
    /// measured traits) and `meetings.draftTemplate` (MQ3's "Save as template for…"). Numbers and
    /// rules only; never a word anyone wrote or said.
    public func installQualityAPI(store: Store, meetings: MeetingService, profiles: PersonalProfiles?) {
        register("quality.report", params: QualityReportParams.self) { params in
            let days = max(1, min(params.days ?? 30, 3_650))
            let start = Calendar.statsDays.date(byAdding: .day, value: -(days - 1), to: Calendar.statsDays.startOfDay(for: Date())) ?? Date()
            let day = AutocompleteStatsDelta.day(of: start)
            return QualityReport.build(try await store.statCounters(from: day), from: day).numbers
        }
        register("quality.style") { () async -> [StyleTraitsInfo] in
            guard let profiles else { return [] }
            return await profiles.allTraits().sorted { $0.key.rawValue < $1.key.rawValue }.map { category, traits in
                StyleTraitsInfo(
                    category: category.rawValue, samples: traits.samples, lowercaseStarts: traits.lowercaseStarts, noFinalPeriod: traits.noFinalPeriod,
                    emoji: traits.emoji, mixedLanguage: traits.mixedLanguage, sentenceWords: traits.sentenceWords, rules: traits.rules)
            }
        }
        register("meetings.draftTemplate", params: DraftTemplateParams.self) { params in
            let scope = TemplateDrafts.Scope(rawValue: params.scope ?? "series") ?? .series
            let id: String
            if let given = params.meetingID {
                id = given
            } else {
                guard let latest = try await meetings.latestMeeting() else { throw JSONRPCError.invalidParams("No meetings yet.") }
                id = latest.id
            }
            do {
                return DraftTemplateResult(path: try await meetings.draftTemplate(meetingID: id, scope: scope))
            } catch let error as MCPToolError {
                throw JSONRPCError.invalidParams(error.message)
            }
        }
    }
}
