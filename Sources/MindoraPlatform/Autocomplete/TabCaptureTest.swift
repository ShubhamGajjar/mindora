import CoreGraphics
import Foundation
import MindoraCore
import Synchronization

/// S2's Tab check: arms a consuming key tap for a few seconds that swallows plain Tab (key-down and
/// key-up) and lets everything else through, ⌥Tab included, then disarms. Normally autocomplete's
/// tap only listens (PLAN.md §8); a consuming one is armed only while a suggestion shows.
///
/// It counts keys, never what they type, and reads the focused field's length and caret (not its
/// text) before and after to tell whether the app got the Tabs.
public struct TabCaptureTest: TabCaptureTesting {
    static let tabKey: CGKeyCode = 48

    private struct Counts {
        var caught = 0
        var optionTab = 0
        var otherTab = 0
        var otherKeys = 0
    }

    let probe: any CaretProbing

    public init(probe: any CaretProbing) {
        self.probe = probe
    }

    public func run(seconds: Double, press: Bool) async -> TabTestReport {
        var report = TabTestReport(seconds: seconds, pressed: press)
        if press, !CGPreflightPostEventAccess() {
            report.error = "Mindora can't press keys: Accessibility isn't granted"
            return report
        }
        report.fieldBefore = await probe.fingerprint()
        report.bundleID = await probe.frontmostBundleID()
        let counts = Mutex(Counts())
        let tap: EventTapThread
        do {
            tap = try EventTapThread.start(name: "dev.mindora.autocomplete.tabtest", mask: EventTapThread.mask([.keyDown, .keyUp]), listenOnly: false) {
                type, event in
                let down = type == .keyDown
                guard event.getIntegerValueField(.keyboardEventKeycode) == Int64(Self.tabKey) else {
                    if down { counts.withLock { $0.otherKeys += 1 } }
                    return false
                }
                let flags = event.flags
                if flags.contains(.maskAlternate) {
                    if down { counts.withLock { $0.optionTab += 1 } }
                    return false
                }
                if !flags.intersection([.maskCommand, .maskControl, .maskShift]).isEmpty {
                    if down { counts.withLock { $0.otherTab += 1 } }
                    return false
                }
                if down { counts.withLock { $0.caught += 1 } }
                return true
            }
        } catch {
            report.error = (error as? any LocalizedError)?.errorDescription ?? "\(error)"
            return report
        }
        report.armed = true
        if press {
            await pause(0.1)
            for _ in 0..<3 {
                Self.pressTab(option: false)
                await pause(0.04)
            }
            await pause(0.25)
            report.fieldAfterTabs = await probe.fingerprint()
            Self.pressTab(option: true)
            await pause(0.25)
            report.fieldAfterOptionTab = await probe.fingerprint()
        } else {
            await pause(seconds)
            report.fieldAfterTabs = await probe.fingerprint()
        }
        tap.stop()
        report.disarmed = true
        let final = counts.withLock { $0 }
        report.caught = final.caught
        report.optionTabPassed = final.optionTab
        report.otherTabPassed = final.otherTab
        report.otherKeys = final.otherKeys
        report.evaluate()
        return report
    }

    /// Tab (or ⌥Tab) down and up, marked as Mindora's so dictation's hotkey tap lets it by.
    static func pressTab(option: Bool) {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = SyntheticKeys.marker
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: tabKey, keyDown: down) else { continue }
            event.flags = option ? .maskAlternate : []
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticKeys.marker)
            event.post(tap: .cghidEventTap)
        }
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }
}
