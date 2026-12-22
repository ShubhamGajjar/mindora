import CoreGraphics
import Foundation
import MindoraCore

/// What personal replay (MQ1) checks before it runs: the power source, how long since the last
/// key or click, Low Power Mode and heat. Read when the job comes due; nothing is watched.
public enum MacReplayConditions {
    public static func read() -> ReplayConditions {
        let anyInput = CGEventType(rawValue: ~0) ?? .null
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        let thermal = ProcessInfo.processInfo.thermalState
        // Under Home › Power's mode: High counts as plugged in, Low as Low Power Mode.
        let mode = PowerPlan.mode
        return ReplayConditions(
            onBattery: MacSpecsReader.onBattery().map(mode.onBattery), idleSeconds: idle.isFinite ? idle : 0,
            lowPowerMode: mode.lowPowerMode(ProcessInfo.processInfo.isLowPowerModeEnabled), hot: thermal == .serious || thermal == .critical)
    }
}
