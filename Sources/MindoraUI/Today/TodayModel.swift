import Foundation
import MindoraCore
import Observation

/// What Today shows besides Now (B3, BToday): today's next events, the last meeting, dictation
/// and answer, and the week. Read once each time Today opens (and again after a recording ends);
/// nothing polls, so Today at rest costs nothing (BTodayQuiet).
@MainActor
@Observable
final class TodayModel {
    /// A card Today can show; Now always shows. Customize… hides the others.
    enum Card: String, CaseIterable, Identifiable {
        case next, attention, recent, week
        var id: Self { self }
        var title: String {
            switch self {
            case .next: "Next up"
            case .attention: "Attention"
            case .recent: "Recent"
            case .week: "This week"
            }
        }
    }

    /// Something that waits on you, from any section.
    struct AttentionItem: Identifiable, Equatable {
        var id: String
        var title: String
        /// Where it's from and its state: "Assistant · waiting", "Settings", "Models · 62%".
        var source: String
        var section: SidebarSection
        var tab: String?
    }

    struct RecentMeeting: Equatable {
        var id: String
        var title: String
        var start: Date
        /// The first thing decided, when the summary has one.
        var decided: String?
        var openToDos: Int
    }

    struct RecentDictation: Equatable {
        var text: String
        var app: String?
        var created: Date
        var language: String?
    }

    struct RecentAnswer: Equatable {
        var question: String
        var updatedAt: Date
    }

    /// One day of the week strip.
    struct Day: Identifiable, Equatable {
        var date: Date
        var meetings: Int
        var words: Int
        var id: Date { date }
    }

    private(set) var events: [CalendarEvent] = []
    private(set) var meeting: RecentMeeting?
    private(set) var dictation: RecentDictation?
    private(set) var answer: RecentAnswer?
    private(set) var week: [Day] = []
    private(set) var loaded = false

    /// Reads everything Today shows, off what the app already keeps.
    func load(window: MainWindowModel, services: MainWindowServices?, now: Date = .now) async {
        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: now)
        let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) ?? now.addingTimeInterval(86_400)
        if let provider = services?.calendar {
            events = Self.upcoming(await provider.events(from: now.addingTimeInterval(-15 * 60), to: endOfDay), now: now)
        }
        let recent = await window.meetings.recentMeetings(limit: 5)
        if let latest = recent.first(where: { !$0.summarizing }) ?? recent.first {
            let detail = try? await window.meetings.store.meeting(id: latest.id)
            meeting = RecentMeeting(
                id: latest.id, title: latest.title, start: latest.start, decided: detail?.decisions.first,
                openToDos: detail?.actionItems.filter { !$0.isDone }.count ?? 0)
        } else {
            meeting = nil
        }
        var latestDictation: StoredDictation?
        if let store = services?.dictation?.store {
            latestDictation = (try? await store.recentDictations(limit: 1))?.first
        }
        dictation = latestDictation.map { RecentDictation(text: $0.text, app: $0.appName, created: $0.created, language: $0.language) }
        if let chat = services?.assistant?.history.first {
            answer = RecentAnswer(question: chat.title, updatedAt: chat.updatedAt)
        } else {
            answer = nil
        }
        // The week from the store's own sums: every meeting and every dictated word, however many.
        if let store = services?.store, let first = calendar.date(byAdding: .day, value: -6, to: startOfDay) {
            let meetings = (try? await store.meetingTallies(since: first)) ?? []
            let words = (try? await store.statTotals(StatName.dictationWords, from: AutocompleteStatsDelta.day(of: first))) ?? [:]
            week = Self.week(meetingStarts: meetings.map(\.start), wordsByDay: words, now: now)
        }
        loaded = true
    }

    /// Today's events still to come or under way, earliest first.
    static func upcoming(_ events: [CalendarEvent], now: Date) -> [CalendarEvent] {
        events.filter { $0.end > now }.sorted { $0.start < $1.start }
    }

    /// The last seven days, today last: meetings recorded and words dictated each day.
    static func week(meetingStarts: [Date], wordsByDay: [String: Int], now: Date, calendar: Calendar = .statsDays) -> [Day] {
        let today = calendar.startOfDay(for: now)
        return (0..<7).reversed().compactMap { back -> Day? in
            guard let day = calendar.date(byAdding: .day, value: -back, to: today),
                let next = calendar.date(byAdding: .day, value: 1, to: day)
            else { return nil }
            let count = meetingStarts.filter { $0 >= day && $0 < next }.count
            let words = wordsByDay[AutocompleteStatsDelta.day(of: day, calendar: calendar)] ?? 0
            return Day(date: day, meetings: count, words: words)
        }
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// What waits on you: approvals (call prompts aside: they're Now's), missing permissions that
    /// Mindora needs, and downloads under way.
    static func attention(
        activities: [Activity], permissions: [PermissionKind: PermissionState], downloads: [String: ModelDownloadProgress]
    ) -> [AttentionItem] {
        var items: [AttentionItem] = []
        for approval in activities where approval.kind == .approval && !approval.id.hasPrefix("call.") {
            items.append(AttentionItem(id: approval.id, title: approval.title, source: "Assistant · waiting", section: .assistant))
        }
        // Asked for at the moment they're needed: listed once macOS has said no, or (the three a
        // fresh Mac needs first) while it hasn't been asked yet.
        let needed: [PermissionKind] = [.microphone, .accessibility, .calendar, .screenRecording, .systemAudio, .inputMonitoring]
        for kind in needed {
            let state = permissions[kind] ?? .unknown
            let missing = state == .denied || (state == .notDetermined && [.microphone, .accessibility, .calendar].contains(kind))
            if missing {
                items.append(AttentionItem(id: "permission.\(kind.rawValue)", title: "\(kind.title) permission missing", source: "Settings", section: .settings, tab: "permissions"))
            }
        }
        for (id, progress) in downloads.sorted(by: { $0.key < $1.key }) {
            let name = id.split(separator: "/").last.map(String.init) ?? id
            let percent = progress.fraction.map { " · \(Int(($0 * 100).rounded()))%" } ?? ""
            items.append(AttentionItem(id: "download.\(id)", title: "\(name) downloading", source: "Models\(percent)", section: .models))
        }
        return items
    }

    /// "Mon", "Tue"… for the week strip.
    static func weekday(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated))
    }

    /// "1.2k words", "640 words".
    static func words(_ count: Int) -> String {
        count >= 1_000 ? "\((Double(count) / 1_000).formatted(.number.precision(.fractionLength(1))))k words" : "\(count) words"
    }
}
