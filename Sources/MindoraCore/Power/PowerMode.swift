import Synchronization

/// How Mindora treats power (Home › Power, the user's ask 2026-12-21).
///
/// - **automatic**: follows the Mac: Low Power Mode, the battery and its charge.
/// - **high**: as if plugged in and out of Low Power Mode, whatever the Mac's power plan.
/// - **low**: as if Low Power Mode were on, all the time.
///
/// Heat and Reduce Motion still count in every mode: one protects the Mac, the other is an
/// accessibility choice, and neither is a power plan.
public enum PowerMode: String, Codable, Sendable, CaseIterable, Hashable {
    case automatic, high, low

    /// Low Power Mode as Mindora should treat it, given what macOS says.
    public func lowPowerMode(_ real: Bool) -> Bool {
        switch self {
        case .automatic: real
        case .high: false
        case .low: true
        }
    }

    /// On battery as Mindora should treat it: High counts as plugged in.
    public func onBattery(_ real: Bool) -> Bool {
        self == .high ? false : real
    }
}

/// The power mode in force, readable from any thread: the app sets it from `config.json`, and
/// everything that reads power (motion, autocomplete, Hey Mindora, personal replay) applies it.
public enum PowerPlan {
    private static let current = Mutex(PowerMode.automatic)

    public static var mode: PowerMode {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }
}
