import Foundation
import Testing
@testable import MindoraCore

/// N2: when the menu bar's Live Activity shows, what it says, and when it updates.
struct LiveActivityRulesTests {
    private let since = Date(timeIntervalSince1970: 1_000)

    private func recording(detail: String = "Priya: hello") -> Activity {
        Activity(
            id: "meeting", kind: .recording, title: "Launch planning", detail: detail, started: since, symbol: "record.circle.fill",
            actions: [ActivityAction(id: "pause", title: "Pause"), ActivityAction(id: "stop", title: "Stop", isPrimary: true)], badge: "Teams")
    }

    @Test func onlyWithTheSwitchAndThePill() {
        #expect(LiveActivityRules.shouldPublish(enabled: true, placement: .pill))
        #expect(!LiveActivityRules.shouldPublish(enabled: true, placement: .notch))
        #expect(!LiveActivityRules.shouldPublish(enabled: false, placement: .pill))
        #expect(!LiveActivityRules.shouldPublish(enabled: true, placement: .off))
    }

    @Test func theTopActivityWithItsButtons() throws {
        let music = Activity(id: "music", kind: .nowPlaying, title: "Song", symbol: "music.note")
        let content = try #require(LiveActivityRules.content(for: [recording(), music]))
        #expect(content.activityID == "meeting")
        #expect(content.started == since, "the system draws the timer")
        #expect(content.buttons.map(\.id) == ["pause", "stop"])
        #expect(content.more == 0, "now playing doesn't count")
        #expect(LiveActivityRules.content(for: [music]) == nil, "macOS shows its own now playing")
        #expect(LiveActivityRules.content(for: []) == nil)
    }

    @Test func neverIsLeftOffAndOnlyRecordingsKeepATimer() throws {
        let prompt = Activity(
            id: "call.teams", kind: .approval, title: "Teams call", started: since, symbol: "phone",
            actions: [ActivityAction(id: "record", title: "Record", isPrimary: true), ActivityAction(id: "never", title: "Never")])
        let content = try #require(LiveActivityRules.content(for: [prompt]))
        #expect(content.buttons.map(\.id) == ["record"])
        #expect(content.started == nil)
    }

    @Test func aCaptionAloneWaits() throws {
        let first = try #require(LiveActivityRules.content(for: [recording(detail: "a")]))
        let caption = try #require(LiveActivityRules.content(for: [recording(detail: "b")]))
        let sent = Date(timeIntervalSince1970: 2_000)
        #expect(LiveActivityRules.shouldSend(first, after: nil, lastSent: nil))
        #expect(!LiveActivityRules.shouldSend(first, after: first, lastSent: sent), "nothing changed")
        #expect(!LiveActivityRules.shouldSend(caption, after: first, lastSent: sent, now: sent.addingTimeInterval(3)))
        #expect(LiveActivityRules.shouldSend(caption, after: first, lastSent: sent, now: sent.addingTimeInterval(11)))
        var paused = caption
        paused.title = "Paused"
        #expect(LiveActivityRules.shouldSend(paused, after: first, lastSent: sent, now: sent.addingTimeInterval(1)), "a new title goes at once")
    }

    @Test func theSwitchIsOffByDefault() throws {
        let shell = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data("{}".utf8))
        #expect(!shell.liveActivities)
        #expect(!NotchFeature.liveActivities.isOn(in: shell))
    }
}
