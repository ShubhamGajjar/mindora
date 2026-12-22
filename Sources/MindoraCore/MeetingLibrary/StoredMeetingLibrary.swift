import Foundation
import GRDB

// The real library: Mindora's database and notes turned into the values the meeting screens show.
// `MeetingLibraryMapping` is the pure part (rows in, library values out); `StoredMeetingLibrary`
// reads through `MeetingService` and its `Store`, and answers questions with `MeetingAsk`.

/// Turns stored meetings, lines, slides and summaries into library values. No I/O except
/// checking which slide image file exists.
public enum MeetingLibraryMapping {
    /// The Mac's owner, "You" in every list.
    public static let you = Participant(id: "me", name: "You", isMe: true)
    /// The other side of a call when nobody has a name yet.
    public static let them = Participant(id: "them", name: "Them")

    public static func participantID(for name: String) -> Participant.ID {
        "person:" + name.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// "Speaker 2": a voice nobody has named, which isn't a person to list.
    public static func isPlaceholder(_ name: String) -> Bool {
        let parts = name.split(separator: " ")
        return parts.count == 2 && parts[0] == "Speaker" && Int(parts[1]) != nil
    }

    /// The attendees, then the named people who spoke (in order of first line), then You. Names
    /// match regardless of case, so a calendar's "priya sharma" and the transcript's "Priya Sharma" are one person.
    public static func participants(attendees: [String], speakers: [String]) -> [Participant] {
        var seen: Set<String> = [you.name.lowercased(), "me"]
        var people: [Participant] = []
        for name in attendees + speakers {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !isPlaceholder(clean), seen.insert(clean.lowercased()).inserted else { continue }
            people.append(Participant(id: participantID(for: clean), name: clean))
        }
        return people + [you]
    }

    /// The meeting's title: yours or the calendar's, else the summary's, else "Teams call".
    public static func title(_ meeting: StoredMeeting) -> String {
        if let title = meeting.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        if let title = meeting.summary?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return "\(MeetingNote.appName(meeting.app)) call"
    }

    public static func overview(_ meeting: StoredMeeting, speakers: [String], slideCount: Int) -> MeetingOverview {
        MeetingOverview(
            id: meeting.id, title: title(meeting), start: meeting.start, app: MeetingApp.resolve(meeting.app),
            duration: meeting.duration, participants: participants(attendees: meeting.attendees ?? [], speakers: speakers),
            slideCount: slideCount, appName: appName(meeting.app), source: meeting.source)
    }

    /// "Teams", "Meet" (a browser call too), "FaceTime"; an import with no app says "Imported".
    public static func appName(_ stored: String) -> String {
        switch stored.lowercased() {
        case "browser": "Meet"
        case "import", "": "Imported"
        default: MeetingNote.appName(stored)
        }
    }

    /// Who said a line: You for the Mac's microphone, the named person, or Them.
    public static func speakerID(_ segment: TranscriptSegment) -> Participant.ID {
        if segment.speaker == .me { return you.id }
        guard let name = segment.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return them.id }
        return participantID(for: name)
    }

    /// Settled lines (live captions left out), in time order. Each line's id comes from its voice
    /// and start, not its position (Q3): a line that settles late lands mid-list, and position ids
    /// gave every later row a new identity, so SwiftUI rebuilt them all.
    public static func transcript(_ segments: [TranscriptSegment], meetingID: String) -> [TranscriptLine] {
        var seen: [String: Int] = [:]
        return segments.filter { !$0.isPartial }.map { segment in
            // A bad time (non-finite, huge) mustn't trap here (review fix): it shares the 0 key.
            let milliseconds = segment.start.isFinite && abs(segment.start) < 1e12 ? Int((segment.start * 1_000).rounded()) : 0
            let base = "\(meetingID)-\(segment.speaker.rawValue)-\(milliseconds)"
            let repeats = seen[base, default: 0]
            seen[base] = repeats + 1
            return TranscriptLine(
                id: repeats == 0 ? base : "\(base)-\(repeats)", speakerID: speakerID(segment), start: segment.start, text: segment.text)
        }
    }

    /// The listed participants plus everyone else the transcript names ("Speaker 2", Them), so
    /// every line has a name to show.
    public static func participants(_ listed: [Participant], speaking segments: [TranscriptSegment]) -> [Participant] {
        var all = listed
        for segment in segments where !all.contains(where: { $0.id == speakerID(segment) }) {
            let id = speakerID(segment)
            if id == them.id {
                all.insert(them, at: max(0, all.count - 1))
            } else if let name = segment.name, segment.speaker == .them {
                all.insert(Participant(id: id, name: name), at: max(0, all.count - 1))
            }
        }
        return all
    }

    /// Slides as first shown (a slide shown again isn't listed twice), each with its image: the
    /// vault's copy in `assets` when it's there, else the file in the meeting's folder.
    public static func slides(_ stored: [StoredSlide], summary: MeetingSummary?, assets: URL?) -> [CapturedSlide] {
        stored.filter { $0.repeats == nil }.map { slide in
            let file = URL(fileURLWithPath: slide.file)
            let copy = assets?.appending(path: file.lastPathComponent)
            let image = [copy, file].compactMap(\.self).first { FileManager.default.fileExists(atPath: $0.path) }
            let title = slide.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Slide \(slide.number)"
            let textLines = slide.text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != title }
            let discussed = summary?.slides.first { $0.number == slide.number }?.bullets ?? []
            let caption = discussed.first ?? textLines.first ?? "Shown at \(MeetingClock.text(slide.start))"
            return CapturedSlide(
                id: slide.id.map(String.init) ?? "\(slide.meetingId)-\(slide.number)", number: slide.number, shownAt: slide.start,
                title: title, caption: caption, bullets: Array((discussed.isEmpty ? textLines : discussed).prefix(4)), imageURL: image)
        }
    }

    /// The summary's action items, identified by their place in it.
    public static func actionItems(_ summary: MeetingSummary?, timeZone: TimeZone = .current) -> [MeetingActionItem] {
        (summary?.actionItems ?? []).enumerated().map { index, item in
            MeetingActionItem(
                id: String(index), task: item.task, owner: item.owner, due: item.due.flatMap { date($0, timeZone) }, isDone: item.done)
        }
    }

    /// `2026-12-19` as local midnight.
    static func date(_ text: String, _ timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)
    }

    /// Everything the detail screen shows for one meeting.
    public static func detail(
        _ meeting: StoredMeeting, segments: [TranscriptSegment], slides stored: [StoredSlide], assets: URL? = nil,
        note: (url: URL, text: String)? = nil, notePath: String? = nil, timeZone: TimeZone = .current
    ) -> MeetingDetail {
        let named = segments.compactMap { $0.speaker == .them ? $0.name : nil }
        let slides = slides(stored, summary: meeting.summary, assets: assets)
        var overview = overview(meeting, speakers: named, slideCount: slides.count)
        overview.participants = participants(overview.participants, speaking: segments)
        let summary = meeting.summary
        let state: MeetingSummaryState = summary == nil ? .pending : summary?.unformatted == true ? .markdown : .ready
        var notes = (summary?.notes ?? []).map { MeetingNoteLine(line: MyNotes.stripped($0.line), details: $0.bullets) }
        if notes.isEmpty, let text = note?.text {
            notes = MyNotes.lines(in: text).map { MeetingNoteLine(line: MyNotes.stripped($0)) }
        }
        return MeetingDetail(
            overview: overview, summary: summary?.summary ?? "", decisions: summary?.decisions ?? [],
            actionItems: actionItems(summary, timeZone: timeZone), transcript: transcript(segments, meetingID: meeting.id),
            slides: slides, notePath: notePath, summaryState: state,
            sections: (summary?.sections ?? []).map { MeetingSummarySection(title: $0.title, lines: $0.lines) }, notes: notes,
            noteURL: note?.url, noteMarkdown: note?.text, recordingURL: recording(of: meeting))
    }

    /// The meeting's mixed recording, if it has been made.
    static func recording(of meeting: StoredMeeting) -> URL? {
        let url = URL(fileURLWithPath: meeting.folder, isDirectory: true).appending(path: MeetingService.recordingFile)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The recording in progress: its settled lines, the line still being spoken as a caption, and
    /// the slides captured so far.
    public static func live(
        id: String, title: String, app: String, startedAt: Date, isPaused: Bool, segments: [TranscriptSegment],
        slides: [CapturedSlide] = [], attendees: [String] = [], problem: CaptureProblem? = nil
    ) -> LiveMeeting {
        let settled = segments.filter { !$0.isPartial }
        let named = settled.compactMap { $0.speaker == .them ? $0.name : nil }
        let caption = segments.last.flatMap { last -> TranscriptLine? in
            guard last.isPartial, !last.text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return TranscriptLine(id: "\(id)-caption", speakerID: speakerID(last), start: last.start, text: last.text)
        }
        return LiveMeeting(
            id: id, title: title, app: MeetingApp.resolve(app), startedAt: startedAt,
            participants: participants(participants(attendees: attendees, speakers: named), speaking: segments),
            transcript: transcript(settled, meetingID: id), slides: slides, isPaused: isPaused, appName: appName(app),
            caption: caption, problem: problem)
    }

    /// The cited excerpts of a `MeetingAsk` answer, as moments in the meeting.
    public static func answer(_ answer: MeetingAsk.Answer) -> MeetingAnswer {
        MeetingAnswer(
            text: answer.text,
            sources: answer.sources.map { .init(number: $0.number, at: $0.at, excerpt: String($0.text.prefix(400))) },
            model: answer.model)
    }
}

/// The library over Mindora's database and notes: what `LiveMeetingStore` reads, and the
/// action-item and Ask changes it makes, all through `MeetingService`.
public final class StoredMeetingLibrary: Sendable {
    public let service: MeetingService
    /// Answers Ask; nil leaves Ask unavailable (tests, or no models at all).
    private let router: ModelRouter?

    public init(service: MeetingService, router: ModelRouter? = nil) {
        self.service = service
        self.router = router
    }

    private var store: Store { service.store }

    /// The library for a query. Meetings still recording and the Trash are left out. Search
    /// matches titles, apps and people, and transcripts through the store's full-text index.
    /// Off the caller's actor (Q3): up to 5,000 rows are mapped, matched and sorted here, and the
    /// library asks from the main actor on every search keystroke and every change.
    @concurrent public func meetings(matching query: MeetingQuery) async throws -> [MeetingOverview] {
        let stored = try await store.recentMeetings(limit: 5_000).filter { $0.status != .recording }
        let speakers = try await store.namedSpeakers()
        let slides = try await store.slideCounts()
        let folders = try await store.meetingFolderIDs()
        let summarizing = await service.pendingSummaryIDs()
        let overviews = stored.map {
            var overview = MeetingLibraryMapping.overview($0, speakers: speakers[$0.id] ?? [], slideCount: slides[$0.id] ?? 0)
            overview.folderID = folders[$0.id]
            overview.summarizing = summarizing.contains($0.id)
            return overview
        }
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = text.isEmpty ? [] : Set(try await store.search(text, limit: 2_000).map(\.meetingID))
        return query.sorted(overviews.filter { overview in
            query.matches(overview) || (spoken.contains(overview.id) && query.passesFilters(overview))
        })
    }

    // MARK: Voices (UI3)

    // MARK: Trash and rewriting (B5)

    public func trashedMeetings() async throws -> [TrashedMeeting] {
        try await store.trashedMeetings().compactMap { meeting in
            guard let trashedAt = meeting.trashedAt else { return nil }
            let keeps = FileManager.default.fileExists(atPath: URL(fileURLWithPath: meeting.folder).appending(path: MeetingService.recordingFile).path)
            return TrashedMeeting(
                id: meeting.id, title: MeetingLibraryMapping.title(meeting), start: meeting.start, duration: meeting.duration, trashedAt: trashedAt,
                keepsRecording: keeps)
        }
    }

    public func trash(_ meetingID: MeetingOverview.ID) async throws { try await service.trash(meetingID) }

    public func restore(_ meetingID: MeetingOverview.ID) async throws { try await service.restore(meetingID) }

    @discardableResult
    public func emptyTrash() async throws -> Int { try await service.purgeTrash(after: 0) }

    public func summaryTemplates() async -> [String] { await service.templates().map(\.name) }

    public func rewrite(_ meetingID: MeetingOverview.ID, template: String?, instruction: String?) async throws {
        try await service.summarizeAgain(meetingID: meetingID, template: template, instruction: instruction)
    }

    public func voices(inMeeting meetingID: MeetingOverview.ID) async throws -> [MeetingVoice] {
        var counts: [String: Int] = [:]
        for row in try await store.storedSegments(of: meetingID) where row.speaker == .them {
            if let label = row.speakerLabel { counts[label, default: 0] += 1 }
        }
        return try await service.speakers(of: meetingID).map { voice in
            MeetingVoice(label: voice.label, name: voice.name, named: voice.personId != nil, source: voice.source?.rawValue, lines: counts[voice.label] ?? 0)
        }
    }

    public func renameVoice(_ label: String, to name: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        try await service.renameSpeaker(label, of: meetingID, to: name)
    }

    public func mergeVoice(_ label: String, into other: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        try await service.mergeSpeaker(label, into: other, of: meetingID)
    }

    // MARK: Folders

    public func folders() async throws -> [MeetingFolder] {
        try await store.meetingFolders().map { stored, count in
            MeetingFolder(id: stored.id, name: stored.name, createdAt: stored.createdAt, sortOrder: stored.sortOrder, meetingCount: count)
        }
    }

    @discardableResult
    public func createFolder(named name: String) async throws -> MeetingFolder {
        let stored = try await store.createMeetingFolder(named: name)
        return MeetingFolder(id: stored.id, name: stored.name, createdAt: stored.createdAt, sortOrder: stored.sortOrder)
    }

    public func renameFolder(_ folderID: MeetingFolder.ID, to name: String) async throws {
        try await store.renameMeetingFolder(folderID, to: name)
    }

    public func deleteFolder(_ folderID: MeetingFolder.ID) async throws {
        try await store.deleteMeetingFolder(folderID)
    }

    public func moveMeetings(_ meetingIDs: [MeetingOverview.ID], toFolder folderID: MeetingFolder.ID?) async throws {
        try await store.moveMeetings(meetingIDs, toFolder: folderID)
    }

    public func overview(id: MeetingOverview.ID) async throws -> MeetingOverview? {
        guard let meeting = try await store.meeting(id: id), meeting.trashedAt == nil else { return nil }
        let segments = try await store.segments(of: id)
        let slides = try await store.slides(of: id).filter { $0.repeats == nil }.count
        var overview = MeetingLibraryMapping.overview(
            meeting, speakers: segments.compactMap { $0.speaker == .them ? $0.name : nil }, slideCount: slides)
        overview.folderID = try await store.folderID(ofMeeting: id)
        return overview
    }

    /// One meeting with its transcript, slides (vault copies first), summary and note, or nil when
    /// it's gone or in the Trash.
    /// Off the caller's actor too (Q3): mapping a long transcript and checking each slide's file
    /// ran on the main actor.
    @concurrent public func meeting(id: MeetingOverview.ID) async throws -> MeetingDetail? {
        guard let meeting = try await store.meeting(id: id), meeting.trashedAt == nil else { return nil }
        let vault = Vault(await service.config.config.vault)
        let assets = vault?.mainFolderURL.appending(path: "Meetings/_assets/\(id)", directoryHint: .isDirectory)
        let note = await service.noteText(of: meeting)
        var relative: String?
        if let note, let root = vault?.root.standardizedFileURL.path {
            let path = note.url.standardizedFileURL.path
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if path.hasPrefix(prefix) { relative = String(path.dropFirst(prefix.count)) }
        }
        var detail = MeetingLibraryMapping.detail(
            meeting, segments: try await store.segments(of: id), slides: try await store.slides(of: id), assets: assets, note: note,
            notePath: relative)
        detail.overview.folderID = try await store.folderID(ofMeeting: id)
        return detail
    }

    /// What the live view needs about a recording that's started: its title (the calendar event's,
    /// when there is one), app and attendees.
    public func recordingInfo(id: String) async -> (title: String, app: String, attendees: [String])? {
        guard let meeting = try? await store.meeting(id: id) else { return nil }
        return (MeetingLibraryMapping.title(meeting), meeting.app, meeting.attendees ?? [])
    }

    /// The slides a recording has captured so far, from the files in its folder.
    public func capturedSlides(of id: String) async -> [CapturedSlide] {
        MeetingLibraryMapping.slides((try? await store.slides(of: id)) ?? [], summary: nil, assets: nil)
    }

    /// Ticks an action item (its index in the summary) off or back on; the note follows.
    public func setActionItem(_ itemID: MeetingActionItem.ID, done: Bool, inMeeting meetingID: MeetingOverview.ID) async throws {
        guard let index = Int(itemID) else { throw MeetingStoreError.notFound }
        try await service.setActionItem(index, done: done, of: meetingID)
    }

    /// Answers from this meeting only, through the router: Local-only routing applies, and the
    /// meeting goes to a cloud model only when `meetings.allowCloud` is on.
    public func ask(_ question: String, aboutMeeting meetingID: MeetingOverview.ID) async throws -> MeetingAnswer {
        guard let router else { throw MeetingStoreError.unavailable("Mindora has no model to answer with.") }
        let allowCloud = await service.config.config.meetings.allowCloud
        let answer = try await MeetingAsk.answer(question, store: store, router: router, allowCloud: allowCloud, in: [meetingID])
        // Counted for Today › Statistics (B4): how many questions, never which.
        try? await store.countStat(StatName.meetingQuestions)
        return MeetingLibraryMapping.answer(answer)
    }

    /// Fires after every committed change to meetings, folders, slides or speaker names: saved, summarized,
    /// renamed, trashed, restored, imported, filed, a folder made, renamed or deleted, a slide captured or deleted, a speaker named or merged
    /// (both write `meeting_speaker` along with the lines; the `segment` table itself isn't watched,
    /// since a recording appends to it with every line).
    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        // `job` too: a summary queued, finished or failed moves the rows' Summarizing chip (D6
        // review). Job rows change only at those moments, never per line.
        let observation = DatabaseRegionObservation(
            tracking: Table("meeting"), Table("meetingFolder"), Table("slide"), Table("meeting_speaker"), Table("job"))
        let cancellable = observation.start(
            in: store.writer, onError: { _ in continuation.finish() }, onChange: { _ in continuation.yield() })
        continuation.onTermination = { _ in cancellable.cancel() }
        return stream
    }
}

extension Store {
    /// The named people who spoke in each meeting, in order of first line ("Speaker N" included;
    /// the mapping leaves placeholders out).
    func namedSpeakers() async throws -> [String: [String]] {
        try await writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT meetingId, name, MIN(start) AS first FROM segment
                    WHERE name IS NOT NULL AND isEcho = 0 AND speaker = 'them'
                    GROUP BY meetingId, name ORDER BY meetingId, first
                    """)
            var names: [String: [String]] = [:]
            for row in rows {
                let id: String = row["meetingId"]
                let name: String = row["name"]
                names[id, default: []].append(name)
            }
            return names
        }
    }

    /// How many different slides each meeting has (showings of the same slide count once).
    func slideCounts() async throws -> [String: Int] {
        try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT meetingId, COUNT(DISTINCT number) AS n FROM slide GROUP BY meetingId")
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["meetingId"] as String, $0["n"] as Int) })
        }
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
