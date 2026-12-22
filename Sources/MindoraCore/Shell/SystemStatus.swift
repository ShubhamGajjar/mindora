import Foundation

// N1: the battery and the volume and brightness keys, for the notch. The OS side is
// `IOKitBattery` and `MediaKeyHUD` in MindoraPlatform; everything here is pure.

// MARK: - Battery

/// The internal battery, as the notch shows it (N1 "Battery").
public struct BatteryState: Sendable, Equatable {
    /// 0–100.
    public var level: Int
    public var isCharging: Bool
    /// On AC power, charging or not (a full battery, or charging paused, still counts).
    public var isPluggedIn: Bool
    public var lowPowerMode: Bool
    /// macOS's estimate while on battery; nil while it's still working it out.
    public var minutesToEmpty: Int?
    /// macOS's estimate while charging; nil while it's still working it out.
    public var minutesToFull: Int?

    public init(
        level: Int, isCharging: Bool, isPluggedIn: Bool, lowPowerMode: Bool, minutesToEmpty: Int? = nil, minutesToFull: Int? = nil
    ) {
        self.level = min(100, max(0, level))
        self.isCharging = isCharging
        self.isPluggedIn = isPluggedIn
        self.lowPowerMode = lowPowerMode
        self.minutesToEmpty = minutesToEmpty
        self.minutesToFull = minutesToFull
    }
}

/// Reads the internal battery. A nil state means this Mac has no battery.
public protocol BatteryReading: Sendable {
    func current() async -> BatteryState?
    /// The state now, then one element each time it changes (event-driven, no polling). Ends when
    /// the consumer stops iterating.
    func changes() -> AsyncStream<BatteryState?>
}

/// A short battery activity for the notch.
public enum BatteryAlert: Sendable, Equatable {
    /// Just plugged in, at this level.
    case pluggedIn(Int, charging: Bool)
    /// Just unplugged, at this level.
    case unplugged(Int)
    /// On battery and down to a low threshold (20% or 10%); carries the level.
    case low(Int)
}

/// When a battery change is worth an activity (N1). Pure, so the rules are tested without a battery.
public enum BatteryAlerts {
    /// The low-battery thresholds, highest first. Each shows once per discharge.
    public static let lowThresholds = [20, 10]

    /// The lowest threshold `level` is at or below, or nil above them all: 15 → 20, 8 → 10, 50 → nil.
    public static func lowThreshold(for level: Int) -> Int? {
        lowThresholds.last { level <= $0 }
    }

    /// The activity for going from `previous` to `current`, or nil.
    ///
    /// - Plugging in → `.pluggedIn`; unplugging → `.unplugged`. Not on the first reading
    ///   (`previous` nil), so launching Mindora shows nothing.
    /// - On battery at or below 20%, or 10%, → `.low`, once per threshold: `lowShownAt` is the
    ///   lowest threshold already shown since the last plug-in (see `lowShown(after:current:previous:)`).
    ///   This also covers launching already low: the first reading on battery at 15% gives `.low(15)`.
    /// - No battery now → nil.
    public static func alert(previous: BatteryState?, current: BatteryState?, lowShownAt: Int?) -> BatteryAlert? {
        guard let current else { return nil }
        if let previous, previous.isPluggedIn != current.isPluggedIn {
            return current.isPluggedIn ? .pluggedIn(current.level, charging: current.isCharging) : .unplugged(current.level)
        }
        guard !current.isPluggedIn, let threshold = lowThreshold(for: current.level) else { return nil }
        if let lowShownAt, threshold >= lowShownAt { return nil }
        return .low(current.level)
    }

    /// The `lowShownAt` to pass next time: nil once plugged in (or with no battery), the threshold
    /// of a `.low` just shown, otherwise unchanged.
    public static func lowShown(after alert: BatteryAlert?, current: BatteryState?, previous lowShownAt: Int?) -> Int? {
        guard let current, !current.isPluggedIn else { return nil }
        if case .low(let level) = alert, let threshold = lowThreshold(for: level) { return threshold }
        return lowShownAt
    }
}

// MARK: - Volume and brightness

public enum SystemLevelKind: String, Sendable {
    case volume, brightness
}

/// A volume or brightness level just set by a key (N1 "Volume and brightness").
public struct SystemLevel: Sendable, Equatable {
    public var kind: SystemLevelKind
    /// 0…1.
    public var value: Double
    /// Volume only: the output is muted. Always false for brightness.
    public var muted: Bool

    public init(kind: SystemLevelKind, value: Double, muted: Bool = false) {
        self.kind = kind
        self.value = min(1, max(0, value))
        self.muted = muted
    }
}

/// One press of a volume or brightness key, as macOS steps it.
public enum SystemLevelStep {
    public static let steps = 16
    /// With ⌥⇧ held: a quarter step.
    public static let fineSteps = 64

    /// The level after one press: to the next point on the grid of 1/16 (1/64 when `fine`) above
    /// or below, so a level between points snaps onto the grid, as macOS does. Clamped to 0…1.
    public static func next(_ value: Double, up: Bool, fine: Bool) -> Double {
        let count = fine ? fineSteps : steps
        let position = min(1, max(0, value.isFinite ? value : 0)) * Double(count)
        // A level read back as 0.49999997 is on the grid: the tolerance keeps it from counting as below it.
        let tolerance = 1e-4
        let target = up ? (position + tolerance).rounded(.down) + 1 : (position - tolerance).rounded(.up) - 1
        return min(Double(count), max(0, target)) / Double(count)
    }
}

/// Why the keys can't be taken over.
public enum SystemKeysStart: Sendable, Equatable {
    case started
    /// No Accessibility permission (or macOS refused the tap): nothing is consumed.
    case needsAccessibility
    case failed(String)
}

/// Takes over the volume and brightness keys so the notch shows the level instead of macOS's
/// overlay (N1). A key it can't handle (no settable volume, no built-in display) passes to macOS.
public protocol SystemKeys: Sendable {
    /// Starts consuming the keys; `onLevel` gets each level set, on any thread. Starting again
    /// replaces the earlier handler.
    func start(onLevel: @escaping @Sendable (SystemLevel) -> Void) async -> SystemKeysStart
    /// Stops; every key goes to macOS again.
    func stop() async
}
