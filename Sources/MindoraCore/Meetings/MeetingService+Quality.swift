import Foundation
import Logging

/// What MQ1–MQ4 need from the app: the router for the two short local requests (rule 7's pick and
/// the second look at flagged points), the note-taker's profile, the counts, and the battery.
public struct MeetingQualityHooks: Sendable {
    public var complete: (@Sendable (ChatRequest) async throws -> ChatReply)?
    /// The start of `Memory/Profile.md`.
    public var profile: (@Sendable () async -> String?)?
    public var stats: StatBatcher?
    /// Whether the Mac runs on battery now: the second look waits for power.
    public var onBattery: @Sendable () -> Bool
    /// Where the recording's word list lives while it records (MQ2); the speech models read it.
    public var liveTerms: LiveMeetingTerms

    public init(
        complete: (@Sendable (ChatRequest) async throws -> ChatReply)? = nil, profile: (@Sendable () async -> String?)? = nil,
        stats: StatBatcher? = nil, onBattery: @escaping @Sendable () -> Bool = { false }, liveTerms: LiveMeetingTerms = .shared
    ) {
        self.complete = complete
        self.profile = profile
        self.stats = stats
        self.onBattery = onBattery
        self.liveTerms = liveTerms
    }
}

extension MeetingService {
    /// The local model's second look at a summary's flagged points (MQ4), plugged in.
    public static let summaryCheckJob = "summaryCheck"

    /// Sets the hooks above; call once at launch, before the queue starts.
    public func useQuality(_ hooks: MeetingQualityHooks) {
        quality = hooks
    }

    func count(_ names: [String], by amount: Int = 1) async {
        guard let stats = quality.stats, await config.config.quality.measure else { return }
        await stats.add(names, amount)
    }

    // MARK: Series (MQ3)

    /// The meeting's series: the one it was put in when it started (a recurring calendar event),
    /// else by its title and people. Nil for a meeting without a title of its own.
    func ensureSeries(_ meeting: StoredMeeting) async -> StoredSeries? {
        if let key = try? await store.meetingQuality(meeting.id)?.seriesKey, let series = try? await store.series(key: key) { return series }
        let title = meeting.eventID != nil || meeting.customTitle ? meeting.title : nil
        guard let title, let key = SeriesKey.make(eventID: nil, recurring: false, title: title, attendees: meeting.attendees ?? []) else { return nil }
        return try? await store.assignSeries(meetingID: meeting.id, key: key, name: title, calendarID: meeting.eventID, at: meeting.start)
    }

    /// The template and why (MQ3's order), the series, and the reason recorded for the meeting.
    func pickTemplate(
        _ meeting: StoredMeeting, transcript: [TranscriptSegment], request: SummaryRequest, config: MindoraConfig, vault: Vault?
    ) async -> (template: MeetingTemplate, reason: TemplateReason, series: StoredSeries?) {
        let series = await ensureSeries(meeting)
        let eventTitle = meeting.eventID != nil || meeting.customTitle ? meeting.title : nil
        // A rewrite keeps the summary's template unless it asks for another.
        let asked = request.template ?? (request.instruction != nil ? meeting.summary?.template : nil)
        let people = meeting.attendees?.isEmpty == false ? meeting.attendees! : Array(Set(transcript.compactMap(\.name))).sorted()
        let picker = TemplatePicker.Meeting(title: eventTitle, series: series?.name, binding: series?.template, people: people)
        var classify: TemplatePicker.Classifier?
        if let complete = quality.complete {
            classify = { @Sendable types in
                guard let reply = try? await complete(TemplatePicker.classifierRequest(types, transcript: transcript, title: eventTitle)) else { return nil }
                return TemplatePicker.template(named: reply.text, among: types)
            }
        }
        var (template, reason) = await TemplatePicker.choose(
            asked: asked, defaultName: config.meetings.template, meeting: picker, among: Self.templates(vault), transcript: transcript, classify: classify)
        // A rewrite that keeps the template keeps how it was picked.
        if reason == .asked, request.template == nil, let earlier = try? await store.meetingQuality(meeting.id)?.templateReason { reason = earlier }
        let chosen = (template.name, reason)
        _ = try? await store.updateMeetingQuality(meeting.id) { row in
            row.template = chosen.0
            row.templateReason = chosen.1
        }
        // Choosing a template in a Rewrite teaches the series (rule 2); "Same as now" doesn't.
        if let series, let asked = request.template, !asked.isEmpty {
            let name = template.name
            _ = try? await store.updateSeries(key: series.key) { $0.template = name }
        }
        if template.carry, !template.sections.contains(where: { $0.title.lowercased() == "follow-ups" }) {
            template.sections.insert(MeetingTemplate.followUpsSection, at: 0)
        }
        return (template, reason, series)
    }

    /// The prompt's individual parts (MQ2, MQ3): names and terms, the note-taker, what people's notes
    /// say, carried items and earlier summaries. Returns whether a People note asks to stay on the Mac.
    func addIndividualContext(
        _ input: inout MeetingSummarizer.Input, meeting: StoredMeeting, template: MeetingTemplate, series: StoredSeries?, config: MindoraConfig,
        vault: Vault?
    ) async -> Bool {
        var local = false
        let people = meeting.attendees?.isEmpty == false ? meeting.attendees! : Array(Set(input.transcript.compactMap(\.name))).sorted()
        var aliases: [String] = []
        if let vault, vault.problems().isEmpty {
            let notes = PeopleNotes(vault: vault, writer: writer)
            // Every attendee's note is checked for `privacy: local` (MQ review fix: only the first 12
            // were); only the first 12 add their words to the prompt.
            for (index, person) in Array(Set(people + template.people)).sorted().enumerated() {
                guard let text = notes.note(named: person) else { continue }
                let about = PeopleNotes.forMeetingNotes(text)
                if about.local { local = true }
                guard index < 12 else { continue }
                if let words = about.text { input.aboutPeople.append("\(person): \(words)") }
                aliases += PeopleNotes.aliases(text)
            }
        }
        if let profile = await quality.profile?() {
            let trimmed = profile.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { input.noteTaker = String(trimmed.prefix(600)) }
        }
        if config.quality.contextualWords {
            let slideTerms = input.slides.flatMap { ContextualVocabulary.slideTerms(title: $0.title, text: $0.text) }
            input.glossary = ContextualVocabulary.meeting(
                attendees: meeting.attendees ?? [], roster: Array(Set(input.transcript.compactMap(\.name))).sorted(), aliases: aliases,
                templateWords: template.words, seriesTerms: series?.terms ?? [], slideTerms: slideTerms, customWords: config.meetings.customWords,
                title: input.title
            ).map(\.text)
        }
        let earlier = await earlierMeetings(meeting, series: series, template: template)
        if template.carry { input.carried = Self.carried(from: earlier) }
        if template.previous > 0 {
            input.earlier = earlier.prefix(template.previous).compactMap { Self.shortSummary($0, timeZone: input.timeZone) }
        }
        return local
    }

    /// The series' earlier meetings, or for a person's template the earlier meetings with them; newest first.
    func earlierMeetings(_ meeting: StoredMeeting, series: StoredSeries?, template: MeetingTemplate) async -> [StoredMeeting] {
        if let series, template.series != nil || template.people.isEmpty {
            return (try? await store.seriesMeetings(key: series.key, before: meeting.start, limit: 6)) ?? []
        }
        guard !template.people.isEmpty else { return [] }
        let wanted = Set(template.people.map(TemplatePicker.personKey))
        let recent = (try? await store.recentMeetings(limit: 200, before: meeting.start)) ?? []
        return Array(recent.filter { other in
            (other.attendees ?? []).contains { wanted.contains(TemplatePicker.personKey($0)) }
        }.prefix(6))
    }

    /// Open action items from earlier meetings, newest first, at most ten, each once.
    static func carried(from meetings: [StoredMeeting]) -> [CarriedItem] {
        var items: [CarriedItem] = []
        var seen = Set<String>()
        for meeting in meetings {
            for item in meeting.summary?.actionItems ?? [] where !item.done {
                let task = SummaryCheck.withoutTimes(item.task).trimmingCharacters(in: .whitespaces)
                let key = Eval.words(task).joined(separator: " ")
                guard !task.isEmpty, !seen.contains(key) else { continue }
                seen.insert(key)
                let time = SummaryCheck.citedTimes(in: item.task).first.map(MeetingClock.text)
                items.append(CarriedItem(owner: item.owner, task: task, meeting: dayLabel(meeting.start), time: time))
                if items.count == 10 { return items }
            }
        }
        return items
    }

    /// "Tue 9 Dec".
    static func dayLabel(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE d MMM"
        return formatter.string(from: date)
    }

    /// An earlier meeting's Summary and Decisions, at most 1,500 characters.
    static func shortSummary(_ meeting: StoredMeeting, timeZone: TimeZone) -> String? {
        guard let summary = meeting.summary, !summary.summary.isEmpty else { return nil }
        var text = "\(dayLabel(meeting.start, timeZone: timeZone)): \(summary.summary)"
        if !summary.decisions.isEmpty { text += "\nDecisions: " + summary.decisions.map(SummaryCheck.withoutTimes).joined(separator: "; ") }
        return String(text.prefix(1_500))
    }

    // MARK: After a summary (MQ1, MQ2, MQ4)

    /// What runs once a summary is written: the code check (MQ4), the series' terms and language
    /// (MQ2, MQ3), and the counts (MQ1). Returns the summary to keep.
    func afterSummary(
        _ summary: MeetingSummary, input: MeetingSummarizer.Input, meeting: StoredMeeting, request: SummaryRequest, config: MindoraConfig
    ) async -> MeetingSummary {
        var summary = summary
        let reason = (try? await store.meetingQuality(meeting.id))?.templateReason ?? .general
        var names = [StatName.meetingSummaries, StatName.meeting(StatName.meetingSummaries, reason: reason)]
        if request.instruction != nil {
            names += [StatName.meetingRewrites, StatName.meeting(StatName.meetingRewrites, reason: reason)]
            _ = try? await store.updateMeetingQuality(meeting.id) { $0.rewrites += 1 }
            if let key = try? await store.meetingQuality(meeting.id)?.seriesKey { _ = try? await store.updateSeries(key: key) { $0.rewrites += 1 } }
        }
        await count(names)
        if config.quality.checkSummaries, !summary.unformatted {
            let context = checkContext(meeting: meeting, input: input)
            let checked = SummaryCheck.apply(to: summary, context: context)
            summary = checked.summary
            let report = checked.report
            let flagged = summary.unverified.count
            _ = try? await store.updateMeetingQuality(meeting.id) { row in
                row.checked = report.checked
                row.flagged = flagged
            }
            await count([StatName.meetingChecked], by: report.checked)
            await count([StatName.meetingFlagged], by: report.flagged)
            await count([StatName.meetingDueDropped], by: report.dueDropped)
            // A rewrite never drops what was under "Not found in the transcript": the rewrite's
            // prompt doesn't carry those points, so any it didn't bring back stay listed (MQ review fix).
            if let previous = input.previous {
                let written = MeetingSummarizer.replyMarkdown(summary)
                for point in previous.unverified
                where !summary.unverified.contains(where: { $0.text == point.text }) && !written.contains(point.text) {
                    summary.unverified.append(point)
                }
            }
            if !summary.unverified.isEmpty, config.quality.recheckFlagged, quality.complete != nil {
                _ = try? await jobs.enqueue(Self.summaryCheckJob, payload: meeting.id)
            }
        }
        // The series learns this meeting's terms (MQ2), once per meeting, and may be due a template (MQ3).
        if let key = try? await store.meetingQuality(meeting.id)?.seriesKey {
            if request.instruction == nil, request.template == nil, meeting.summary == nil {
                let learned = ContextualVocabulary.learned((try? await store.series(key: key))?.terms ?? [], from: input.transcript)
                let language = config.meetings.language
                _ = try? await store.updateSeries(key: key) { series in
                    series.terms = learned
                    series.language = language
                }
            }
            if request.instruction != nil { await proposeTemplateIfDue(meeting.id) }
        }
        return summary
    }

    /// What a summary's points are checked against: the transcript, the slides, and every name known.
    func checkContext(meeting: StoredMeeting, input: MeetingSummarizer.Input) -> SummaryCheck.Context {
        SummaryCheck.Context(
            transcript: input.transcript, slides: input.slides,
            names: (meeting.attendees ?? []) + input.transcript.compactMap(\.name) + input.glossary, date: input.start, timeZone: input.timeZone)
    }

    // MARK: The second look (MQ4)

    /// The local model's second look at each flagged point, with the transcript around it: one it
    /// finds supported goes back in its section; a correction that passes the code check replaces
    /// it. Waits while the Mac runs on battery. A summary rewritten meanwhile is left alone.
    func runSummaryCheck(meetingID: String) async throws {
        guard let complete = quality.complete else { return }
        if quality.onBattery() { throw JobDeferral(after: 1_800, reason: "the Mac is on battery") }
        guard let meeting = try await store.meeting(id: meetingID), meeting.trashedAt == nil, let summary = meeting.summary,
            !summary.unverified.isEmpty
        else { return }
        let transcript = try await store.segments(of: meetingID)
        let slides = try await store.slides(of: meetingID).map {
            MeetingSummarizer.Slide(number: $0.number, start: $0.start, title: $0.title, text: $0.text, repeats: $0.repeats)
        }
        var input = MeetingSummarizer.Input(transcript: transcript, app: meeting.app, start: meeting.start, slides: slides)
        input.glossary = (meeting.attendees ?? [])
        let context = checkContext(meeting: meeting, input: input)
        var updated = summary
        var restored = 0, corrected = 0
        for point in summary.unverified {
            let window = SummaryCheck.window(times: SummaryCheck.citedTimes(in: point.text), slides: [], context: context)
            guard !window.isEmpty else { continue }
            let reply: ChatReply
            do {
                reply = try await complete(SummaryRecheck.request(point: point.text, window: window))
            } catch where Self.isTransient(error) {
                throw error
            } catch {
                continue
            }
            switch SummaryRecheck.verdict(reply.text) {
            case .supported:
                if SummaryRecheck.restore(point, text: point.text, into: &updated) { restored += 1 }
            case .corrected(let text):
                // A correction must itself pass the check, and keep a time.
                guard SummaryCheck.verdict(for: text, context: context).supported, !SummaryCheck.citedTimes(in: text).isEmpty || SummaryCheck.citedTimes(in: point.text).isEmpty
                else { continue }
                if SummaryRecheck.restore(point, text: text, into: &updated) { corrected += 1 }
            case .notSupported, .unclear:
                continue
            }
        }
        guard restored + corrected > 0 else { return }
        let original = summary
        let final = updated
        let saved = try await store.updateMeeting(id: meetingID) { row in
            // Only when the summary is still the one looked at.
            guard row.summary == original else { return }
            row.summary = final
        }
        guard saved?.summary == final else { return }
        _ = try? await store.updateMeetingQuality(meetingID) { $0.flagged = final.unverified.count }
        await count([StatName.meetingRestored], by: restored)
        await count([StatName.meetingCorrected], by: corrected)
        try await rerender(meetingID)
    }

    // MARK: Your edits (MQ1, MQ3)

    /// A summary you edited in the note: counted once per meeting (MQ1), with the lines you changed
    /// kept for drafting the series' template (MQ3).
    public func summaryWasEdited(_ meetingID: String) async {
        guard let meeting = try? await store.meeting(id: meetingID), let summary = meeting.summary, !summary.unformatted,
            (try? await store.meetingQuality(meetingID))?.summaryEdited != true,
            let note = await noteText(of: meeting), let yours = ManagedRegion.body("summary", in: note.text)
        else { return }
        var draft = MeetingNote(id: meeting.id, app: meeting.app, start: meeting.start, duration: meeting.duration, transcript: [], summary: summary)
        draft.source = meeting.source
        let edits = SummaryEdits.diff(written: draft.summaryBody, yours: yours)
        guard !edits.isEmpty else { return }
        guard let row = try? await store.updateMeetingQuality(meetingID, { row in
            row.summaryEdited = true
            row.edits = edits
        }) else { return }
        let reason = row.templateReason ?? .general
        await count([StatName.meetingEdited, StatName.meeting(StatName.meetingEdited, reason: reason)])
        if let key = row.seriesKey { _ = try? await store.updateSeries(key: key) { $0.edits += 1 } }
        await proposeTemplateIfDue(meetingID)
    }

    /// Looks for summaries you edited in recent notes (the note is only read; nothing is written).
    @discardableResult
    public func scanEditedSummaries(days: Double = 14, now: Date = Date()) async -> Int {
        let recent = (try? await store.recentMeetings(limit: 100)) ?? []
        var found = 0
        for meeting in recent where meeting.start > now.addingTimeInterval(-days * 86_400) && meeting.summary != nil {
            guard (try? await store.meetingQuality(meeting.id))?.summaryEdited != true, let note = await noteText(of: meeting),
                let region = (try? ManagedRegion.regions(in: note.text))?.first(where: { $0.name == "summary" }), let hash = region.hash
            else { continue }
            let body = String(note.text[region.bodyRange])
            guard ManagedRegion.hash(body) != hash, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            await summaryWasEdited(meeting.id)
            found += 1
        }
        return found
    }

    // MARK: Small counts

    func countRename() async { await count([StatName.meetingRenames]) }
    func countTicked() async { await count([StatName.meetingTicked]) }
}

/// The lines you removed and added in a summary (MQ3): "- " for Mindora's line you took out, "+ "
/// for yours, at most 1,500 characters. Empty when nothing but spacing changed.
public enum SummaryEdits {
    public static func diff(written: String, yours: String) -> String {
        func lines(_ text: String) -> [String] {
            text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let before = lines(written), after = lines(yours)
        var out: [String] = []
        for step in Eval.align(before, after) {
            switch step {
            case .match: break
            case .substitute(let i, let j):
                out.append("- " + before[i])
                out.append("+ " + after[j])
            case .delete(let i): out.append("- " + before[i])
            case .insert(let j): out.append("+ " + after[j])
            }
        }
        return String(out.joined(separator: "\n").prefix(1_500))
    }
}

/// The second look at a flagged point (MQ4): one short local request with the transcript around it.
public enum SummaryRecheck {
    public enum Verdict: Equatable, Sendable {
        case supported, notSupported, corrected(String), unclear
    }

    public static func request(point: String, window: String) -> ChatRequest {
        ChatRequest(
            messages: [
                .system(
                    """
                    You check one point from a meeting summary against the transcript lines around it. Reply with one line: \
                    SUPPORTED if the transcript says what the point says, NOT SUPPORTED if it doesn't, or CORRECTED: followed by \
                    the point fixed to match the transcript, keeping its time like [12:34]. Use only the transcript.
                    """),
                .user("Point: \(point)\n\nTranscript around it:\n\(String(window.prefix(6_000)))"),
            ],
            purpose: .summary, privacy: .local, maxTokens: 200, thinking: false)
    }

    public static func verdict(_ reply: String) -> Verdict {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = text.uppercased()
        if upper.hasPrefix("CORRECTED") {
            let rest = text.dropFirst("CORRECTED".count).drop { $0 == ":" || $0 == " " || $0 == "-" }
            let line = rest.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            return line.isEmpty ? .unclear : .corrected(line)
        }
        if upper.hasPrefix("NOT SUPPORTED") || upper.hasPrefix("UNSUPPORTED") || upper.hasPrefix("NOT_SUPPORTED") { return .notSupported }
        if upper.hasPrefix("SUPPORTED") { return .supported }
        return .unclear
    }

    /// Puts a point back where it came from, as `text`, and takes it off the list. False when its
    /// place is gone.
    public static func restore(_ point: UnverifiedPoint, text: String, into summary: inout MeetingSummary) -> Bool {
        guard let index = summary.unverified.firstIndex(of: point) else { return false }
        switch point.kind {
        case .decision:
            summary.decisions.append(text)
        case .section:
            guard let section = summary.sections.firstIndex(where: { $0.title == point.section }) else { return false }
            summary.sections[section].lines.append(text)
        case .note:
            guard let note = point.index, summary.notes.indices.contains(note) else { return false }
            summary.notes[note].bullets.append(text)
        case .slide:
            guard let number = point.index else { return false }
            if let slide = summary.slides.firstIndex(where: { $0.number == number }) {
                summary.slides[slide].bullets.append(text)
            } else {
                summary.slides.append(SlideSummary(number: number, bullets: [text]))
                summary.slides.sort { $0.number < $1.number }
            }
        case .slideQuote:
            guard let number = point.index, let slide = summary.slides.firstIndex(where: { $0.number == number }) else { return false }
            summary.slides[slide].quote = text
        case .actionItem:
            var item = text == point.text ? (point.action ?? ActionItem(text: text)) : ActionItem(text: text)
            // A date the check couldn't find doesn't come back with the task.
            if let due = item.due, point.missing.contains(due) { item.due = nil }
            summary.actionItems.append(item)
        }
        summary.unverified.remove(at: index)
        return true
    }
}

// MARK: - Starting a recording (MQ2, MQ3)

extension MeetingService {
    /// What a recording starts with: its word list and its series.
    struct PreparedRecording: Sendable {
        var terms: [String] = []
        var seriesKey: String?
        var seriesName: String?
        var calendarID: String?
    }

    /// Before the recognizers start: the template this meeting will likely get sets its language
    /// (a template's `language`), and the meeting gets its own word list (MQ2): attendees, their
    /// People aliases, the template's words, the series' terms, then your custom words, at most
    /// 50. The list replaces the custom words in this recording's settings only.
    func prepareRecording(event: CalendarEvent?, config: inout MindoraConfig) async -> PreparedRecording {
        var prepared = PreparedRecording()
        let vault = Vault(config.vault)
        var series: StoredSeries?
        if let event, let key = SeriesKey.make(eventID: event.id, recurring: event.recurring ?? false, title: event.title, attendees: event.attendees) {
            series = try? await store.series(key: key)
            prepared.seriesKey = key
            prepared.seriesName = event.title
            prepared.calendarID = event.id
        }
        let picker = TemplatePicker.Meeting(
            title: event?.title, series: series?.name ?? event?.title, binding: series?.template, people: event?.attendees ?? [])
        let template = TemplatePicker.choose(asked: nil, defaultName: config.meetings.template, meeting: picker, among: Self.templates(vault)).template
        if let language = template.language { config.meetings.language = language }
        guard config.quality.contextualWords else { return prepared }
        var aliases: [String] = []
        if let vault, vault.problems().isEmpty {
            let notes = PeopleNotes(vault: vault, writer: writer)
            for person in (event?.attendees ?? []).prefix(12) {
                if let text = notes.note(named: person) { aliases += PeopleNotes.aliases(text) }
            }
        }
        let terms = ContextualVocabulary.meeting(
            attendees: event?.attendees ?? [], aliases: aliases, templateWords: template.words, seriesTerms: series?.terms ?? [],
            customWords: config.meetings.customWords, title: event?.title)
        // Boosting only, through the recording's live list (`LiveMeetingTerms`, which the recognizer
        // reads as each line starts): never into `customWords`, whose spellings recase every match
        // in the transcript ("we'll grant access" → "Grant"; MQ review fix).
        let lines = ContextualVocabulary.recognizerLines(terms, customWords: config.meetings.customWords)
        prepared.terms = lines
        return prepared
    }

    /// The settings an after-call transcription uses: the language of the template this meeting gets
    /// (its series' binding, its title and people), as `prepareRecording` applied it live.
    func afterCallSettings(for meeting: StoredMeeting, _ base: MindoraConfig) async -> MindoraConfig {
        var config = base
        var series: StoredSeries?
        if let key = (try? await store.meetingQuality(meeting.id))?.seriesKey { series = try? await store.series(key: key) }
        let picker = TemplatePicker.Meeting(
            title: meeting.title, series: series?.name ?? meeting.title, binding: series?.template, people: meeting.attendees ?? [])
        let template = TemplatePicker.choose(
            asked: nil, defaultName: config.meetings.template, meeting: picker, among: Self.templates(Vault(config.vault))
        ).template
        if let language = template.language { config.meetings.language = language }
        return config
    }

    /// Once recording: a recurring event's meeting joins its series, and the word list goes live,
    /// growing with each slide's terms.
    func beganRecording(_ meetingID: String, prepared: PreparedRecording, start: Date) async {
        if let key = prepared.seriesKey, key.hasPrefix("cal:") {
            _ = try? await store.assignSeries(meetingID: meetingID, key: key, name: prepared.seriesName ?? "", calendarID: prepared.calendarID, at: start)
        }
        guard await config.config.quality.contextualWords else { return }
        // Stopped during the awaits above: `endedRecording` already ran, so nothing goes live for a
        // meeting that's over (MQ review fix).
        guard !endedRecordings.contains(meetingID) else { return }
        let live = quality.liveTerms
        live.begin(meetingID: meetingID, terms: prepared.terms)
        termsWatcher?.cancel()
        let (events, store) = (events, store)
        termsWatcher = Task {
            for await event in await events.subscribe() {
                guard !Task.isCancelled else { return }
                guard case .slideCaptured(let id, let number) = event, id == meetingID,
                    let slide = try? await store.slides(of: meetingID).first(where: { $0.number == number })
                else { continue }
                live.add(ContextualVocabulary.slideTerms(title: slide.title, text: slide.text), to: meetingID)
            }
        }
    }

    func endedRecording(_ meetingID: String) {
        endedRecordings.insert(meetingID)
        termsWatcher?.cancel()
        termsWatcher = nil
        quality.liveTerms.end(meetingID: meetingID)
    }
}
