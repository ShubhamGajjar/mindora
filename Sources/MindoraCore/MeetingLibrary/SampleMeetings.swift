import Foundation

/// Realistic sample meetings for the main window, previews and tests. Dates are relative to `now`,
/// so the library always looks recent.
public enum SampleMeetings {
    public static let you = Participant(id: "you", name: "You", isMe: true)
    public static let priya = Participant(id: "priya", name: "Priya Sharma")
    public static let arjun = Participant(id: "arjun", name: "Arjun Mehta")
    public static let meera = Participant(id: "meera", name: "Meera Iyer")
    public static let daniel = Participant(id: "daniel", name: "Daniel Brooks")
    public static let sana = Participant(id: "sana", name: "Sana Qureshi")
    public static let tom = Participant(id: "tom", name: "Tom Fischer")

    /// The ID of the "Weekly sync" meeting, the richest sample.
    public static let weeklySyncID = "mtg_weekly_sync"

    public static func records(now: Date = .now) -> [MeetingDetail] {
        [
            weeklySync(now: now), roadmapReview(now: now), designCrit(now: now), oneOnOne(now: now),
            vendorCall(now: now), sprintPlanning(now: now),
        ]
    }

    // MARK: - Weekly sync

    public static func weeklySync(now: Date = .now) -> MeetingDetail {
        let start = day(now, -1, hour: 10, minute: 0)
        var lines = Lines(prefix: "ws")
        lines.add("00:04", you, "Morning, both. Let's start with the 2.4 release, then the bug list.")
        lines.add("00:16", priya, "Sure. The 2.4 build went to QA last night, and most of the checklist is green.")
        lines.add("00:38", arjun, "Mostly green. There are two blockers on the export flow, both in the CSV path.")
        lines.add("01:02", you, "Are those regressions or new bugs?")
        lines.add("01:09", arjun, "Regressions, from last week's date-format change. The fix is small, I'll have it up today.")
        lines.add("02:20", priya, "I've put the status on screen. Three checks are left, and two of them are Arjun's blockers.")
        lines.add("02:51", priya, "The third is the accessibility audit. It's mostly labels on the new charts.")
        lines.add("04:12", you, "Okay. Can we still do the release review on Wednesday?")
        lines.add("04:20", arjun, "Honestly, nahi lagta. QA ko kam se kam do din chahiye after the fix lands.")
        lines.add("04:35", priya, "Review ko Thursday pe shift karte hain. That gives QA one clean run.")
        lines.add("04:49", you, "Thursday works. I'll move the invite and tell the design team.")
        lines.add("07:31", priya, "Quick look at export usage. CSV is seventy-one percent of exports, so these blockers really matter.")
        lines.add("07:58", arjun, "That matches the support tickets. Most complaints are about dates showing up wrong in Excel.")
        lines.add("08:20", you, "Then let's add an ISO date option to the export sheet. Is that a small change?")
        lines.add("08:31", arjun, "Small hai. मैं आज शाम तक PR डाल दूँगा, review कल सुबह कर लेना।")
        lines.add("09:05", you, "Perfect. Priya, can you own the release notes this time?")
        lines.add("09:13", priya, "Yes. I'll draft them tomorrow and share them in the channel by Wednesday evening.")
        lines.add("21:40", priya, "Last slide, next week's plan: code freeze on Friday and the release on Monday morning.")
        lines.add("22:06", you, "Agreed. Anything else from either of you?")
        lines.add("22:12", arjun, "Bas itna hi. Accessibility labels main chart ke saath hi kar dunga.")
        lines.add("22:25", you, "Great, thanks both. See you Thursday.")

        let slides = [
            CapturedSlide(
                id: "ws-1", number: 1, shownAt: seconds("02:18"), title: "2.4 release status",
                caption: "QA checklist: 38 of 41 checks passing, two CSV export blockers.",
                bullets: ["Build 2.4.0 (311) in QA", "38 of 41 checks passing", "Blockers: CSV export ×2", "Accessibility audit open"]),
            CapturedSlide(
                id: "ws-2", number: 2, shownAt: seconds("07:29"), title: "Export usage, last 30 days",
                caption: "CSV is 71% of exports; most happen on Mondays.",
                bullets: ["CSV 71% · PDF 22% · XLSX 7%", "Peak: Monday mornings", "Top ticket: dates in Excel"]),
            CapturedSlide(
                id: "ws-3", number: 3, shownAt: seconds("21:38"), title: "Next week",
                caption: "Code freeze Friday, release Monday, review moved to Thursday.",
                bullets: ["Thu: release review", "Fri: code freeze", "Mon: ship 2.4 to everyone"]),
        ]
        let overview = MeetingOverview(
            id: weeklySyncID, title: "Weekly sync", start: start, app: .teams, duration: 23 * 60,
            participants: [priya, arjun, you], slideCount: slides.count)
        return MeetingDetail(
            overview: overview,
            summary: """
                The 2.4 build is in QA with 38 of 41 checks passing. Two CSV export regressions from the \
                date-format change block the release, and the accessibility audit still needs chart labels. \
                The release review moves from Wednesday to Thursday so QA gets a clean run after the fix.
                """,
            decisions: [
                "Release review moves to Thursday.",
                "Add an ISO date option to the export sheet.",
                "Code freeze Friday, release Monday.",
            ],
            actionItems: [
                MeetingActionItem(
                    id: "ws-a1", task: "Fix the two CSV export regressions", owner: "Arjun", due: day(now, 0, hour: 18, minute: 0)),
                MeetingActionItem(
                    id: "ws-a2", task: "Move the release review to Thursday and update the invite", owner: "You", isDone: true),
                MeetingActionItem(id: "ws-a3", task: "Add an ISO date option to the export sheet", owner: "Arjun"),
                MeetingActionItem(
                    id: "ws-a4", task: "Draft the 2.4 release notes and share them in the channel", owner: "Priya",
                    due: day(now, 1, hour: 18, minute: 0)),
                MeetingActionItem(id: "ws-a5", task: "Add accessibility labels to the new charts", owner: "Arjun"),
            ],
            transcript: lines.all, slides: slides, notePath: "Meetings/Weekly sync.md")
    }

    // MARK: - Others

    static func roadmapReview(now: Date) -> MeetingDetail {
        let start = day(now, -3, hour: 15, minute: 30)
        var lines = Lines(prefix: "rr")
        lines.add("00:06", meera, "Thanks for joining. I want to land the Q1 themes today, not the full backlog.")
        lines.add("00:40", daniel, "I've grouped the requests into three themes: offline mode, team spaces and faster search.")
        lines.add("03:15", you, "Offline mode keeps coming up in enterprise calls. I'd put it first.")
        lines.add("03:44", meera, "Agreed, but it's the biggest. Can we split it so something ships in January?")
        lines.add("04:10", daniel, "Read-only offline first, then sync conflicts in February. That's doable.")
        lines.add("11:52", daniel, "Search is the cheap win. The new index cuts query time from 900 milliseconds to about 120.")
        lines.add("12:30", you, "Then search goes out with the January release too.")
        lines.add("31:05", meera, "Team spaces waits for Q2. Let's tell sales clearly so nobody promises it.")
        lines.add("31:40", you, "I'll write that up for the sales channel today.")
        let slides = [
            CapturedSlide(
                id: "rr-1", number: 1, shownAt: seconds("00:38"), title: "Q1 themes", caption: "Three themes from 212 customer requests.",
                bullets: ["Offline mode — 94 requests", "Team spaces — 71", "Faster search — 47"]),
            CapturedSlide(
                id: "rr-2", number: 2, shownAt: seconds("04:08"), title: "Offline mode, split", caption: "Read-only in January, sync in February.",
                bullets: ["Jan: read-only offline", "Feb: sync and conflicts", "Risk: storage limits on iPad"]),
            CapturedSlide(
                id: "rr-3", number: 3, shownAt: seconds("11:50"), title: "Search latency", caption: "New index: p50 down from 900 ms to 120 ms.",
                bullets: ["p50: 900 ms → 120 ms", "p95: 2.4 s → 380 ms", "Index size +18%"]),
            CapturedSlide(
                id: "rr-4", number: 4, shownAt: seconds("24:12"), title: "Staffing", caption: "Two engineers on offline, one on search.",
                bullets: ["Offline: Daniel + 1", "Search: 1 engineer", "Design: shared"]),
            CapturedSlide(
                id: "rr-5", number: 5, shownAt: seconds("31:00"), title: "Not in Q1", caption: "Team spaces moves to Q2.",
                bullets: ["Team spaces → Q2", "SSO audit log → Q2", "Public API → later"]),
        ]
        return MeetingDetail(
            overview: MeetingOverview(
                id: "mtg_roadmap", title: "Q1 roadmap review", start: start, app: .zoom, duration: 48 * 60,
                participants: [meera, daniel, you], slideCount: slides.count),
            summary: """
                Q1 focuses on offline mode and faster search. Offline ships read-only in January and adds sync \
                in February; the new search index ships in January. Team spaces moves to Q2.
                """,
            decisions: ["Offline mode is split: read-only in January, sync in February.", "Team spaces moves to Q2."],
            actionItems: [
                MeetingActionItem(id: "rr-a1", task: "Tell the sales channel team spaces is Q2", owner: "You"),
                MeetingActionItem(id: "rr-a2", task: "Write the read-only offline spec", owner: "Daniel", due: day(now, 4, hour: 17, minute: 0)),
            ],
            transcript: lines.all, slides: slides, notePath: "Meetings/Q1 roadmap review.md")
    }

    static func designCrit(now: Date) -> MeetingDetail {
        let start = day(now, -5, hour: 11, minute: 0)
        var lines = Lines(prefix: "dc")
        lines.add("00:05", sana, "I'll share the new onboarding. It's four screens now instead of seven.")
        lines.add("01:20", arjun, "Permission screen pe copy thoda lamba hai. Can we cut it to one line?")
        lines.add("01:42", sana, "Yes, I'll try one line plus a Learn more link.")
        lines.add("06:10", you, "I like that the vault step is optional now. People can skip it and come back.")
        lines.add("09:30", sana, "Last one: the empty state after setup. It suggests recording your next meeting.")
        lines.add("10:02", arjun, "Looks good. Ship karte hain after the copy fix.")
        let slides = [
            CapturedSlide(
                id: "dc-1", number: 1, shownAt: seconds("00:20"), title: "Onboarding v3", caption: "Seven screens down to four.",
                bullets: ["Welcome", "Permissions", "Vault (optional)", "Ready"]),
            CapturedSlide(
                id: "dc-2", number: 2, shownAt: seconds("09:28"), title: "After setup", caption: "Empty state suggests recording the next meeting.",
                bullets: ["Next meeting: 2:00 PM", "Record it with Mindora", "Or open a past note"]),
        ]
        return MeetingDetail(
            overview: MeetingOverview(
                id: "mtg_design_crit", title: "Design crit: onboarding", start: start, app: .meet, duration: 25 * 60,
                participants: [sana, arjun, you], slideCount: slides.count),
            summary: "Onboarding drops from seven screens to four. The permission copy gets shorter; the vault step stays optional.",
            decisions: ["Ship onboarding v3 after the copy fix."],
            actionItems: [
                MeetingActionItem(id: "dc-a1", task: "Shorten the permission screen copy to one line", owner: "Sana"),
            ],
            transcript: lines.all, slides: slides, notePath: "Meetings/Design crit onboarding.md")
    }

    static func oneOnOne(now: Date) -> MeetingDetail {
        let start = day(now, -6, hour: 16, minute: 0)
        var lines = Lines(prefix: "oo")
        lines.add("00:03", priya, "Hi! Just a quick one today, I have a hard stop at four thirty.")
        lines.add("00:20", you, "No problem. How's the release prep feeling?")
        lines.add("00:31", priya, "Thoda hectic, but manageable. I'd like to hand off the QA triage to Arjun next sprint.")
        lines.add("01:10", you, "That makes sense. Let's raise it at planning so it's visible.")
        lines.add("12:40", priya, "Also, I'd like to go to the accessibility conference in March.")
        lines.add("13:02", you, "Yes, send me the details and I'll approve the budget.")
        return MeetingDetail(
            overview: MeetingOverview(
                id: "mtg_one_on_one", title: "1:1 with Priya", start: start, app: .teams, duration: 18 * 60,
                participants: [priya, you], slideCount: 0),
            summary: "Priya wants to hand QA triage to Arjun next sprint and attend the accessibility conference in March.",
            actionItems: [
                MeetingActionItem(id: "oo-a1", task: "Approve the conference budget", owner: "You"),
                MeetingActionItem(id: "oo-a2", task: "Raise the QA triage handoff at planning", owner: "Priya", isDone: true),
            ],
            transcript: lines.all, notePath: "Meetings/1-1 with Priya.md")
    }

    static func vendorCall(now: Date) -> MeetingDetail {
        let start = day(now, -9, hour: 18, minute: 30)
        var lines = Lines(prefix: "vc")
        lines.add("00:08", tom, "Thanks for making time. I'll walk you through our on-prem inference box.")
        lines.add("02:30", you, "Our main requirement is that nothing leaves the customer's network.")
        lines.add("02:52", tom, "Understood. Everything runs locally, and updates are signed bundles you install yourself.")
        lines.add("09:15", you, "What does a 48 gigabyte model setup cost per seat?")
        lines.add("09:40", tom, "I'll send a quote tomorrow, it depends on the volume tier.")
        return MeetingDetail(
            overview: MeetingOverview(
                id: "mtg_vendor", title: "Vendor call: on-prem inference", start: start, app: .zoom, duration: 22 * 60,
                participants: [tom, you], slideCount: 0),
            summary: "Tom presented an on-prem inference box that runs fully offline with signed updates. A quote follows.",
            actionItems: [MeetingActionItem(id: "vc-a1", task: "Send the per-seat quote", owner: "Tom")],
            transcript: lines.all)
    }

    static func sprintPlanning(now: Date) -> MeetingDetail {
        let start = day(now, -12, hour: 9, minute: 30)
        var lines = Lines(prefix: "sp")
        lines.add("00:10", you, "Let's plan sprint 31. Capacity is a bit lower, Priya is out on Friday.")
        lines.add("03:25", arjun, "Export fixes and the chart labels fit. Search indexing maybe next sprint.")
        lines.add("05:40", priya, "I'll take release notes and QA triage this time.")
        lines.add("38:50", you, "Okay, that's the sprint. Thanks everyone.")
        let slides = [
            CapturedSlide(
                id: "sp-1", number: 1, shownAt: seconds("00:30"), title: "Sprint 31 capacity", caption: "Capacity 34 points, Priya out Friday.",
                bullets: ["Capacity: 34 points", "Carry-over: 5 points", "Priya out Friday"]),
        ]
        return MeetingDetail(
            overview: MeetingOverview(
                id: "mtg_sprint", title: "Sprint planning", start: start, app: .teams, duration: 41 * 60,
                participants: [priya, arjun, you], slideCount: slides.count),
            summary: "Sprint 31 takes the export fixes and chart labels; search indexing waits for sprint 32.",
            actionItems: [MeetingActionItem(id: "sp-a1", task: "Update the sprint board", owner: "You", isDone: true)],
            transcript: lines.all, slides: slides)
    }

    // MARK: - The live recording script

    /// One line a sample recording "hears", and the slide captured with it, if any.
    public struct LiveCue: Sendable {
        public var speaker: Participant
        public var text: String
        public var slide: CapturedSlide?
    }

    /// What a sample recording hears, line by line, with the slides it captures on the way.
    public static let liveScript: [LiveCue] = [
        LiveCue(speaker: priya, text: "Okay, I think we're recording. Let's do a quick design review of the export sheet."),
        LiveCue(
            speaker: arjun, text: "I'll share my screen. Yeh naya export sheet hai, with the ISO date option.",
            slide: CapturedSlide(
                id: "live-1", number: 1, shownAt: 0, title: "Export sheet", caption: "The new ISO date option in the export sheet.",
                bullets: ["Format: CSV · PDF · XLSX", "Dates: Local · ISO 8601", "Include headers"])),
        LiveCue(speaker: you, text: "Nice. Should ISO be the default for CSV?"),
        LiveCue(speaker: priya, text: "I'd keep local as the default and remember the last choice."),
        LiveCue(speaker: arjun, text: "Theek hai, last choice yaad rakhenge. It's one line."),
        LiveCue(speaker: you, text: "And the preview row underneath, does it update live?"),
        LiveCue(
            speaker: arjun, text: "Yes, here's the preview with ISO dates selected.",
            slide: CapturedSlide(
                id: "live-2", number: 2, shownAt: 0, title: "Preview row", caption: "The preview row updates as the format changes.",
                bullets: ["2026-12-15, Invoice 4411, ₹12,400", "2026-12-16, Invoice 4412, ₹8,950"])),
        LiveCue(speaker: priya, text: "Looks clean. Let's ship it with 2.4."),
        LiveCue(speaker: you, text: "Agreed. Arjun, can you add a test for the date formats?"),
        LiveCue(speaker: arjun, text: "Haan, I'll add it before the freeze."),
    ]
    public static let liveParticipants = [priya, arjun, you]

    // MARK: - Helpers

    /// "mm:ss" as seconds.
    static func seconds(_ text: String) -> TimeInterval {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    /// A time on the day `offset` days from `now`.
    static func day(_ now: Date, _ offset: Int, hour: Int, minute: Int) -> Date {
        let calendar = Calendar.current
        let base = calendar.date(byAdding: .day, value: offset, to: now) ?? now
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
    }

    struct Lines {
        let prefix: String
        var all: [TranscriptLine] = []

        mutating func add(_ time: String, _ speaker: Participant, _ text: String) {
            all.append(TranscriptLine(id: "\(prefix)-\(all.count + 1)", speakerID: speaker.id, start: SampleMeetings.seconds(time), text: text))
        }
    }
}
