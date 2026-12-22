import Foundation
import Testing
@testable import MindoraCore

// N1: battery activity rules and the volume and brightness steps (pure; no battery or keys).

@Suite struct SystemStatusTests {
    func battery(_ level: Int, plugged: Bool = false, charging: Bool? = nil) -> BatteryState {
        BatteryState(level: level, isCharging: charging ?? plugged, isPluggedIn: plugged, lowPowerMode: false)
    }

    // MARK: Steps

    @Test func stepsAreSixteenthsOrSixtyFourthsWithOptionShift() {
        #expect(SystemLevelStep.next(0.5, up: true, fine: false) == 9.0 / 16)
        #expect(SystemLevelStep.next(0.5, up: false, fine: false) == 7.0 / 16)
        #expect(SystemLevelStep.next(0.5, up: true, fine: true) == 33.0 / 64)
        #expect(SystemLevelStep.next(0.5, up: false, fine: true) == 31.0 / 64)
    }

    @Test func aLevelBetweenStepsSnapsOntoTheGrid() {
        // 0.52 is between 8/16 and 9/16: up goes to 9/16, down to 8/16 (not 7/16).
        #expect(SystemLevelStep.next(0.52, up: true, fine: false) == 9.0 / 16)
        #expect(SystemLevelStep.next(0.52, up: false, fine: false) == 8.0 / 16)
        // A fine step off the coarse grid, then a coarse step, lands back on it.
        let fine = SystemLevelStep.next(0.5, up: true, fine: true)
        #expect(SystemLevelStep.next(fine, up: true, fine: false) == 9.0 / 16)
    }

    @Test func aLevelReadBackSlightlyOffTheGridCountsAsOnIt() {
        let read = Double(Float(0.5) - Float.ulpOfOne)  // CoreAudio hands back Float32.
        #expect(SystemLevelStep.next(read, up: true, fine: false) == 9.0 / 16)
        #expect(SystemLevelStep.next(read, up: false, fine: false) == 7.0 / 16)
    }

    @Test func stepsStayWithinZeroAndOne() {
        #expect(SystemLevelStep.next(1, up: true, fine: false) == 1)
        #expect(SystemLevelStep.next(0, up: false, fine: false) == 0)
        #expect(SystemLevelStep.next(0.99, up: true, fine: false) == 1)
        #expect(SystemLevelStep.next(0.01, up: false, fine: true) == 0)
        #expect(SystemLevelStep.next(2, up: false, fine: false) == 15.0 / 16)
        #expect(SystemLevelStep.next(.nan, up: true, fine: false) == 1.0 / 16)
    }

    @Test func sixteenPressesGoFromSilentToFull() {
        var value = 0.0
        for _ in 0..<16 { value = SystemLevelStep.next(value, up: true, fine: false) }
        #expect(value == 1)
    }

    @Test func levelsAreClamped() {
        #expect(SystemLevel(kind: .volume, value: 1.4).value == 1)
        #expect(SystemLevel(kind: .brightness, value: -1).value == 0)
        #expect(BatteryState(level: 120, isCharging: false, isPluggedIn: true, lowPowerMode: false).level == 100)
    }

    // MARK: Battery alerts

    @Test func pluggingInAndUnpluggingShowTheLevel() {
        #expect(BatteryAlerts.alert(previous: battery(64), current: battery(64, plugged: true), lowShownAt: nil)
            == .pluggedIn(64, charging: true))
        #expect(BatteryAlerts.alert(previous: battery(100, plugged: true), current: battery(100, plugged: true, charging: false), lowShownAt: nil)
            == nil)
        #expect(BatteryAlerts.alert(previous: battery(99), current: battery(100, plugged: true, charging: false), lowShownAt: nil)
            == .pluggedIn(100, charging: false))
        #expect(BatteryAlerts.alert(previous: battery(64, plugged: true), current: battery(64), lowShownAt: nil) == .unplugged(64))
    }

    @Test func theFirstReadingShowsNothingUnlessAlreadyLow() {
        #expect(BatteryAlerts.alert(previous: nil, current: battery(64, plugged: true), lowShownAt: nil) == nil)
        #expect(BatteryAlerts.alert(previous: nil, current: battery(64), lowShownAt: nil) == nil)
        #expect(BatteryAlerts.alert(previous: nil, current: battery(15), lowShownAt: nil) == .low(15))
    }

    @Test func lowShowsOnceAtTwentyAndOnceAtTen() {
        var lowShownAt: Int?
        var previous: BatteryState? = battery(22)
        var shown: [BatteryAlert] = []
        for level in [21, 20, 19, 15, 11, 10, 9, 5] {
            let current = battery(level)
            let alert = BatteryAlerts.alert(previous: previous, current: current, lowShownAt: lowShownAt)
            if let alert { shown.append(alert) }
            lowShownAt = BatteryAlerts.lowShown(after: alert, current: current, previous: lowShownAt)
            previous = current
        }
        #expect(shown == [.low(20), .low(10)])
        #expect(lowShownAt == 10)
    }

    @Test func droppingStraightPastBothThresholdsShowsOnce() {
        let alert = BatteryAlerts.alert(previous: battery(25), current: battery(9), lowShownAt: nil)
        #expect(alert == .low(9))
        #expect(BatteryAlerts.lowShown(after: alert, current: battery(9), previous: nil) == 10)
        #expect(BatteryAlerts.alert(previous: battery(9), current: battery(8), lowShownAt: 10) == nil)
    }

    @Test func pluggingInResetsTheLowWarnings() {
        let plugged = battery(12, plugged: true)
        #expect(BatteryAlerts.alert(previous: battery(12), current: plugged, lowShownAt: 20) == .pluggedIn(12, charging: true))
        #expect(BatteryAlerts.lowShown(after: .pluggedIn(12, charging: true), current: plugged, previous: 20) == nil)
        // Charging past 20 never warns, even with nothing shown.
        #expect(BatteryAlerts.alert(previous: plugged, current: battery(13, plugged: true), lowShownAt: nil) == nil)
        // Unplugged again at 18: first the unplug, then low on the next reading.
        #expect(BatteryAlerts.alert(previous: battery(18, plugged: true), current: battery(18), lowShownAt: nil) == .unplugged(18))
        #expect(BatteryAlerts.alert(previous: battery(18), current: battery(18), lowShownAt: nil) == .low(18))
    }

    @Test func noBatteryShowsNothing() {
        #expect(BatteryAlerts.alert(previous: nil, current: nil, lowShownAt: nil) == nil)
        #expect(BatteryAlerts.alert(previous: battery(50), current: nil, lowShownAt: 20) == nil)
        #expect(BatteryAlerts.lowShown(after: nil, current: nil, previous: 20) == nil)
    }

    @Test func thresholds() {
        #expect(BatteryAlerts.lowThreshold(for: 50) == nil)
        #expect(BatteryAlerts.lowThreshold(for: 21) == nil)
        #expect(BatteryAlerts.lowThreshold(for: 20) == 20)
        #expect(BatteryAlerts.lowThreshold(for: 11) == 20)
        #expect(BatteryAlerts.lowThreshold(for: 10) == 10)
        #expect(BatteryAlerts.lowThreshold(for: 0) == 10)
    }
}
