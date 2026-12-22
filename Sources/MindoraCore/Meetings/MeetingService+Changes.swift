import Foundation

/// A recording that comes with an imported meeting: whose side it is and where it is now.
public struct ImportedAudio: Sendable, Equatable {
    public var track: Speaker
    public var url: URL

    public init(track: Speaker, url: URL) {
        self.track = track
        self.url = url
    }
}

/// A meeting brought in from another app (M1.7): Yogurt, or anything an MCP client sends.
public struct ImportedMeeting: Sendable, Equatable {
    public var title: String
    public var start: Date
    public var end: Date?
    public var app: String
    public var attendees: [String]
    public var lines: [TranscriptSegment]
    /// The other app's summary, kept as written.
    public var summary: String?
    public var myNotes: String?
    public var source: String
    public var sourceID: String?
    /// Recordings to copy into the meeting's folder, as `me.*` and `them.*`.
    public var audio: [ImportedAudio]

    public init(
        title: String, start: Date, end: Date? = nil, app: String = "import", attendees: [String] = [], lines: [TranscriptSegment] = [],
        summary: String? = nil, myNotes: String? = nil, source: String, sourceID: String? = nil, audio: [ImportedAudio] = []
    ) {
        self.title = title
        self.start = start
        self.end = end
        self.app = app
        self.attendees = attendees
        self.lines = lines
        self.summary = summary
        self.myNotes = myNotes
        self.source = source
        self.sourceID = sourceID
        self.audio = audio
    }
}

/// The changes an AI app can make through the meeting tools (M1.7). Each goes through the same
/// store and note writer as the menu does.
extension MeetingService {
    /// The meeting, unless it's missing or (with `inTrash` false) in the Trash.
    func existing(_ id: String, inTrash: Bool = false) async throws -> StoredMeeting {
        guard let meeting = try await store.meeting(id: id), inTrash == (meeting.trashedAt != nil) else {
            throw MCPToolError(inTrash ? "No meeting \(id) in the Trash; list_trash gives their ids." : "No meeting \(id); list_meetings or search give the ids.")
        }
        return meeting
    }

    /// The newest meeting's id for "last", else `id` as given.
    public func resolve(_ id: String) async throws -> String {
        guard id.lowercased() == "last" else { return id }
        guard let latest = try await latestMeeting() else { throw MCPToolError("There are no meetings yet.") }
        return latest.id
    }

    /// The meeting's note as it is now, if it can be found.
    public func noteText(of meeting: StoredMeeting) async -> (url: URL, text: String)? {
        let vault = Vault(await config.config.vault)
        guard let url = noteLocation(meeting, vault: vault), let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return (url, text)
    }

    /// Gives a meeting your title: in the database, the note's `title` property, and kept over summaries'.
    public func renameMeeting(_ id: String, to title: String) async throws {
        let meeting = try await existing(id)
        // Only these columns (Q2): a job that saved the row meanwhile keeps its changes.
        try await store.updateMeeting(id: id) { row in
            row.title = title
            row.customTitle = true
        }
        if let note = await noteText(of: meeting) {
            try await writer.update(note.url) { text in
                guard let text else { return nil }
                return FrontMatter.update(text) { $0.set("title", .text(title)) } ?? text
            }
        }
    }

    /// Who was in the meeting, replacing the list; the note's attendees follow.
    public func setAttendees(_ id: String, to names: [String]) async throws {
        let meeting = try await existing(id)
        try await store.updateMeeting(id: id) { $0.attendees = names }
        if let note = await noteText(of: meeting) {
            try await writer.update(note.url) { text in
                guard let text else { return nil }
                return FrontMatter.update(text) { frontMatter in
                    if names.isEmpty { frontMatter.remove("attendees") } else { frontMatter.set("attendees", .list(names)) }
                } ?? text
            }
        }
    }

    /// Unlinks the calendar event; the title stays, now as the meeting's own.
    public func unlinkCalendarEvent(_ id: String) async throws {
        let meeting = try await existing(id)
        guard meeting.eventID != nil else { throw MCPToolError("That meeting isn't linked to a calendar event.") }
        try await store.updateMeeting(id: id) { row in
            row.eventID = nil
            row.customTitle = true
        }
    }

    /// Writes your notes into the note's `## My notes` section (replacing or appending).
    public func setMyNotes(_ id: String, markdown: String, append: Bool) async throws {
        let meeting = try await existing(id)
        guard let note = await noteText(of: meeting) else {
            throw MCPToolError("That meeting's note isn't there any more, so there's nowhere to write notes.")
        }
        try await writer.update(note.url) { text in
            guard let text else { return nil }
            return MyNotes.setting(markdown, in: text, append: append)
        }
    }

    /// Replaces the note's summary with yours. The region is written without a hash, so it counts
    /// as your edit and Mindora won't rewrite it by itself.
    public func setSummary(_ id: String, markdown: String) async throws {
        let meeting = try await existing(id)
        guard let note = await noteText(of: meeting) else { throw MCPToolError("That meeting's note isn't there any more.") }
        try await writer.update(note.url) { text in
            guard let text else { return nil }
            let body = ManagedRegion.escapingMarkers(markdown.trimmingCharacters(in: .whitespacesAndNewlines))  // Q2
            let updated = try ManagedRegion.update(text, [("summary", body)], force: true).text
            return updated.replacingOccurrences(of: ManagedRegion.begin("summary", hash: ManagedRegion.hash(body)), with: ManagedRegion.begin("summary"))
        }
        // Kept in the database too, so ask and later rewrites read the summary as it now is.
        try await store.updateMeeting(id: id) { row in
            var summary = MeetingSummary(title: row.summary?.title ?? "", summary: markdown, decisions: [], actionItems: [], unformatted: true)
            summary.template = row.summary?.template
            row.summary = summary
            row.status = .summarized
        }
    }

    /// Ticks an action item off (or back on) by its index in the summary: saved with the meeting,
    /// and the note re-rendered so its task line reads `- [x]`. A summary you edited in the note
    /// keeps your text (and your own ticks), as every re-render does.
    public func setActionItem(_ index: Int, done: Bool, of id: String) async throws {
        let meeting = try await existing(id)
        guard let summary = meeting.summary, summary.actionItems.indices.contains(index) else {
            throw MCPToolError("That meeting has no action item \(index + 1).")
        }
        guard summary.actionItems[index].done != done else { return }
        try await store.updateMeeting(id: id) { row in
            guard var summary = row.summary, summary.actionItems.indices.contains(index) else { return }
            summary.actionItems[index].done = done
            row.summary = summary
        }
        try await rerender(id)
        if done { await countTicked() }
    }

    // MARK: Trash

    /// Where a trashed note waits: the vault's `.trash/` (Obsidian's own), named so it can't collide.
    static func trashedNote(_ notePath: String, id: String, vault: Vault) -> URL {
        let original = URL(fileURLWithPath: notePath)
        return vault.root.appending(path: ".trash", directoryHint: .isDirectory)
            .appending(path: "\(original.deletingPathExtension().lastPathComponent) (\(id)).md")
    }

    /// Moves a meeting to the Trash: out of every list, its note into the vault's `.trash/`.
    public func trash(_ id: String, at date: Date = Date()) async throws {
        let meeting = try await existing(id)
        guard meeting.status != .recording else { throw MCPToolError("That meeting is recording; stop it first.") }
        var movedFrom: String?
        if let vault = Vault(await config.config.vault), let note = await noteText(of: meeting) {
            let target = Self.trashedNote(note.url.path, id: id, vault: vault)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: note.url, to: target)
            movedFrom = note.url.path  // Where it goes back to.
        }
        let notePath = movedFrom
        try await store.updateMeeting(id: id) { row in
            if let notePath { row.notePath = notePath }
            row.trashedAt = date
        }
    }

    /// Brings a meeting back from the Trash, its note to where it was.
    public func restore(_ id: String) async throws {
        let meeting = try await existing(id, inTrash: true)
        var restoredPath: String?
        if let vault = Vault(await config.config.vault), let path = meeting.notePath {
            let trashed = Self.trashedNote(path, id: id, vault: vault)
            if FileManager.default.fileExists(atPath: trashed.path) {
                var target = URL(fileURLWithPath: path)
                if FileManager.default.fileExists(atPath: target.path) {  // Something took its place.
                    target = target.deletingLastPathComponent().appending(path: "\(target.deletingPathExtension().lastPathComponent) (\(id)).md")
                }
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: trashed, to: target)
                restoredPath = target.path
            }
        }
        let notePath = restoredPath
        try await store.updateMeeting(id: id) { row in
            if let notePath { row.notePath = notePath }
            row.trashedAt = nil
        }
    }

    /// Deletes for good what has been in the Trash 30 days: rows, audio, slides and the trashed note.
    @discardableResult
    public func purgeTrash(now: Date = Date(), after days: Double = 30) async throws -> Int {
        let vault = Vault(await config.config.vault)
        var purged = 0
        for meeting in try await store.trashedMeetings() where meeting.trashedAt.map({ now.timeIntervalSince($0) >= days * 86_400 }) == true {
            try? FileManager.default.removeItem(atPath: meeting.folder)
            if let vault {
                if let path = meeting.notePath { try? FileManager.default.removeItem(at: Self.trashedNote(path, id: meeting.id, vault: vault)) }
                try? FileManager.default.removeItem(at: vault.mainFolderURL.appending(path: "Meetings/_assets/\(meeting.id)", directoryHint: .isDirectory))
            }
            try await store.deleteMeeting(id: meeting.id)
            purged += 1
        }
        return purged
    }

    // MARK: Import

    /// Brings one meeting in: rows, lines, audio copies and a note marked with its source. With no
    /// summary, one is queued. Returns the new meeting's id.
    @discardableResult
    public func importMeeting(_ imported: ImportedMeeting) async throws -> String {
        if let sourceID = imported.sourceID, let already = try await store.meeting(source: imported.source, sourceID: sourceID) {
            return already.id
        }
        let id = MeetingNote.makeID(at: imported.start)
        let folder = meetingsFolder.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            return try await importing(imported, id: id, folder: folder)
        } catch {
            // All or nothing: a half-imported meeting would count as imported and never be finished.
            try? await store.deleteMeeting(id: id)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func importing(_ imported: ImportedMeeting, id: String, folder: URL) async throws -> String {
        // Named as Mindora names its tracks (me.m4a, them.m4a, them-2.m4a…), so get_audio finds them.
        var used: Set<String> = []
        for audio in imported.audio where FileManager.default.fileExists(atPath: audio.url.path) {
            let base = audio.track == .me ? "me" : "them"
            let ext = audio.url.pathExtension.isEmpty ? "m4a" : audio.url.pathExtension
            var name = "\(base).\(ext)"
            var n = 2
            while used.contains(name) {
                name = "\(base)-\(n).\(ext)"
                n += 1
            }
            used.insert(name)
            try FileManager.default.copyItem(at: audio.url, to: folder.appending(path: name))
        }
        let summary = imported.summary.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            .map { MeetingSummary(title: imported.title, summary: $0, decisions: [], actionItems: [], unformatted: true) }
        let end = imported.end ?? imported.lines.map(\.end).max().map { imported.start.addingTimeInterval($0) } ?? imported.start
        var meeting = StoredMeeting(
            id: id, app: imported.app, title: imported.title, start: imported.start, duration: max(0, end.timeIntervalSince(imported.start)),
            status: summary == nil ? .transcribed : .summarized, folder: folder.path, summary: summary,
            attendees: imported.attendees.isEmpty ? nil : imported.attendees, source: imported.source)
        meeting.customTitle = true
        try await store.save(meeting)
        try await store.replaceSegments(of: id, with: imported.lines)
        meeting.notePath = await saveNote(meeting, transcript: imported.lines, myNotes: imported.myNotes)
        // The source's id last: only a finished import counts as imported.
        meeting.sourceID = imported.sourceID
        try await store.save(meeting)
        // Background lane (Q4): a bulk import's summaries wait for new meetings' work.
        if summary == nil, !imported.lines.isEmpty { try await jobs.enqueue(Self.summarizeImportedJob, payload: id) }
        if !used.isEmpty { try await queueEmbedding(id) }
        return id
    }
}

// MARK: The recording in the note

extension MeetingService {
    /// Marks a meeting whose tracks couldn't be mixed, so it isn't tried at every launch.
    static let recordingSkipFile = "recording.skip"

    /// Queues mixing the recording: always, for the app's player; the job also embeds it in the
    /// note when that's on and there's a vault.
    func queueEmbedding(_ meetingID: String) async throws {
        guard mixAudio != nil else { return }
        try await jobs.enqueue(Self.embedRecordingJob, payload: meetingID)
    }

    /// Mixes the tracks into `recording.m4a` in the meeting's folder (once), copies it into the
    /// vault's `_assets/<id>/` (once: a copy you deleted from the vault stays deleted unless the
    /// job runs again), and re-renders the note so it plays at the top of the transcript.
    func runEmbedRecording(meetingID: String) async throws {
        let config = await config.config
        guard let mixAudio, let meeting = try await store.meeting(id: meetingID), meeting.trashedAt == nil,
            meeting.status != .recording
        else { return }
        let folder = URL(fileURLWithPath: meeting.folder, isDirectory: true)
        let mixed = folder.appending(path: Self.recordingFile)
        if !FileManager.default.fileExists(atPath: mixed.path) {
            do {
                try await mixAudio(folder, mixed)
            } catch let failure as PermanentJobFailure {
                try? Data().write(to: folder.appending(path: Self.recordingSkipFile))
                throw failure
            }
            // The app's player appears on an open meeting as soon as the mix exists.
            try await store.touchMeeting(meetingID)
        }
        // The note's copy and player only with a working vault and embedding on.
        guard config.meetings.embedRecording, let vault = Vault(config.vault), vault.problems().isEmpty else { return }
        let assets = vault.mainFolderURL.appending(path: "Meetings/_assets/\(meetingID)", directoryHint: .isDirectory)
        let target = assets.appending(path: Self.recordingFile)
        // Only a note that's still there gets the player: a note you deleted in Obsidian stays deleted.
        guard await noteText(of: meeting) != nil else { return }
        if !FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: mixed, to: target)
        }
        try await rerender(meetingID)
    }

    /// Queues the recording for meetings that have audio but no mix yet (past meetings, imports).
    /// Call at launch. Returns how many were queued.
    @discardableResult
    public func queueMissingRecordings(limit: Int = 500) async throws -> Int {
        guard mixAudio != nil else { return 0 }
        var queued = 0
        for meeting in try await store.recentMeetings(limit: limit) where meeting.status != .recording {
            let folder = URL(fileURLWithPath: meeting.folder, isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            guard !files.contains(Self.recordingFile), !files.contains(Self.recordingSkipFile),
                files.contains(where: { ($0.hasPrefix("me.") || $0.hasPrefix("them")) && $0.hasSuffix(".m4a") })
            else { continue }
            try await jobs.enqueue(Self.embedRecordingJob, payload: meeting.id)
            queued += 1
        }
        return queued
    }
}

// MARK: Quick notes (M1.8)

extension MeetingService {
    /// The id of the meeting recording now, if any.
    public var recordingID: String? { get async { try? await store.meetings(status: .recording).last?.id } }

    static let quickNotesFile = "quicknotes.md"

    /// The lines typed for the recording in progress so far (the window's My notes pane, UI3).
    public func quickNotes() async -> [String] {
        // The recorder's own meeting, not the newest row marked recording (review fix: a row a crash
        // left behind could take the notes).
        guard let id = currentMeetingID, let meeting = try? await store.meeting(id: id) else { return [] }
        let file = URL(fileURLWithPath: meeting.folder, isDirectory: true).appending(path: Self.quickNotesFile)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
        }.filter { !$0.isEmpty }
    }

    /// A line typed in the notch during a recording. The note doesn't exist while recording, so the
    /// line goes into `quicknotes.md` in the meeting's folder right away (a crash or a failed note
    /// write can't lose it) and into `## My notes` when the note is written. False when nothing records.
    @discardableResult
    public func addQuickNote(_ text: String) async -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, let id = currentMeetingID, let meeting = try? await store.meeting(id: id) else { return false }
        let file = URL(fileURLWithPath: meeting.folder, isDirectory: true).appending(path: Self.quickNotesFile)
        let entry = Data(((line.hasPrefix("- ") ? line : "- " + line) + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            return (try? handle.write(contentsOf: entry)) != nil
        }
        return (try? entry.write(to: file)) != nil
    }
}
