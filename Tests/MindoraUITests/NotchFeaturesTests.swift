import CoreGraphics
import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

/// N1: what the notch shows for battery and level changes, and a file's question to the agent.
@MainActor
struct NotchFeaturesTests {
    @Test func batteryNotices() {
        #expect(NotchFeatures.notice(for: .pluggedIn(64, charging: true)) == ShellNotice(title: "Charging", detail: "64%", symbol: "bolt.fill"))
        #expect(NotchFeatures.notice(for: .unplugged(80)).title == "On battery")
        let low = NotchFeatures.notice(for: .low(18))
        #expect(low.isWarning)
        #expect(NotchFeatures.seconds(for: .low(18)) > NotchFeatures.seconds(for: .unplugged(18)))
    }

    @Test func levelNotices() {
        let volume = NotchFeatures.notice(for: SystemLevel(kind: .volume, value: 0.5))
        #expect(volume.level == 0.5)
        #expect(volume.detail == "50%")
        let muted = NotchFeatures.notice(for: SystemLevel(kind: .volume, value: 0.5, muted: true))
        #expect(muted.title == "Muted")
        #expect(muted.level == 0)
        #expect(muted.symbol == "speaker.slash.fill")
        #expect(NotchFeatures.notice(for: SystemLevel(kind: .brightness, value: 1)).symbol == "sun.max.fill")
    }

    @Test func aFilesQuestionNamesThePath() {
        let task = HubQuestion.fileTask(path: "/Users/me/Downloads/report.pdf", question: "What's the total?")
        #expect(task.contains("/Users/me/Downloads/report.pdf"))
        #expect(task.contains("What's the total?"))
    }

    @Test func anythingKeepsTheQuestionAsAsked() {
        let task = HubQuestion.anythingTask(question: "What's on my calendar tomorrow?")
        #expect(task.hasPrefix("What's on my calendar tomorrow?"))
        #expect(task.contains("short"))
    }

    /// While recording, a question carries the meeting so far, oldest first, newest kept.
    @Test func askingDuringAMeetingCarriesWhatsBeenSaid() {
        let said = [
            TranscriptSegment(speaker: .me, start: 5, end: 8, text: "Let's ship Friday."),
            TranscriptSegment(speaker: .them, start: 723, end: 730, text: "Budget is fine.", name: "Priya"),
        ]
        let task = HubQuestion.anythingTask(question: "When do we ship?", meeting: said)
        #expect(task.contains("[0:05]"))
        #expect(task.contains("[12:03] Priya: Budget is fine."))
        #expect(task.range(of: "ship Friday")!.lowerBound < task.range(of: "Budget")!.lowerBound)
        #expect(task.contains("Question: When do we ship?"))
        #expect(!task.contains("left out"))

        let long = (0..<2000).map { TranscriptSegment(speaker: .them, start: Double($0), end: Double($0) + 1, text: "line \($0) of the call") }
        let cut = HubQuestion.anythingTask(question: "q", meeting: long)
        #expect(cut.contains("left out"))
        #expect(cut.contains("line 1999 of the call"))
        #expect(!cut.contains("line 0 of the call"))
        #expect(cut.count < HubQuestion.meetingBudget + 1000)
    }

    @Test func theMeetingFieldAsksFirst() {
        #expect(MeetingFieldMode.allCases == [.ask, .note])
    }

    @Test func aQuestionRunsUntilAnswered() {
        #expect(HubQuestion(subject: .anything, text: "q").running)
        #expect(!HubQuestion(subject: .anything, text: "q", answer: "a").running)
        #expect(!HubQuestion(subject: .anything, text: "q", failure: "f").running)
    }

    @Test func barsStayInRange() {
        for time in stride(from: 0.0, to: 20, by: 0.37) {
            for level in VisualizerBars.levels(at: time) { #expect(level >= 0.2 && level <= 1.0001) }
        }
    }

    @Test func lowBatteryStaysUnderEverythingElse() {
        let low = NotchFeatures.lowBatteryActivity(12)
        #expect(low.kind == .battery)
        #expect(low.warning != nil, "amber in the ears")
        for kind in ActivityKind.allCases where kind != .battery { #expect(kind < .battery) }
    }

    @Test func sourceTimes() {
        #expect(HubAnswerView.clock(0) == "0:00")
        #expect(HubAnswerView.clock(723.9) == "12:03")
    }

    @Test func seekTimes() {
        #expect(SeekBar.clock(0) == "0:00")
        #expect(SeekBar.clock(83.9) == "1:23")
        #expect(SeekBar.clock(3725) == "1:02:05")
        #expect(SeekBar.clock(-4) == "0:00")
    }

    /// The hub's tabs slide on every tier, Low Power Mode too; only Reduce Motion jumps.
    @Test func hubTabsSlideUnlessReduceMotion() {
        for tier in MotionTier.allCases {
            #expect(HubTabBar.slide(motion: tier, reduceMotion: false) != nil)
            #expect(HubTabBar.slide(motion: tier, reduceMotion: true) == nil)
        }
        #expect(HubTabBar.idleLabel >= 0.75)
    }

    /// Press and hold (2026-12-20): the bubble follows the pointer over the nearest tab, stays
    /// within the bar, and lifts with a spring unless Reduce Motion.
    @Test func hubTabsPressAndHoldBubble() {
        let meeting = CGRect(x: 3, y: 3, width: 80, height: 24)
        let home = CGRect(x: 83, y: 3, width: 64, height: 24)
        let shelf = CGRect(x: 147, y: 3, width: 60, height: 24)
        let frames: [(HubTab, CGRect)] = [(.meeting, meeting), (.home, home), (.shelf, shelf)]
        #expect(HubTabBar.nearest(to: 100, among: frames) == .home)
        #expect(HubTabBar.nearest(to: 40, among: frames) == .meeting)
        // Dragged past either end: the end tab.
        #expect(HubTabBar.nearest(to: -30, among: frames) == .meeting)
        #expect(HubTabBar.nearest(to: 400, among: frames) == .shelf)
        #expect(HubTabBar.nearest(to: 10, among: []) == nil)
        let bounds = meeting.union(home).union(shelf)
        let growth = HubTabBar.bubbleGrowth
        // Over Home: Home's width and a little more all round, centred on the pointer.
        let bubble = HubTabBar.bubble(at: 115, rest: meeting, under: home, bounds: bounds)
        #expect(bubble.width == home.width + 2 * growth)
        #expect(bubble.height == meeting.height + 2 * growth)
        #expect(bubble.midX == 115)
        #expect(bubble.midY == meeting.midY)
        // Pulled past the ends: held within the bar, give or take its growth.
        let left = HubTabBar.bubble(at: -50, rest: meeting, under: meeting, bounds: bounds)
        #expect(left.minX == bounds.minX - growth)
        let right = HubTabBar.bubble(at: 500, rest: meeting, under: shelf, bounds: bounds)
        #expect(right.maxX == bounds.maxX + growth)
        for tier in MotionTier.allCases {
            #expect(HubTabBar.lift(motion: tier, reduceMotion: false) != nil)
            #expect(HubTabBar.lift(motion: tier, reduceMotion: true) == nil)
            #expect(HubTabBar.settleSpring(motion: tier, reduceMotion: false) != nil)
            #expect(HubTabBar.settleSpring(motion: tier, reduceMotion: true) == nil)
        }
        // The jello: stretched along the bar with the drag's speed either way, capped, and a
        // little flatter across it; at rest, its own shape.
        #expect(HubTabBar.stretch(forSpeed: 0) == 0)
        #expect(HubTabBar.stretch(forSpeed: -800) == HubTabBar.stretch(forSpeed: 800))
        #expect(HubTabBar.stretch(forSpeed: 800) < HubTabBar.maxStretch)
        #expect(HubTabBar.stretch(forSpeed: 50_000) == HubTabBar.maxStretch)
        #expect(HubTabBar.jello(0) == CGSize(width: 1, height: 1))
        let stretched = HubTabBar.jello(HubTabBar.maxStretch)
        #expect(stretched.width > 1 && stretched.height < 1 && stretched.height > 0.8)
    }
}
