import MindoraCore
import Testing

@testable import MindoraUI

/// Home › Power: the tier comes from the inputs under the chosen mode.
@Suite struct PowerModeUITests {
    @Test func highRunsFullOnBatteryAndInLowPowerMode() {
        let inputs = MotionTier.Inputs(lowPowerMode: true, onBattery: true, batteryPercent: 10)
        #expect(MotionTier.choose(inputs.applying(.automatic)) == .efficient)
        #expect(MotionTier.choose(inputs.applying(.high)) == .full)
        #expect(!inputs.applying(.high).savingPower)
    }

    @Test func lowSavesOnPower() {
        let inputs = MotionTier.Inputs(onBattery: false)
        #expect(MotionTier.choose(inputs.applying(.low)) == .efficient)
        #expect(inputs.applying(.low).savingPower)
    }

    @Test func heatAndReduceMotionStillCount() {
        #expect(MotionTier.choose(MotionTier.Inputs(hot: true).applying(.high)) == .efficient)
        #expect(MotionTier.choose(MotionTier.Inputs(reduceMotion: true).applying(.high)) == .reduced)
    }
}
