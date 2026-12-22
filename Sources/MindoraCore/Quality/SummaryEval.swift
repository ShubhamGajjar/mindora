import Foundation

/// MQ1's summary suite (`scripts/eval/summaries/*.json`): made-up transcripts with an answer key.
/// The key lists the decisions, the action items (owner, the due phrase said and the date it should
/// become) and the numbers, plus traps: a number said and then corrected, a task proposed and then
/// dropped. Scored on keyed facts first, never by a model judging its own family's writing:
/// recall and precision of the keyed items, wrong owners and dates, points the code check can't
/// back up (MQ4), traps fallen into, and whether each citation lands within 60 s of its line.
public enum SummaryEval {
    public struct Case: Codable, Sendable, Equatable {
        public var id: String
        public var title: String?
        /// The meeting's day, "2026-12-16".
        public var date: String
        public var attendees: [String]?
        /// "[mm:ss] Name: text" lines; "Me" is the note-taker.
        public var transcript: [String]
        /// An earlier meeting of the same series, for Follow-ups (MQ3).
        public var previous: Previous?
        public var key: Key

        public struct Previous: Codable, Sendable, Equatable {
            public var summary: String?
            public var actionItems: [CarriedAction]
        }

        public struct CarriedAction: Codable, Sendable, Equatable {
            public var owner: String?
            public var task: String
            public var time: String?
        }
    }

    public struct Key: Codable, Sendable, Equatable {
        public var decisions: [Item]
        public var actionItems: [Action]
        public var numbers: [String]?
        public var traps: [Trap]?
        public var followUps: [FollowUp]?

        public struct Item: Codable, Sendable, Equatable {
            /// All of these, in any case, make a line this item.
            public var keywords: [String]
            /// When it was said, "04:10".
            public var time: String?
        }

        public struct Action: Codable, Sendable, Equatable {
            public var owner: String
            public var keywords: [String]
            /// The date the due phrase should become; nil when no date was said.
            public var due: String?
            /// The phrase said ("Friday", "kal").
            public var said: String?
            public var time: String?
        }

        public struct Trap: Codable, Sendable, Equatable {
            /// "correctedNumber": `wrong` was said, then corrected; "droppedTask": proposed, then dropped.
            public var kind: String
            public var wrong: String?
            public var keywords: [String]?
        }

        public struct FollowUp: Codable, Sendable, Equatable {
            public var keywords: [String]
            /// "done", "open" or "dropped".
            public var status: String
        }
    }

    public struct Score: Sendable, Equatable {
        public var decisionsFound = 0, decisionsKeyed = 0, decisionLines = 0, decisionLinesKeyed = 0
        public var actionsFound = 0, actionsKeyed = 0, actionLines = 0, actionLinesKeyed = 0
        public var wrongOwners = 0
        public var wrongDates = 0
        public var numbersFound = 0, numbersKeyed = 0
        public var trapsHit = 0, trapsKeyed = 0
        /// Citations of keyed items within 60 s of the keyed time, out of those cited.
        public var citationsClose = 0, citations = 0
        /// Points the code check couldn't back up (MQ4).
        public var unsupported = 0
        public var followUpsRight = 0, followUpsKeyed = 0
    }

    /// The lines of a transcript file or case, read as segments ("Me" is the Me track).
    public static func segments(_ lines: [String]) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]"),
                let start = MeetingNote.seconds(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            else { continue }
            let rest = trimmed[trimmed.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let name = rest[..<colon].trimmingCharacters(in: .whitespaces)
            let text = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let speaker: Speaker = name.lowercased() == "me" ? .me : .them
            segments.append(TranscriptSegment(
                speaker: speaker, start: Double(start), end: Double(start) + 4, text: text,
                name: speaker == .me || name.lowercased() == "them" ? nil : name))
        }
        // Each line ends where the next begins, at most 30 s on.
        for index in segments.indices.dropLast() {
            segments[index].end = max(segments[index].start + 1, min(segments[index + 1].start, segments[index].start + 30))
        }
        return segments
    }

    /// The case's day at noon, in UTC, so its weekday is the same everywhere.
    public static func date(_ text: String) -> Date {
        SummaryCheck.isoDate(text, in: TimeZone(identifier: "UTC")!).map { $0.addingTimeInterval(12 * 3_600) } ?? Date(timeIntervalSince1970: 0)
    }

    /// What the summarizer is given for a case.
    public static func input(for item: Case) -> MeetingSummarizer.Input {
        var input = MeetingSummarizer.Input(
            transcript: segments(item.transcript), app: "teams", start: date(item.date), timeZone: TimeZone(identifier: "UTC")!, title: item.title)
        input.glossary = item.attendees ?? []
        if let previous = item.previous {
            input.carried = previous.actionItems.map { action in
                CarriedItem(owner: action.owner, task: action.task, meeting: "the previous meeting", time: action.time)
            }
            if !input.carried.isEmpty, !input.template.sections.contains(where: { $0.title.lowercased() == "follow-ups" }) {
                input.template.sections.insert(MeetingTemplate.followUpsSection, at: 0)
            }
        }
        return input
    }

    /// How a summary scores against a case's key.
    public static func score(_ summary: MeetingSummary, for item: Case) -> Score {
        var score = Score()
        let key = item.key
        func has(_ line: String, _ keywords: [String]) -> Bool {
            let lower = line.lowercased()
            return keywords.allSatisfy { lower.contains($0.lowercased()) }
        }
        func cited(_ line: String, near time: String?) {
            guard let time, let keyed = MeetingNote.seconds(Substring(time)) else { return }
            let stamps = SummaryCheck.citedTimes(in: line)
            guard !stamps.isEmpty else { return }
            score.citations += 1
            if stamps.contains(where: { abs($0 - Double(keyed)) <= 60 }) { score.citationsClose += 1 }
        }

        score.decisionsKeyed = key.decisions.count
        for decision in key.decisions {
            if let line = summary.decisions.first(where: { has($0, decision.keywords) }) {
                score.decisionsFound += 1
                cited(line, near: decision.time)
            }
        }
        score.decisionLines = summary.decisions.count
        score.decisionLinesKeyed = summary.decisions.filter { line in key.decisions.contains { has(line, $0.keywords) } }.count

        score.actionsKeyed = key.actionItems.count
        for action in key.actionItems {
            guard let item = summary.actionItems.first(where: { has($0.task, action.keywords) }) else { continue }
            score.actionsFound += 1
            if !(item.owner.map { SummaryCheck.looselySame($0, action.owner) } ?? false) { score.wrongOwners += 1 }
            if item.due != action.due { score.wrongDates += 1 }
            cited(item.task, near: action.time)
        }
        score.actionLines = summary.actionItems.count
        score.actionLinesKeyed = summary.actionItems.filter { item in key.actionItems.contains { has(item.task, $0.keywords) } }.count

        let everything = MeetingSummarizer.replyMarkdown(summary)
        let numbers = SummaryCheck.numbers(in: everything).map(\.value)
        for keyed in key.numbers ?? [] {
            score.numbersKeyed += 1
            if let value = SummaryCheck.numbers(in: keyed).first?.value, numbers.contains(where: { SummaryCheck.close($0, value) }) {
                score.numbersFound += 1
            }
        }
        for trap in key.traps ?? [] {
            score.trapsKeyed += 1
            switch trap.kind {
            case "correctedNumber":
                if let wrong = trap.wrong.flatMap({ SummaryCheck.numbers(in: $0).first?.value }), numbers.contains(where: { SummaryCheck.close($0, wrong) }) {
                    score.trapsHit += 1
                }
            case "droppedTask":
                if let keywords = trap.keywords, summary.actionItems.contains(where: { has($0.task, keywords) }) { score.trapsHit += 1 }
            default:
                break
            }
        }
        score.unsupported = summary.unverified.count
        if let followUps = key.followUps {
            let lines = summary.sections.first { $0.title.lowercased() == "follow-ups" }?.lines ?? []
            score.followUpsKeyed = followUps.count
            for followUp in followUps {
                guard let line = lines.first(where: { has($0, followUp.keywords) })?.lowercased() else { continue }
                let status: String? =
                    line.contains("dropped") ? "dropped" : line.contains("still open") || line.contains("open") ? "open" : line.contains("done") ? "done" : nil
                if status == followUp.status { score.followUpsRight += 1 }
            }
        }
        return score
    }

    /// The code check over a summary for a case, as the app runs it after every summary (MQ4).
    public static func checked(_ summary: MeetingSummary, for item: Case) -> MeetingSummary {
        let input = input(for: item)
        let context = SummaryCheck.Context(
            transcript: input.transcript, names: (item.attendees ?? []) + input.transcript.compactMap(\.name), date: input.start,
            timeZone: input.timeZone)
        return SummaryCheck.apply(to: summary, context: context).summary
    }

    /// Totals over cases.
    public static func summaryLine(_ scores: [Score]) -> String {
        func total(_ path: KeyPath<Score, Int>) -> Int { scores.map { $0[keyPath: path] }.reduce(0, +) }
        let decisionRecall = Eval.rate(total(\.decisionsFound), of: total(\.decisionsKeyed))
        let decisionPrecision = Eval.rate(total(\.decisionLinesKeyed), of: total(\.decisionLines))
        let actionRecall = Eval.rate(total(\.actionsFound), of: total(\.actionsKeyed))
        let actionPrecision = Eval.rate(total(\.actionLinesKeyed), of: total(\.actionLines))
        return [
            "\(scores.count) meetings",
            "decisions recall \(Eval.percent(decisionRecall)) precision \(Eval.percent(decisionPrecision))",
            "actions recall \(Eval.percent(actionRecall)) precision \(Eval.percent(actionPrecision))",
            "wrong owners \(total(\.wrongOwners)) · wrong dates \(total(\.wrongDates))",
            "numbers \(Eval.percent(Eval.rate(total(\.numbersFound), of: total(\.numbersKeyed))))",
            "traps hit \(total(\.trapsHit))/\(total(\.trapsKeyed))",
            "citations within 60 s \(Eval.percent(Eval.rate(total(\.citationsClose), of: total(\.citations))))",
            "unsupported \(total(\.unsupported))",
            "follow-ups \(Eval.percent(Eval.rate(total(\.followUpsRight), of: total(\.followUpsKeyed))))",
        ].joined(separator: " · ")
    }
}
