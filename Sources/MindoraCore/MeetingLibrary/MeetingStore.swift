import Foundation

/// A change the meeting screens should react to.
public enum MeetingStoreEvent: Sendable, Hashable {
    /// Meetings were added, removed or changed: reload the list.
    case libraryChanged
    /// The recording in progress changed, started (a value) or ended (nil).
    case live(LiveMeeting?)
}

/// Where the main window's meeting screens get their data. The views talk only to this, through
/// their models, so the sample store can be swapped for one over `Store` and `MeetingService`
/// without touching them (README: "Main window").
public protocol MeetingStore: AnyObject, Sendable {
    /// The library for a query: filtered by text and app, in the query's order.
    func meetings(matching query: MeetingQuery) async throws -> [MeetingOverview]
    /// One meeting with its transcript, slides, summary and action items, or nil if it's gone.
    func meeting(id: MeetingOverview.ID) async throws -> MeetingDetail?
    /// Ticks an action item off, or back on.
    func setActionItem(_ itemID: MeetingActionItem.ID, done: Bool, inMeeting meetingID: MeetingOverview.ID) async throws
    /// Starts recording now. Does nothing if a recording is already running.
    func startRecording() async throws
    /// Stops the recording and returns the meeting it became, or nil if nothing was recording.
    @discardableResult
    func stopRecording() async throws -> MeetingOverview?
    /// Changes from now on. A new stream first gets the current recording (`.live`, nil when idle).
    func events() -> AsyncStream<MeetingStoreEvent>
    /// Pauses or resumes the recording in progress.
    func setRecordingPaused(_ paused: Bool) async throws
    /// Answers a question from this meeting only, with the moments the answer cites.
    func ask(_ question: String, aboutMeeting meetingID: MeetingOverview.ID) async throws -> MeetingAnswer

    // MARK: Folders

    /// The folders, in order, each with how many meetings it holds.
    func folders() async throws -> [MeetingFolder]
    /// Makes a folder, last in order. Throws `MeetingFolderError.emptyName` for a blank name.
    @discardableResult
    func createFolder(named name: String) async throws -> MeetingFolder
    /// Renames a folder. Throws `MeetingFolderError.emptyName` for a blank name.
    func renameFolder(_ folderID: MeetingFolder.ID, to name: String) async throws
    /// Deletes a folder; its meetings go back to "All meetings", never anywhere else.
    func deleteFolder(_ folderID: MeetingFolder.ID) async throws
    /// Files meetings in a folder, or takes them out of their folder when `folderID` is nil.
    func moveMeetings(_ meetingIDs: [MeetingOverview.ID], toFolder folderID: MeetingFolder.ID?) async throws

    // MARK: My notes during a recording (UI3)

    /// The lines typed for the recording in progress, word for word.
    func liveNotes() async -> [String]
    /// Adds a line to the recording's notes; false when nothing records.
    func addLiveNote(_ text: String) async -> Bool

    // MARK: Voices (UI3)

    /// The voices heard in a meeting, for renaming them where they show.
    func voices(inMeeting meetingID: MeetingOverview.ID) async throws -> [MeetingVoice]
    /// Names a voice: its lines take the name, and the name is remembered for later meetings.
    func renameVoice(_ label: String, to name: String, inMeeting meetingID: MeetingOverview.ID) async throws
    /// Two voices that are one person: `label`'s lines join `other`.
    func mergeVoice(_ label: String, into other: String, inMeeting meetingID: MeetingOverview.ID) async throws

    // MARK: Trash and rewriting (B5)

    /// Meetings in the Trash, most recently trashed first.
    func trashedMeetings() async throws -> [TrashedMeeting]
    /// Moves a meeting to the Trash; it's deleted for good after 30 days.
    func trash(_ meetingID: MeetingOverview.ID) async throws
    /// Brings a meeting back from the Trash.
    func restore(_ meetingID: MeetingOverview.ID) async throws
    /// Deletes everything in the Trash now. Returns how many meetings went.
    @discardableResult
    func emptyTrash() async throws -> Int
    /// The summary templates' names, built in and from the vault.
    func summaryTemplates() async -> [String]
    /// Writes the summary again, with another template or an instruction ("shorter").
    func rewrite(_ meetingID: MeetingOverview.ID, template: String?, instruction: String?) async throws
}

/// A meeting in the Trash (B5): when it went, and whether its recording is still kept.
public struct TrashedMeeting: Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var start: Date
    public var duration: TimeInterval
    public var trashedAt: Date
    public var keepsRecording: Bool

    public init(id: String, title: String, start: Date, duration: TimeInterval, trashedAt: Date, keepsRecording: Bool) {
        self.id = id
        self.title = title
        self.start = start
        self.duration = duration
        self.trashedAt = trashedAt
        self.keepsRecording = keepsRecording
    }

    /// The Trash keeps meetings this long.
    public static let keptDays = 30

    /// Whole days left before it's deleted for good, never below 0.
    public func daysLeft(now: Date = .now) -> Int {
        max(0, Self.keptDays - Int(now.timeIntervalSince(trashedAt) / 86_400))
    }
}

extension MeetingStore {
    public func liveNotes() async -> [String] { [] }
    public func addLiveNote(_ text: String) async -> Bool { false }
    public func voices(inMeeting meetingID: MeetingOverview.ID) async throws -> [MeetingVoice] { [] }
    public func renameVoice(_ label: String, to name: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        throw MeetingStoreError.unavailable("Names can't be changed here.")
    }
    public func mergeVoice(_ label: String, into other: String, inMeeting meetingID: MeetingOverview.ID) async throws {
        throw MeetingStoreError.unavailable("Voices can't be merged here.")
    }
    public func trashedMeetings() async throws -> [TrashedMeeting] { [] }
    public func trash(_ meetingID: MeetingOverview.ID) async throws {
        throw MeetingStoreError.unavailable("Meetings can't be moved to the Trash here.")
    }
    public func restore(_ meetingID: MeetingOverview.ID) async throws {
        throw MeetingStoreError.unavailable("Meetings can't be restored here.")
    }
    @discardableResult
    public func emptyTrash() async throws -> Int { 0 }
    public func summaryTemplates() async -> [String] { [] }
    public func rewrite(_ meetingID: MeetingOverview.ID, template: String?, instruction: String?) async throws {
        throw MeetingStoreError.unavailable("Summaries can't be rewritten here.")
    }
}

/// A voice heard in a meeting (UI3): its label, the name shown, where the name came from, and how
/// many lines it spoke.
public struct MeetingVoice: Sendable, Hashable, Identifiable {
    /// The diarization label: "S1", "S2"…
    public var label: String
    public var name: String
    /// Named after a person (by you, the call window, the calendar or a voiceprint), not "Speaker N".
    public var named: Bool
    /// "you", "app", "calendar" or "voice"; nil while unnamed.
    public var source: String?
    public var lines: Int
    public var id: String { label }

    public init(label: String, name: String, named: Bool, source: String? = nil, lines: Int = 0) {
        self.label = label
        self.name = name
        self.named = named
        self.source = source
        self.lines = lines
    }

    /// "from the call window", "named by you", "remembered voice".
    public var sourceText: String? {
        switch source {
        case "you": "named by you"
        case "app": "from the call window"
        case "calendar": "the only other invitee"
        case "voice": "remembered voice"
        default: nil
        }
    }
}

/// A folder in the meetings library, with how many meetings are filed in it.
public struct MeetingFolder: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var createdAt: Date
    public var sortOrder: Int
    public var meetingCount: Int

    public init(id: String, name: String, createdAt: Date = Date(), sortOrder: Int = 0, meetingCount: Int = 0) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.sortOrder = sortOrder
        self.meetingCount = meetingCount
    }
}

public enum MeetingStoreError: Error, Sendable, LocalizedError {
    case notFound
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .notFound: "That meeting or item isn't there any more."
        case .unavailable(let reason): reason
        }
    }
}
