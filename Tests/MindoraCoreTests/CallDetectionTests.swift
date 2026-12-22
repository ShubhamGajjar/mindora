import Foundation
import Synchronization
import Testing
@testable import MindoraCore

@Suite struct CallDetectorTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    @Test func startsAfterTheAppHoldsTheMicAndEndsAfterItLetsGo() {
        var detector = CallDetector(startAfter: 3, endAfter: 20)
        let teams: Set = ["com.microsoft.teams2.modulehost"]
        #expect(detector.update(micUsers: teams, events: [], now: at(0)).isEmpty)
        #expect(detector.update(micUsers: teams, events: [], now: at(2)).isEmpty)  // A device check, not yet a call.
        guard case .started(let call)? = detector.update(micUsers: teams, events: [], now: at(3)).first else {
            Issue.record("expected a call")
            return
        }
        #expect(call.app == .teams && call.started == at(0) && call.title == "Teams call")
        #expect(detector.update(micUsers: [], events: [], now: at(60)).isEmpty)  // Let go…
        #expect(detector.update(micUsers: teams, events: [], now: at(65)).isEmpty)  // …and back: the same call.
        #expect(detector.update(micUsers: [], events: [], now: at(70)).isEmpty)
        #expect(detector.update(micUsers: [], events: [], now: at(90)) == [.ended(call)])
    }

    @Test func reactsQuicklyByDefault() {
        var detector = CallDetector()
        _ = detector.update(micUsers: ["com.microsoft.teams2"], events: [], now: at(0))
        #expect(detector.update(micUsers: ["com.microsoft.teams2"], events: [], now: at(1.5)).count == 1)  // 1.5 s to notice…
        _ = detector.update(micUsers: [], events: [], now: at(10))
        #expect(detector.update(micUsers: [], events: [], now: at(12)).isEmpty)
        #expect(detector.update(micUsers: [], events: [], now: at(13)).count == 1)  // …3 s to call it over.
    }

    @Test func ignoresAppsThatArentCallApps() {
        var detector = CallDetector()
        for second in 0..<10 {
            #expect(detector.update(micUsers: ["com.apple.VoiceMemos", "/usr/libexec/something"], events: [], now: at(Double(second))).isEmpty)
        }
    }

    @Test func prefersACallAppOverABrowserAndNamesMeetFromTheCalendar() {
        var both = CallDetector()
        _ = both.update(micUsers: ["com.google.Chrome", "us.zoom.xos"], events: [], now: at(0))
        guard case .started(let zoom)? = both.update(micUsers: ["com.google.Chrome", "us.zoom.xos"], events: [], now: at(4)).first else {
            Issue.record("expected a call")
            return
        }
        #expect(zoom.app == .zoom)

        let standup = CalendarEvent(id: "e1", title: "Standup", start: at(-60), end: at(900), attendees: ["Priya"], link: "https://meet.google.com/abc-defg-hij")
        var browser = CallDetector()
        _ = browser.update(micUsers: ["company.thebrowser.dia"], events: [standup], now: at(0))
        guard case .started(let meet)? = browser.update(micUsers: ["company.thebrowser.dia"], events: [standup], now: at(3)).first else {
            Issue.record("expected a call")
            return
        }
        #expect(meet.app == .meet && meet.title == "Standup" && meet.event?.attendees == ["Priya"])
        #expect(meet.captureApp == "browser")  // The browser holds the call's audio.
    }

    @Test func matchesTheCalendarEventForThisApp() {
        let now = at(0)
        let teamsSync = CalendarEvent(id: "a", title: "Platform sync", start: at(-120), end: at(1_800), link: "https://teams.microsoft.com/l/meetup-join/xyz")
        let later = CalendarEvent(id: "b", title: "Later", start: at(7_200), end: at(9_000), link: "https://teams.microsoft.com/l/meetup-join/other")
        let zoomCall = CalendarEvent(id: "c", title: "Vendor", start: at(-60), end: at(1_800), link: "https://zoom.us/j/123")
        #expect(CallDetector.match(.teams, events: [later, zoomCall, teamsSync], now: now)?.id == "a")
        #expect(CallDetector.match(.zoom, events: [teamsSync, zoomCall], now: now)?.id == "c")
        #expect(CallDetector.match(.slack, events: [teamsSync], now: now) == nil)
    }
}

@Suite struct CalendarEventTests {
    @Test func findsCallLinksAndTheirApps() {
        let notes = "Join: <https://teams.microsoft.com/l/meetup-join/19%3ameeting> or dial in."
        #expect(CalendarEvent.findLink(in: [nil, "Room 4", notes]) == "https://teams.microsoft.com/l/meetup-join/19%3ameeting")
        #expect(CalendarEvent.findLink(in: ["https://example.com/agenda"]) == nil)
        let start = Date()
        #expect(CalendarEvent(id: "1", title: "x", start: start, end: start, link: "https://zoom.us/j/9").app == .zoom)
        #expect(CalendarEvent(id: "1", title: "x", start: start, end: start, link: "https://meet.google.com/a").app == .meet)
    }
}

@Suite struct CallRuleTests {
    let call = DetectedCall(id: "call_1", app: .teams, bundleID: "com.microsoft.teams2", started: Date(), event: nil)

    @Test func asksByDefaultAndFollowsTheRules() {
        var detection = MindoraConfig.Detection()
        #expect(detection.decide(call).action == .ask)
        detection.rules["teams"] = .auto
        #expect(detection.decide(call).action == .record)
        detection.rules["teams"] = .never
        #expect(detection.decide(call).action == .ignore)
        detection.enabled = false
        detection.rules = [:]
        #expect(detection.decide(call).action == .ignore)
    }

    @Test func recordsCalendarMeetingsOnlyWhenTurnedOn() {
        var withEvent = call
        withEvent.event = CalendarEvent(id: "e", title: "Sync", start: Date(), end: Date(), link: "https://teams.microsoft.com/l/x")
        var detection = MindoraConfig.Detection()
        #expect(detection.decide(withEvent).action == .ask)  // Off by default.
        detection.autoRecordCalendarMeetings = true
        #expect(detection.decide(withEvent).action == .record)
        #expect(detection.decide(call).action == .ask)  // No calendar link: still asks.
    }
}

/// Q6: a meeting that runs over into the next calendar event stays one call while the mic is held.
@Suite struct OvertimeCallTests {
    @Test func aMeetingThatRunsOverStaysOneCall() {
        var detector = CallDetector()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let first = CalendarEvent(id: "e1", title: "Standup", start: base, end: base.addingTimeInterval(1_800), link: "https://teams.microsoft.com/l/meetup-join/1")
        let second = CalendarEvent(id: "e2", title: "Review", start: base.addingTimeInterval(1_800), end: base.addingTimeInterval(3_600), link: "https://teams.microsoft.com/l/meetup-join/2")
        let mic: Set<String> = ["com.microsoft.teams2"]
        _ = detector.update(micUsers: mic, events: [first, second], now: base)
        _ = detector.update(micUsers: mic, events: [first, second], now: base.addingTimeInterval(2))
        #expect(detector.update(micUsers: mic, events: [first, second], now: base.addingTimeInterval(2_400)).isEmpty)
        #expect(detector.call?.event?.id == "e1")
    }
}

/// A microphone whose users the test sets.
final class FakeMicrophone: MicrophoneUsersProvider {
    private let users = Mutex<Set<String>>([])
    private let running = Mutex<Bool?>(nil)
    private let listings = Mutex(0)
    func set(_ ids: Set<String>) { users.withLock { $0 = ids } }
    /// Nil: the default answer (always running).
    func setInputRunning(_ value: Bool?) { running.withLock { $0 = value } }
    var timesListed: Int { listings.withLock { $0 } }
    func anyInputRunning() -> Bool { running.withLock { $0 } ?? true }
    func bundleIDsUsingMicrophone() -> Set<String> {
        listings.withLock { $0 += 1 }
        return users.withLock { $0 }
    }
}

@Suite struct CallWatcherTests {
    @Test func logsAndAnnouncesCalls() async throws {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: FileManager.default.temporaryDirectory.appending(path: "mindora-calls-\(UUID().uuidString)/config.json"))
        let microphone = FakeMicrophone()
        let clock = TestClock()
        let watcher = CallWatcher(microphone: microphone, calendar: nil, config: config, store: store, events: events, clock: { clock.date })
        var stream = await events.subscribe().makeAsyncIterator()

        microphone.set(["us.zoom.xos"])
        await watcher.check()
        clock.advance(4)
        await watcher.check()
        guard case .callStarted(let call, let action)? = await stream.next() else {
            Issue.record("expected callStarted")
            return
        }
        #expect(call.app == .zoom && action == "ask")
        #expect(try await store.recentCalls().first?.outcome == .asked)

        microphone.set([])
        await watcher.check()
        clock.advance(25)
        await watcher.check()
        #expect(await stream.next() == .callEnded(call))
        let logged = try #require(try await store.recentCalls().first)
        #expect(logged.outcome == .dismissed && logged.ended != nil)  // Nobody answered.

        await watcher.answered(call.id, outcome: .recorded, meetingID: "mtg_1")
        #expect(try await store.call(id: call.id)?.meetingID == "mtg_1")
    }

    @Test func endsAnOpenCallWhenDetectionIsTurnedOff() async throws {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: FileManager.default.temporaryDirectory.appending(path: "mindora-calls-\(UUID().uuidString)/config.json"))
        try await config.update { $0.meetings.detection.rules["teams"] = .auto }
        let microphone = FakeMicrophone()
        let clock = TestClock()
        let watcher = CallWatcher(microphone: microphone, calendar: nil, config: config, store: store, events: events, clock: { clock.date })
        var stream = await events.subscribe().makeAsyncIterator()
        microphone.set(["com.microsoft.teams2"])
        await watcher.check()
        clock.advance(4)
        await watcher.check()
        guard case .callStarted(let call, "record")? = await stream.next() else {
            Issue.record("expected a call to record")
            return
        }
        #expect(try await store.call(id: call.id)?.outcome == .notRecorded)  // Until recording really starts.
        try await config.update { $0.meetings.detection.enabled = false }
        await watcher.check()
        #expect(await stream.next() == .callEnded(call))
        #expect(await watcher.currentCall == nil)
        #expect(try await store.call(id: call.id)?.ended != nil)
    }
}

@Suite struct CallWatcherIdleTests {
    /// Q1: while no input device runs, the process list isn't read, and an open call ends.
    @Test func skipsTheProcessListWhileNoInputRuns() async throws {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: FileManager.default.temporaryDirectory.appending(path: "mindora-calls-\(UUID().uuidString)/config.json"))
        try await config.update { $0.meetings.detection.rules["teams"] = .auto }
        let microphone = FakeMicrophone()
        let clock = TestClock()
        let watcher = CallWatcher(microphone: microphone, calendar: nil, config: config, store: store, events: events, clock: { clock.date })
        microphone.setInputRunning(false)
        microphone.set(["com.microsoft.teams2"])  // Ignored: nothing records.
        await watcher.check()
        clock.advance(4)
        await watcher.check()
        #expect(microphone.timesListed == 0)
        #expect(await watcher.currentCall == nil)

        microphone.setInputRunning(true)
        await watcher.check()
        clock.advance(4)
        await watcher.check()
        #expect(microphone.timesListed == 2)
        #expect(await watcher.currentCall != nil)

        // The input stops: the call ends once the grace period passes, without listing again.
        microphone.setInputRunning(false)
        for _ in 0..<3 {
            clock.advance(2)
            await watcher.check()
        }
        #expect(microphone.timesListed == 2)
        #expect(await watcher.currentCall == nil)
    }
}

@Suite struct CalendarNamedNoteTests {
    @Test func namesTheNoteAfterTheEventAndListsAttendees() {
        let note = MeetingNote(
            id: "mtg_X", app: "teams", start: Date(timeIntervalSince1970: 1_800_000_000), duration: 60, transcript: [],
            timeZone: TimeZone(identifier: "UTC")!, eventTitle: "Platform sync: Q1", attendees: ["Priya Sharma", "Alex Chen"])
        #expect(note.relativePath() == "Mindora/Meetings/2027/01/2027-01-15 0800 Platform sync Q1.md")
        #expect(note.markdown.contains("title: \"Platform sync: Q1\""))
        #expect(note.markdown.contains("attendees:\n  - Priya Sharma\n  - Alex Chen"))
        var summarized = note
        summarized.summary = MeetingSummary(title: "Q1 budget talk", summary: "x", decisions: [], actionItems: [])
        #expect(summarized.title == "Platform sync: Q1")  // The event's title, not the model's.
    }
}

@Suite struct CallAppBundleTests {
    @Test func browserHelpersCountWhateverTheirCase() {
        #expect(CallApp.from(bundleID: "company.thebrowser.browser.helper") == .browser)  // Arc, as Core Audio reports it.
        #expect(CallApp.from(bundleID: "com.google.Chrome.helper") == .browser)
        #expect(CallApp.from(bundleID: "com.microsoft.teams2.modulehost") == .teams)
        #expect(CallApp.from(bundleID: "net.whatsapp.WhatsApp") == .whatsapp)
        #expect(CallApp.from(bundleID: "desktop.WhatsApp") == .whatsapp)
        #expect(CallApp.from(bundleID: "com.apple.CoreSpeech") == nil)
    }
}
