import AppKit
import Foundation
import IOKit.ps
import MindoraCore
import Observation
import SwiftUI

/// How much Mindora may move, for the whole app at once (D1, B1). Mindora runs all day, mostly on
/// battery, so motion follows the power it costs:
///
/// - **full**: on power, normal temperature. Springs, morphs, the mark at up to 30 fps.
/// - **balanced**: on battery. Eases of the same length instead of springs, 15 fps.
/// - **efficient**: Low Power Mode, a hot Mac, or a battery under 20%. Short 120 ms eases (a jump
///   reads as broken), still marks; nothing loops.
/// - **reduced**: Reduce Motion. Cross-fades only: nothing travels, scales, bounces or loops.
///
/// Views name a motion (`snap`, `glide`, `jello`, `morph`, `fade`, `crossFade`) and never a
/// duration, so a change of power source changes every animation together. Design B's rhythm
/// (BMotion): three durations (`Beat`) and three springs (`Springs`), nothing else.
nonisolated public enum MotionTier: String, Sendable, CaseIterable, Hashable {
    case full, balanced, efficient, reduced

    /// What macOS reports, as the tier is chosen from it.
    public struct Inputs: Equatable, Sendable {
        public var reduceMotion = false
        public var lowPowerMode = false
        /// `ProcessInfo.ThermalState` is `.serious` or `.critical`.
        public var hot = false
        public var onBattery = false
        /// The internal battery's charge, 0–100, when there is one.
        public var batteryPercent: Int?

        /// Power is short: Low Power Mode, a hot Mac, or a battery under 20%. Reduce Motion
        /// doesn't count: it's about motion, not power (D5: Hey Mindora pauses on this).
        public var savingPower: Bool {
            lowPowerMode || hot || (onBattery && (batteryPercent ?? 100) < MotionTier.lowBatteryPercent)
        }

        /// These inputs as Mindora should treat them under a power mode (Home › Power): High counts
        /// as plugged in and out of Low Power Mode, Low as Low Power Mode. The battery's charge stays.
        public func applying(_ mode: PowerMode) -> Inputs {
            var out = self
            out.lowPowerMode = mode.lowPowerMode(lowPowerMode)
            out.onBattery = mode.onBattery(onBattery)
            return out
        }

        public init(reduceMotion: Bool = false, lowPowerMode: Bool = false, hot: Bool = false, onBattery: Bool = false, batteryPercent: Int? = nil) {
            self.reduceMotion = reduceMotion
            self.lowPowerMode = lowPowerMode
            self.hot = hot
            self.onBattery = onBattery
            self.batteryPercent = batteryPercent
        }
    }

    /// Under this charge, on battery, Mindora saves power as in Low Power Mode.
    public static let lowBatteryPercent = 20

    public static func choose(_ inputs: Inputs) -> MotionTier {
        if inputs.reduceMotion { return .reduced }
        if inputs.lowPowerMode || inputs.hot { return .efficient }
        guard inputs.onBattery else { return .full }
        if let percent = inputs.batteryPercent, percent < lowBatteryPercent { return .efficient }
        return .balanced
    }

    /// Switches, segment thumbs, chips, selection, the recording dot (B: snap, 0.25 s / 0.90).
    public var snap: Animation? {
        switch self {
        case .full: Springs.snap
        case .balanced: .easeOut(duration: 0.15)
        case .efficient: .easeOut(duration: Beat.micro)
        case .reduced: nil
        }
    }

    /// Panels, the inspector, pages, an ear widening, the mark's handoff (B: glide, 0.36 s / 0.85).
    public var glide: Animation? {
        switch self {
        case .full: Springs.glide
        case .balanced: .easeOut(duration: Beat.panel)
        case .efficient: .easeOut(duration: Beat.micro)
        case .reduced: nil
        }
    }

    /// Only under the pointer: a tab's bubble, something dragged (B: jello, 0.40 s / 0.52). Off
    /// power it settles without the wobble.
    public var jello: Animation? {
        switch self {
        case .full: Springs.jello
        case .balanced: .easeOut(duration: Beat.panel)
        case .efficient: .easeOut(duration: Beat.micro)
        case .reduced: nil
        }
    }

    /// The notch and pill's shape: glide over 400 ms on power, a 240 ms ease on battery, a 120 ms
    /// ease when saving power (still a visible open and close), instant with Reduce Motion.
    public var morph: Animation? {
        switch self {
        case .full: Springs.glide
        case .balanced: .easeOut(duration: Beat.panel)
        case .efficient: .easeOut(duration: Beat.micro)
        case .reduced: nil
        }
    }

    /// Content appearing or changing in place: a section, a new row, a hover (120 ms). Instant when
    /// saving power and with Reduce Motion.
    public var fade: Animation? {
        switch self {
        case .full, .balanced: .easeOut(duration: Beat.micro)
        case .efficient, .reduced: nil
        }
    }

    /// A dissolve that stays under Reduce Motion, where B swaps movement for cross-fades: content
    /// inside a morphing shape, the mark changing places.
    public var crossFade: Animation {
        .easeOut(duration: Beat.micro)
    }

    /// Something that changes place on screen: scrolling to a line, a row leaving a list. Nothing
    /// travels when saving power or with Reduce Motion: it jumps.
    public var travel: Animation? {
        isStill ? nil : glide
    }

    /// A panel arriving: it slides in when there's motion to spare, and only fades otherwise.
    public func arrival(from edge: Edge) -> AnyTransition {
        isStill ? .opacity : .move(edge: edge)
    }

    /// Something settling after a moment: a highlight fading.
    public var settle: Animation? {
        switch self {
        case .full, .balanced: .easeInOut(duration: Beat.spatial)
        case .efficient, .reduced: nil
        }
    }

    /// New content in a morphing shape: in after the shape has started moving.
    public var morphContentIn: Animation {
        switch self {
        case .full: .easeOut(duration: Beat.micro).delay(Beat.micro)
        case .balanced: .easeOut(duration: Beat.micro)
        case .efficient, .reduced: .linear(duration: Beat.micro)
        }
    }

    /// A Mindora pill appearing (the suggestion, the selection toolbar, the pill): on power it
    /// materializes, blur and scale together over 120 ms; otherwise it fades in 120 ms.
    public var materialize: AnyTransition {
        self == .full ? .modifier(active: Materialized(on: true), identity: Materialized(on: false)) : .opacity
    }

    /// The most often a live drawing (the mark, a meter) may redraw; nil means it stays still.
    /// Marks of 24 pt or less never need more than 15 fps.
    public func frameInterval(side: CGFloat = .infinity) -> Double? {
        switch self {
        case .full: side <= 24 ? 1.0 / 15 : 1.0 / 30
        case .balanced: 1.0 / 15
        case .efficient, .reduced: nil
        }
    }

    /// Nothing may loop or move on its own: saving power, or Reduce Motion.
    public var isStill: Bool { self == .efficient || self == .reduced }
}

/// B's three durations (BMotion): every timed motion is one of them.
nonisolated public enum Beat {
    /// Chips, hovers, a pill appearing, a cross-fade.
    public static let micro = 0.12
    /// Panels and tabs, an ear widening, the recording dot budding.
    public static let panel = 0.24
    /// Spatial: the notch morph, the mark's handoff.
    public static let spatial = 0.4
}

/// B's three springs (BMotion), drawn on the canvas as exact curves.
nonisolated public enum Springs {
    /// Switches, chips, selection, the recording dot: no overshoot.
    public static let snap = Animation.spring(response: 0.25, dampingFraction: 0.9)
    /// Panels, the notch morph, the mark's handoff.
    public static let glide = Animation.spring(response: 0.36, dampingFraction: 0.85)
    /// Only under your finger: tab bubbles, dragging.
    public static let jello = Animation.spring(response: 0.4, dampingFraction: 0.52)
}

/// A pill materializing: blurred and slightly small, then sharp at full size.
struct Materialized: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        content
            .blur(radius: on ? 6 : 0)
            .scaleEffect(on ? 0.92 : 1)
            .opacity(on ? 0 : 1)
    }
}

extension EnvironmentValues {
    /// The app's motion tier; set at the root of every window and panel by `.motionTier()`.
    @Entry public var motionTier: MotionTier = .full
}

extension View {
    /// Gives this view tree the app's current motion tier, kept up to date as power changes.
    public func motionTier() -> some View {
        modifier(MotionTierRoot())
    }
}

private struct MotionTierRoot: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.motionTier, MotionTierModel.shared.tier)
    }
}

/// Watches what macOS reports and publishes the tier. Event-driven only: power state, thermal
/// state, the power source and the accessibility display options each post a notification, so
/// nothing polls.
@MainActor @Observable
public final class MotionTierModel {
    public static let shared = MotionTierModel()

    public private(set) var tier: MotionTier
    /// What macOS reports, as it is: Home shows these.
    public private(set) var inputs: MotionTier.Inputs
    /// Home › Power's mode (`power.mode`), set by the app from its settings.
    public private(set) var mode: PowerMode = .automatic
    /// The inputs as Mindora treats them under `mode`: the tier is chosen from these.
    public var effective: MotionTier.Inputs { inputs.applying(mode) }

    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var powerSource: CFRunLoopSource?

    private init() {
        let inputs = Self.read()
        self.inputs = inputs
        tier = MotionTier.choose(inputs.applying(PowerPlan.mode))
        mode = PowerPlan.mode
        start()
    }

    /// The tier power alone would give, Reduce Motion aside: for work whose cost is power, such as
    /// how often the engine is checked (B1 review: Reduce Motion says nothing about the battery).
    public var powerTier: MotionTier {
        var power = effective
        power.reduceMotion = false
        return MotionTier.choose(power)
    }

    /// Reads everything again and publishes a change, if there is one.
    public func refresh() {
        let now = Self.read()
        guard now != inputs else { return }
        inputs = now
        retier()
    }

    /// Follows a new power mode (Home › Power): everything that reads power applies it from now.
    public func setMode(_ new: PowerMode) {
        PowerPlan.mode = new
        guard new != mode else { return }
        mode = new
        retier()
    }

    private func retier() {
        let next = MotionTier.choose(effective)
        if next != tier { tier = next }
    }

    private func start() {
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MotionTierModel.shared.refresh() }
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { MotionTierModel.shared.refresh() }
        })
        // Plugging in, unplugging and the charge changing.
        if let source = IOPSNotificationCreateRunLoopSource({ _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { MotionTierModel.shared.refresh() } }
        }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSource = source
        }
    }

    static func read() -> MotionTier.Inputs {
        var inputs = readRealPower()
        inputs.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        return inputs
    }

    /// Power alone as Mindora treats it, from any thread: what macOS says under Home › Power's
    /// mode. Work whose cost is power (autocomplete, Hey Mindora) reads this.
    nonisolated public static func readPower() -> MotionTier.Inputs {
        readRealPower().applying(PowerPlan.mode)
    }

    /// Power alone, as macOS reports it, from any thread: Low Power Mode, heat and the battery (D5).
    nonisolated public static func readRealPower() -> MotionTier.Inputs {
        let process = ProcessInfo.processInfo
        let thermal = process.thermalState
        var inputs = MotionTier.Inputs(
            lowPowerMode: process.isLowPowerModeEnabled,
            hot: thermal == .serious || thermal == .critical)
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
            inputs.onBattery = type == kIOPSBatteryPowerValue
            let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
            for source in sources {
                guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                    description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                    let current = description[kIOPSCurrentCapacityKey] as? Int,
                    let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0
                else { continue }
                inputs.batteryPercent = current * 100 / maximum
            }
        }
        return inputs
    }
}
