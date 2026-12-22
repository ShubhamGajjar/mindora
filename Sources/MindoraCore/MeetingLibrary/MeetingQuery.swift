import Foundation

/// What the library shows: search text, an optional app filter, an optional folder and an order. Stores may answer it
/// however suits them (the real one with SQLite FTS); `matches` and `sorted` are the reference
/// behaviour, used by `SampleMeetingStore` and the tests.
public struct MeetingQuery: Sendable, Hashable {
    public enum Sort: String, Sendable, CaseIterable, Hashable, Identifiable {
        case newest, oldest, title, longest

        public var id: Self { self }

        public var displayName: String {
            switch self {
            case .newest: "Newest First"
            case .oldest: "Oldest First"
            case .title: "Title"
            case .longest: "Longest First"
            }
        }
    }

    public var text: String
    public var app: MeetingApp?
    public var sort: Sort
    /// Only meetings filed in this folder; nil for every meeting.
    public var folderID: MeetingFolder.ID?
    /// Only meetings in no folder (the library's default tab). A search still looks everywhere.
    public var unfiledOnly: Bool

    public init(
        text: String = "", app: MeetingApp? = nil, sort: Sort = .newest, folderID: MeetingFolder.ID? = nil, unfiledOnly: Bool = false
    ) {
        self.text = text
        self.app = app
        self.sort = sort
        self.folderID = folderID
        self.unfiledOnly = unfiledOnly
    }

    /// True when the meeting passes the app and folder filters (search words aside).
    public func passesFilters(_ meeting: MeetingOverview) -> Bool {
        if let app, meeting.app != app { return false }
        if let folderID, meeting.folderID != folderID { return false }
        if unfiledOnly, folderID == nil, meeting.folderID != nil, terms.isEmpty { return false }
        return true
    }

    /// The search words, folded so "Réview" finds "review".
    var terms: [String] {
        text.split(whereSeparator: \.isWhitespace).map { Self.fold(String($0)) }
    }

    /// True when the meeting passes the app and folder filters and every search word appears in
    /// its title, app, a participant's name or (when given) its transcript.
    public func matches(_ meeting: MeetingOverview, transcript: [TranscriptLine] = []) -> Bool {
        guard passesFilters(meeting) else { return false }
        let terms = terms
        guard !terms.isEmpty else { return true }
        let haystack = Self.fold(
            ([meeting.title, meeting.appName] + meeting.participants.map(\.name) + transcript.map(\.text))
                .joined(separator: "\n"))
        return terms.allSatisfy { haystack.contains($0) }
    }

    /// Meetings in this query's order. Ties fall back to newest first, then the ID, so the order is stable.
    public func sorted(_ meetings: [MeetingOverview]) -> [MeetingOverview] {
        meetings.sorted { a, b in
            switch sort {
            case .newest where a.start != b.start: return a.start > b.start
            case .oldest where a.start != b.start: return a.start < b.start
            case .longest where a.duration != b.duration: return a.duration > b.duration
            case .title:
                let order = a.title.localizedStandardCompare(b.title)
                if order != .orderedSame { return order == .orderedAscending }
            default: break
            }
            return a.start != b.start ? a.start > b.start : a.id < b.id
        }
    }

    /// Filters and orders whole records.
    public func apply(to records: [MeetingDetail]) -> [MeetingOverview] {
        sorted(records.filter { matches($0.overview, transcript: $0.transcript) }.map(\.overview))
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
