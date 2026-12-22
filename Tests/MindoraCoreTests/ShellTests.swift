import Foundation
import Testing
@testable import MindoraCore

@Suite struct ActivityStackTests {
    func activity(_ id: String, _ kind: ActivityKind) -> Activity {
        Activity(id: id, kind: kind, title: id, symbol: "circle")
    }

    @Test func ranksByPriorityThenArrival() {
        var stack = ActivityStack()
        stack.set(activity("music", .nowPlaying))
        stack.set(activity("rec", .recording))
        stack.set(activity("timer1", .timer))
        stack.set(activity("timer2", .timer))
        stack.set(activity("ask", .approval))
        #expect(stack.activities.map(\.id) == ["ask", "rec", "timer1", "timer2", "music"])
        #expect(stack.top?.id == "ask")
        #expect(stack.wings.left?.id == "ask" && stack.wings.right?.id == "rec")
    }

    @Test func replacesAndRemovesByID() {
        var stack = ActivityStack()
        stack.set(activity("meeting", .recording))
        stack.set(Activity(id: "meeting", kind: .summarizing, title: "Summarizing", symbol: "sparkles"))
        #expect(stack.activities.count == 1 && stack.top?.kind == .summarizing)
        stack.remove("meeting")
        #expect(stack.isEmpty && stack.wings.left == nil)
    }

    @Test func formatsElapsedTime() {
        let start = Date(timeIntervalSince1970: 1_000)
        let recording = Activity(id: "r", kind: .recording, title: "Recording", started: start, symbol: "record.circle")
        #expect(recording.elapsed(at: start.addingTimeInterval(751)) == "12:31")
        #expect(recording.elapsed(at: start.addingTimeInterval(3_725)) == "1:02:05")
        #expect(recording.elapsed(at: start.addingTimeInterval(-5)) == "0:00")
        #expect(activity("x", .timer).elapsed(at: start) == nil)
    }
}

@Suite struct ShellPlacementTests {
    @Test func autoStepsAsideForAnotherNotchApp() {
        #expect(ShellPlacement.resolve(.auto, runningApps: ["com.apple.finder"]).placement == .notch)
        let withBoringNotch = ShellPlacement.resolve(.auto, runningApps: ["theboringteam.boringnotch"])
        #expect(withBoringNotch.placement == .pill && withBoringNotch.reason.contains("Boring Notch"))
        #expect(ShellPlacement.resolve(.notch, runningApps: ["theboringteam.boringnotch"]).placement == .notch)
        #expect(ShellPlacement.resolve(.off, runningApps: []).placement == .off)
    }

    @Test func readsTheSettingLeniently() throws {
        let config = try JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"shell": {"notch": "pill"}}"#.utf8))
        #expect(config.shell.notch == .pill)
        let odd = try JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"shell": {"notch": "island"}}"#.utf8))
        #expect(odd.shell.notch == .auto)
    }
}

@Suite struct ShellGeometryTests {
    // A 14-inch MacBook Pro in points: 1512 × 982, a 185-point-wide camera notch 32 points tall.
    let builtIn = ShellRect(x: 0, y: 0, width: 1512, height: 982)
    // An external display to its right, with no notch.
    let external = ShellRect(x: 1512, y: 0, width: 2560, height: 1440)

    @Test func findsTheCameraNotchBetweenTheTopAreas() {
        let (notch, isReal) = ShellGeometry.notch(screen: builtIn, leftAreaWidth: 663.5, rightAreaWidth: 663.5, topInset: 32, menuBarHeight: 32)
        #expect(isReal)
        #expect(notch == ShellRect(x: 663.5, y: 950, width: 185, height: 32))
    }

    @Test func drawsANotchOnDisplaysWithoutOne() {
        let (notch, isReal) = ShellGeometry.notch(screen: external, leftAreaWidth: nil, rightAreaWidth: nil, topInset: 0, menuBarHeight: 24)
        #expect(!isReal)
        #expect(notch == ShellRect(x: 1512 + 1280 - 100, y: 1416, width: 200, height: 24))
    }

    @Test func placesThePanelAndThePill() {
        let notch = ShellRect(x: 663.5, y: 950, width: 185, height: 32)
        let expanded = ShellGeometry.expanded(notch: notch, width: 400, height: 132)
        #expect(expanded == ShellRect(x: 556, y: 850, width: 400, height: 132))
        #expect(notch.widened(by: 84).contains(x: 600, y: 970) && !notch.widened(by: 84).contains(x: 500, y: 970))
        let pill = ShellGeometry.pill(screen: external, menuBarHeight: 24, width: 260, height: 30)
        #expect(pill == ShellRect(x: 1512 + 1280 - 130, y: 1440 - 24 - 6 - 30, width: 260, height: 30))
        #expect(pill.maxY < 1440 - 24)  // Below the menu bar.
    }
}

@Suite struct PermissionKindTests {
    @Test func everyPermissionHasAReasonAndASettingsPane() {
        for kind in PermissionKind.allCases {
            #expect(!kind.reason.isEmpty && !kind.title.isEmpty)
            #expect(kind.settingsURL.hasPrefix("x-apple.systempreferences:com.apple.preference.security?Privacy_"))
        }
    }
}
