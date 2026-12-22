import Foundation
import MindoraCore
import Observation

/// Runs the notch's optional features (N1) as their switches say: now playing from any app, the
/// battery's notices, the volume and brightness keys, and the swipe gestures. Each starts when
/// it's turned on and stops when it's turned off, so a feature that's off costs nothing.
@MainActor
@Observable
public final class NotchFeatures {
    /// Now playing's two sources, reached through closures (the switch lives in MindoraPlatform).
    public struct NowPlayingSwitch: Sendable {
        public var use: @Sendable (Bool) -> Void
        public var available: @Sendable () -> Bool

        public init(use: @escaping @Sendable (Bool) -> Void, available: @escaping @Sendable () -> Bool) {
            self.use = use
            self.available = available
        }
    }

    /// The battery now; nil on a Mac without one, or while the feature is off.
    public private(set) var battery: BatteryState?
    /// False on a Mac with no battery, once read.
    public private(set) var hasBattery: Bool?
    /// Why the volume and brightness keys aren't taken over, when they aren't.
    public private(set) var keysProblem: String?
    /// Why Live Activities aren't showing (N2), as the app's publisher reports it.
    public var liveActivitiesProblem: String?

    private let shell: ShellModel
    private let batteryReader: (any BatteryReading)?
    private let keys: (any SystemKeys)?
    private let nowPlaying: NowPlayingSwitch?
    /// Turns the controller's swipe monitors on and off.
    @ObservationIgnored public var setGestures: ((Bool) -> Void)?
    @ObservationIgnored private var batteryTask: Task<Void, Never>?
    @ObservationIgnored private var keysOn = false
    @ObservationIgnored private var applied: Set<NotchFeature>?
    @ObservationIgnored private var watching: Task<Void, Never>?

    public init(shell: ShellModel, battery: (any BatteryReading)?, keys: (any SystemKeys)?, nowPlaying: NowPlayingSwitch?) {
        self.shell = shell
        batteryReader = battery
        self.keys = keys
        self.nowPlaying = nowPlaying
    }

    /// Whether now playing can read any app (the adapter is bundled and works).
    public var anyAppAvailable: Bool { nowPlaying?.available() ?? false }

    /// Follows the switches from now on.
    public func start() {
        guard watching == nil else { return }
        apply(active)
        watching = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Wakes on the next change to the switches.
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.shell.features
                        _ = self.shell.placement
                    } onChange: {
                        continuation.resume()
                    }
                }
                self.apply(self.active)
            }
        }
    }

    /// The switches as they apply now: with the pill in use, the notch-only ones (the volume and
    /// brightness keys, the swipe gestures) pause, since nothing would show them and the Pill page
    /// hides their switches (review fix).
    private var active: Set<NotchFeature> {
        shell.placement == .pill ? shell.features.filter { !$0.onlyAtNotch } : shell.features
    }

    func apply(_ features: Set<NotchFeature>) {
        guard features != applied else { return }
        let before = applied ?? []
        applied = features
        nowPlaying?.use(features.contains(.nowPlayingAnyApp))
        if features.contains(.gestures) != before.contains(.gestures) || before.isEmpty {
            setGestures?(features.contains(.gestures))
        }
        if features.contains(.battery) { startBattery() } else { stopBattery() }
        if features.contains(.systemHUD) { startKeys() } else { stopKeys() }
    }

    // MARK: Battery

    private func startBattery() {
        guard batteryTask == nil, let batteryReader else { return }
        batteryTask = Task { [weak self] in
            var previous: BatteryState?
            var lowShownAt: Int?
            var first = true
            for await state in batteryReader.changes() {
                guard let self, !Task.isCancelled else { return }
                self.battery = state
                self.hasBattery = state != nil
                let alert = BatteryAlerts.alert(previous: first ? nil : previous, current: state, lowShownAt: lowShownAt)
                lowShownAt = BatteryAlerts.lowShown(after: alert, current: state, previous: lowShownAt)
                if let alert { self.shell.notify(Self.notice(for: alert), for: Self.seconds(for: alert)) }
                // Low battery stays in the ears until you plug in (the spec; review fix).
                if case .low(let level) = alert {
                    self.shell.set(Self.lowBatteryActivity(level))
                } else if let state, state.isPluggedIn || BatteryAlerts.lowThreshold(for: state.level) == nil {
                    self.shell.remove(Self.lowBatteryID)
                } else if let state, self.shell.stack.activities.contains(where: { $0.id == Self.lowBatteryID }) {
                    self.shell.set(Self.lowBatteryActivity(state.level))
                }
                previous = state
                first = false
            }
        }
    }

    private func stopBattery() {
        batteryTask?.cancel()
        batteryTask = nil
        battery = nil
        shell.remove(Self.lowBatteryID)
    }

    static let lowBatteryID = "battery.low"

    static func lowBatteryActivity(_ level: Int) -> Activity {
        Activity(id: lowBatteryID, kind: .battery, title: "Low battery", symbol: "battery.25percent", badge: "Low battery \(level)%", warning: "Low battery \(level)%")
    }

    static func notice(for alert: BatteryAlert) -> ShellNotice {
        switch alert {
        case .pluggedIn(let level, let charging):
            ShellNotice(title: charging ? "Charging" : "Plugged in", detail: "\(level)%", symbol: "bolt.fill")
        case .unplugged(let level):
            ShellNotice(title: "On battery", detail: "\(level)%", symbol: batterySymbol(level))
        case .low(let level):
            ShellNotice(title: "Low battery", detail: "\(level)%", symbol: "battery.25percent", isWarning: true)
        }
    }

    static func seconds(for alert: BatteryAlert) -> Double {
        if case .low = alert { return 6 }
        return 2.5
    }

    static func batterySymbol(_ level: Int) -> String {
        switch level {
        case ..<13: "battery.0percent"
        case ..<38: "battery.25percent"
        case ..<63: "battery.50percent"
        case ..<88: "battery.75percent"
        default: "battery.100percent"
        }
    }

    // MARK: Volume and brightness

    private func startKeys() {
        guard !keysOn, let keys else { return }
        keysOn = true
        // The key handler reaches back through a weak box: it runs on the tap's thread.
        let owner = WeakBox(self)
        Task { [weak self] in
            let result = await keys.start { level in
                Task { @MainActor in owner.value?.show(level) }
            }
            guard let self else { return }
            switch result {
            case .started: self.keysProblem = nil
            case .needsAccessibility:
                self.keysProblem = "Needs Accessibility: System Settings → Privacy & Security → Accessibility → Mindora."
                self.keysOn = false
            case .failed(let reason):
                self.keysProblem = reason
                self.keysOn = false
            }
        }
    }

    private func stopKeys() {
        guard keysOn, let keys else { return }
        keysOn = false
        keysProblem = nil
        Task { await keys.stop() }
    }

    private func show(_ level: SystemLevel) {
        guard keysOn else { return }
        shell.notify(Self.notice(for: level), for: 1.5)
    }

    static func notice(for level: SystemLevel) -> ShellNotice {
        let percent = "\(Int((level.value * 100).rounded()))%"
        switch level.kind {
        case .volume:
            let symbol = level.muted || level.value == 0 ? "speaker.slash.fill" : level.value < 0.34 ? "speaker.wave.1.fill" : level.value < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
            return ShellNotice(title: level.muted ? "Muted" : "Volume", detail: percent, symbol: symbol, level: level.muted ? 0 : level.value)
        case .brightness:
            return ShellNotice(title: "Brightness", detail: percent, symbol: level.value < 0.5 ? "sun.min.fill" : "sun.max.fill", level: level.value)
        }
    }
}

/// A weak reference that can cross to another thread; the object is only touched on the main actor.
private final class WeakBox: @unchecked Sendable {
    weak var value: NotchFeatures?
    init(_ value: NotchFeatures) { self.value = value }
}
