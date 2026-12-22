import Foundation

// The values the main window's meeting screens show. They are plain, storage-free snapshots: a
// `MeetingStore` builds them (from sample data now, from `Store` and `MeetingService` later), and
// the views only ever see these.

/// The call app a meeting happened in.
public enum MeetingApp: String, Codable, Sendable, CaseIterable, Hashable {
    case teams, meet, zoom
    /// Any other call app (FaceTime, Webex, Slack…) or an imported meeting; `MeetingOverview.appName` says which.
    case other

    public var displayName: String {
        switch self {
        case .teams: "Teams"
        case .meet: "Meet"
        case .zoom: "Zoom"
        case .other: "Other"
        }
    }

    /// The library's app for a stored name: a browser call counts as Meet (that's what Mindora
    /// taps a browser for), and anything unknown is `.other`.
    public static func resolve(_ storedName: String) -> MeetingApp {
        if storedName.lowercased() == "browser" { return .meet }
        return MeetingApp(storedName: storedName) ?? .other
    }

    /// Reads the app names `StoredMeeting.app` uses ("teams", "meet", "google-meet", "zoom"…).
    public init?(storedName: String) {
        let name = storedName.lowercased()
        if name.contains("teams") {
            self = .teams
        } else if name.contains("meet") {
            self = .meet
        } else if name.contains("zoom") {
            self = .zoom
        } else {
            return nil
        }
    }
}

/// Someone in a meeting. `isMe` marks the Mac's owner ("You").
public struct Participant: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var isMe: Bool

    public init(id: String, name: String, isMe: Bool = false) {
        self.id = id
        self.name = name
        self.isMe = isMe
    }
}

/// One row of the meetings library.
public struct MeetingOverview: Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var start: Date
    public var app: MeetingApp
    public var duration: TimeInterval
    public var participants: [Participant]
    public var slideCount: Int
    /// The app's name as shown: "Teams", or "FaceTime" for an `.other` meeting.
    public var appName: String
    /// Where an imported meeting came from ("yogurt", "granola"…); nil for one recorded here.
    public var source: String?
    /// The folder it's filed in, if any.
    public var folderID: MeetingFolder.ID?
    /// Its summary is queued or being written (D6): the row says so, so you don't open a
    /// half-done note.
    public var summarizing = false

    public init(
        id: String, title: String, start: Date, app: MeetingApp, duration: TimeInterval, participants: [Participant],
        slideCount: Int, appName: String? = nil, source: String? = nil, folderID: MeetingFolder.ID? = nil
    ) {
        self.folderID = folderID
        self.id = id
        self.title = title
        self.start = start
        self.app = app
        self.duration = duration
        self.participants = participants
        self.slideCount = slideCount
        self.appName = appName ?? app.displayName
        self.source = source
    }

    /// "Imported from Yogurt", for a meeting that came from another app.
    public var sourceDescription: String? {
        guard let source, !source.isEmpty else { return nil }
        return "Imported from \(source.prefix(1).uppercased() + source.dropFirst())"
    }
}

/// A settled line of the transcript. `start` is seconds from the start of the meeting.
public struct TranscriptLine: Sendable, Hashable, Identifiable {
    public var id: String
    public var speakerID: Participant.ID
    public var start: TimeInterval
    public var text: String

    public init(id: String, speakerID: Participant.ID, start: TimeInterval, text: String) {
        self.id = id
        self.speakerID = speakerID
        self.start = start
        self.text = text
    }
}

/// A shared-screen slide Mindora captured, and when it was first shown.
public struct CapturedSlide: Sendable, Hashable, Identifiable {
    public var id: String
    public var number: Int
    /// Seconds from the start of the meeting.
    public var shownAt: TimeInterval
    public var title: String
    /// One line saying what the slide is about.
    public var caption: String
    /// The slide's text, for a drawn thumbnail when there's no image.
    public var bullets: [String]
    /// The captured image, when there is one.
    public var imageURL: URL?

    public init(
        id: String, number: Int, shownAt: TimeInterval, title: String, caption: String, bullets: [String] = [],
        imageURL: URL? = nil
    ) {
        self.id = id
        self.number = number
        self.shownAt = shownAt
        self.title = title
        self.caption = caption
        self.bullets = bullets
        self.imageURL = imageURL
    }
}

/// A task from the meeting that can be ticked off.
public struct MeetingActionItem: Sendable, Hashable, Identifiable {
    public var id: String
    public var task: String
    public var owner: String?
    public var due: Date?
    public var isDone: Bool

    public init(id: String, task: String, owner: String? = nil, due: Date? = nil, isDone: Bool = false) {
        self.id = id
        self.task = task
        self.owner = owner
        self.due = due
        self.isDone = isDone
    }
}

/// A titled list in the summary: a template's section, such as "Risks" or "Next steps".
public struct MeetingSummarySection: Sendable, Hashable, Identifiable {
    public var title: String
    public var lines: [String]

    public var id: String { title }

    public init(title: String, lines: [String]) {
        self.title = title
        self.lines = lines
    }
}

/// One of your own note lines, with what the meeting added under it.
public struct MeetingNoteLine: Sendable, Hashable, Identifiable {
    public var line: String
    public var details: [String]

    public var id: String { line }

    public init(line: String, details: [String] = []) {
        self.line = line
        self.details = details
    }
}

/// Where the meeting's summary stands.
public enum MeetingSummaryState: Sendable, Hashable {
    /// Written in Mindora's format: summary, sections, decisions, action items.
    case ready
    /// Kept as written (another app's summary, or a reply that ignored the format): show `summary` as Markdown.
    case markdown
    /// Not written yet: the transcript is there, the summary follows when a model is ready.
    case pending
}

/// Everything the meeting detail screen shows.
public struct MeetingDetail: Sendable, Hashable, Identifiable {
    public var overview: MeetingOverview
    public var summary: String
    public var decisions: [String]
    public var actionItems: [MeetingActionItem]
    public var transcript: [TranscriptLine]
    public var slides: [CapturedSlide]
    /// The meeting note, relative to the vault, once it's written.
    public var notePath: String?
    public var summaryState: MeetingSummaryState
    /// The summary template's extra sections, in its order.
    public var sections: [MeetingSummarySection]
    /// Your notes from the note's `## My notes`, with what the meeting added to each.
    public var notes: [MeetingNoteLine]
    /// The note file itself, when it exists (for Open in Obsidian).
    public var noteURL: URL?
    /// The note's Markdown as it is in the vault, for Share and Export; nil means use `markdown`.
    public var noteMarkdown: String?
    /// The mixed recording to listen to (`recording.m4a` in the meeting's folder), once it's made.
    public var recordingURL: URL?

    public var id: String { overview.id }

    public init(
        overview: MeetingOverview, summary: String, decisions: [String] = [], actionItems: [MeetingActionItem] = [],
        transcript: [TranscriptLine], slides: [CapturedSlide] = [], notePath: String? = nil,
        summaryState: MeetingSummaryState = .ready, sections: [MeetingSummarySection] = [], notes: [MeetingNoteLine] = [],
        noteURL: URL? = nil, noteMarkdown: String? = nil, recordingURL: URL? = nil
    ) {
        self.recordingURL = recordingURL
        self.overview = overview
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.transcript = transcript
        self.slides = slides
        self.notePath = notePath
        self.summaryState = summaryState
        self.sections = sections
        self.notes = notes
        self.noteURL = noteURL
        self.noteMarkdown = noteMarkdown
    }

    /// What Share and Export send: the note as it is in the vault, or the meeting rendered as Markdown.
    public var shareableMarkdown: String { noteMarkdown ?? markdown }

    public func participant(_ id: Participant.ID) -> Participant? {
        overview.participants.first { $0.id == id }
    }
}

/// The recording in progress.
public struct LiveMeeting: Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var app: MeetingApp
    public var startedAt: Date
    public var participants: [Participant]
    public var transcript: [TranscriptLine]
    public var slides: [CapturedSlide]
    /// True while the recording is paused: nothing is captured.
    public var isPaused: Bool
    /// The app's name as shown ("FaceTime" for an `.other` call).
    public var appName: String
    /// A line still being spoken, shown as a caption until its final text arrives.
    public var caption: TranscriptLine?
    /// What's wrong with the capture now (a silent call, the microphone lost), for the banner
    /// with its fix (UI3); nil while it records normally.
    public var problem: CaptureProblem?

    public init(
        id: String, title: String, app: MeetingApp, startedAt: Date, participants: [Participant],
        transcript: [TranscriptLine] = [], slides: [CapturedSlide] = [], isPaused: Bool = false, appName: String? = nil,
        caption: TranscriptLine? = nil, problem: CaptureProblem? = nil
    ) {
        self.problem = problem
        self.id = id
        self.title = title
        self.app = app
        self.startedAt = startedAt
        self.participants = participants
        self.transcript = transcript
        self.slides = slides
        self.isPaused = isPaused
        self.appName = appName ?? app.displayName
        self.caption = caption
    }

    public func participant(_ id: Participant.ID) -> Participant? {
        participants.first { $0.id == id }
    }
}

/// An answer to a question about a meeting, with the moments it came from.
public struct MeetingAnswer: Sendable, Hashable {
    public struct Source: Sendable, Hashable, Identifiable {
        /// The `[n]` the answer cites it by.
        public var number: Int
        /// Seconds into the meeting.
        public var at: TimeInterval
        public var excerpt: String

        public var id: Int { number }

        public init(number: Int, at: TimeInterval, excerpt: String) {
            self.number = number
            self.at = at
            self.excerpt = excerpt
        }
    }

    public var text: String
    public var sources: [Source]
    /// The model that wrote it, when one did.
    public var model: String?

    public init(text: String, sources: [Source] = [], model: String? = nil) {
        self.text = text
        self.sources = sources
        self.model = model
    }
}
