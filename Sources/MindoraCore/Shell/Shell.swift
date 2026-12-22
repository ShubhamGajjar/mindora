import Foundation

// MARK: - Activities

/// What the notch or pill can show, highest priority first (PLAN.md §9, the Dynamic Island model).
public enum ActivityKind: String, Codable, Sendable, CaseIterable, Comparable {
    case approval, recording, voice, dictation, summarizing, timer, nowPlaying
    /// Low battery (N1): stays until you plug in, under everything else.
    case battery

    var rank: Int { Self.allCases.firstIndex(of: self)! }

    public static func < (lhs: ActivityKind, rhs: ActivityKind) -> Bool { lhs.rank < rhs.rank }
}

/// A button on an activity, such as Record on a call prompt.
public struct ActivityAction: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// The main button is drawn prominent.
    public var isPrimary: Bool

    public init(id: String, title: String, isPrimary: Bool = false) {
        self.id = id
        self.title = title
        self.isPrimary = isPrimary
    }
}

public struct Activity: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: ActivityKind
    public var title: String
    public var detail: String?
    /// Set for activities that show a running time, such as a recording.
    public var started: Date?
    /// An SF Symbols name.
    public var symbol: String
    public var actions: [ActivityAction]
    /// A word for the notch's right ear: the call app ("Teams"), "Needs your OK"…
    public var badge: String?
    /// A problem to show in amber until it's fixed ("Call is silent"), UI5; nil when all is well.
    public var warning: String?

    public init(
        id: String, kind: ActivityKind, title: String, detail: String? = nil, started: Date? = nil, symbol: String, actions: [ActivityAction] = [],
        badge: String? = nil, warning: String? = nil
    ) {
        self.warning = warning
        self.badge = badge
        self.actions = actions
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.started = started
        self.symbol = symbol
    }

    /// "12:31", or "1:02:05" past an hour; nil without a start time.
    public func elapsed(at now: Date) -> String? {
        guard let started else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(started)))
        let (hours, minutes, rest) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// Live activities, ranked: the highest shows when expanded, the top two as wings when collapsed.
public struct ActivityStack: Sendable, Equatable {
    public private(set) var activities: [Activity] = []

    public init() {}

    /// Adds `activity`, or replaces the one with its id.
    public mutating func set(_ activity: Activity) {
        activities.removeAll { $0.id == activity.id }
        activities.append(activity)
        // Stable: equal kinds keep their order of arrival.
        activities = activities.enumerated().sorted { ($0.element.kind, $0.offset) < ($1.element.kind, $1.offset) }.map(\.element)
    }

    public mutating func remove(_ id: String) {
        activities.removeAll { $0.id == id }
    }

    public var top: Activity? { activities.first }
    /// The left and right wings of the collapsed notch.
    public var wings: (left: Activity?, right: Activity?) {
        (activities.first, activities.dropFirst().first)
    }
    public var isEmpty: Bool { activities.isEmpty }
}

// MARK: - Placement

/// Where live activity shows (`shell.notch` in `config.json`).
/// Light or dark for Mindora's windows: following the system, or always one of them.
public enum AppAppearance: String, Codable, Sendable, CaseIterable {
    case system, light, dark
}

/// How the notch is drawn: solid black at the top (hiding the camera) fading into dark Liquid
/// Glass, all black as before, or dark tinted glass all over.
public enum NotchStyle: String, Codable, Sendable, CaseIterable {
    case blackToGlass, black, tinted

    public var displayName: String {
        switch self {
        case .blackToGlass: "Black to glass"
        case .black: "Black"
        case .tinted: "Tinted glass"
        }
    }
}

/// Whether the notch's glass styles and the pill use Liquid Glass (`shell.liquidGlass`): Apple's
/// clear glass, which bends and lights what's behind it, or a plain blur, which costs less. Off in
/// Low Power Mode by default (the user's ask, 2026-12-20).
public enum LiquidGlassMode: String, Codable, Sendable, CaseIterable {
    case on
    /// On, except in Low Power Mode.
    case exceptLowPower
    case off

    public var displayName: String {
        switch self {
        case .on: "On"
        case .exceptLowPower: "Off in Low Power Mode"
        case .off: "Off"
        }
    }

    /// Whether Liquid Glass is drawn now.
    public func isOn(lowPowerMode: Bool) -> Bool {
        switch self {
        case .on: true
        case .exceptLowPower: !lowPowerMode
        case .off: false
        }
    }
}

public enum NotchPlacement: String, Codable, Sendable, CaseIterable {
    /// The notch, or the pill while another notch app runs.
    case auto
    case notch, pill, off
}

/// Which screens the notch or the pill shows on (`shell.notchScreens`, `shell.pillScreens`):
/// every screen, the one you're working on, or one display by name. Saved as "all", "active"
/// or the display's name, so `config.json` stays readable.
public enum ShellScreens: Codable, Sendable, Hashable {
    case all
    case active
    case named(String)

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "all", "": self = .all
        case "active": self = .active
        default: self = .named(raw)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .all: try c.encode("all")
        case .active: try c.encode("active")
        case .named(let name): try c.encode(name)
        }
    }

    /// The indexes in `screens` (display names, in order) to show on. `active` is the index of
    /// the screen you're working on. A display that isn't connected falls back to the active one,
    /// so the notch never vanishes because a monitor was unplugged.
    public func pick(screens: [String], active: Int?) -> [Int] {
        guard !screens.isEmpty else { return [] }
        let current = active.flatMap { screens.indices.contains($0) ? $0 : nil } ?? 0
        switch self {
        case .all: return Array(screens.indices)
        case .active: return [current]
        case .named(let name): return [screens.firstIndex(of: name) ?? current]
        }
    }
}

public enum ShellPlacement {
    /// Notch apps that own the notch area; while one runs, `auto` uses the pill so the two never overlap.
    public static let otherNotchApps = ["theboringteam.boringnotch": "Boring Notch"]

    /// The placement to use, with the reason in plain words.
    public static func resolve(_ setting: NotchPlacement, runningApps: [String]) -> (placement: NotchPlacement, reason: String) {
        switch setting {
        case .auto:
            if let other = runningApps.compactMap({ otherNotchApps[$0] }).first {
                return (.pill, "\(other) is running, so Mindora uses the pill to stay out of its way")
            }
            return (.notch, "no other notch app is running")
        case .notch: return (.notch, "chosen in Settings")
        case .pill: return (.pill, "chosen in Settings")
        case .off: return (.off, "turned off in Settings")
        }
    }
}

// MARK: - Geometry

/// A rectangle in AppKit's coordinates (global, origin at the bottom left), kept free of
/// CoreGraphics so Core stays platform-neutral; the UI converts to and from `CGRect`.
public struct ShellRect: Codable, Sendable, Equatable {
    public var x, y, width, height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= minX && px <= maxX && py >= minY && py <= maxY
    }

    public func widened(by amount: Double) -> ShellRect {
        ShellRect(x: x - amount, y: y, width: width + 2 * amount, height: height)
    }
}

/// Window frames for the notch and pill, from a screen's measurements; a screen's top is `frame.maxY`.
public enum ShellGeometry {
    /// The notch: between the screen's two top areas when it has a camera notch, otherwise a
    /// drawn notch of `drawnWidth`, centred and as tall as the menu bar. `isReal` tells which.
    public static func notch(
        screen: ShellRect, leftAreaWidth: Double?, rightAreaWidth: Double?, topInset: Double, menuBarHeight: Double,
        drawnWidth: Double = 200
    ) -> (rect: ShellRect, isReal: Bool) {
        if let left = leftAreaWidth, let right = rightAreaWidth, topInset > 0, screen.width - left - right > 0 {
            return (ShellRect(x: screen.minX + left, y: screen.maxY - topInset, width: screen.width - left - right, height: topInset), true)
        }
        let height = max(menuBarHeight, 24)
        return (ShellRect(x: screen.midX - drawnWidth / 2, y: screen.maxY - height, width: drawnWidth, height: height), false)
    }

    /// The expanded panel: `width` by `height`, hanging from the top of the screen at the notch.
    public static func expanded(notch: ShellRect, width: Double, height: Double) -> ShellRect {
        ShellRect(x: notch.midX - width / 2, y: notch.maxY - height, width: width, height: height)
    }

    /// The pill: centred just below the menu bar, clear of the notch area.
    public static func pill(screen: ShellRect, menuBarHeight: Double, width: Double, height: Double, gap: Double = 6) -> ShellRect {
        ShellRect(x: screen.midX - width / 2, y: screen.maxY - menuBarHeight - gap - height, width: width, height: height)
    }
}

// MARK: - Permissions

/// The permissions Mindora asks for, each when a feature first needs it (PLAN.md §14).
public enum PermissionKind: String, Codable, Sendable, CaseIterable {
    case microphone, systemAudio, accessibility, inputMonitoring, screenRecording, calendar

    public var title: String {
        switch self {
        case .microphone: "Microphone"
        case .systemAudio: "System audio recording"
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        case .screenRecording: "Screen recording"
        case .calendar: "Calendar"
        }
    }

    /// Why Mindora asks, as the card before the system prompt says it.
    public var reason: String {
        switch self {
        case .microphone: "Meetings and dictation hear you. Audio stays on this Mac."
        case .systemAudio: "To hear the other side of a call (Teams, Zoom, Meet). macOS asks the first time you record a call."
        case .accessibility: "Speaker names from the call window; dictation and autocomplete type for you."
        case .inputMonitoring: "The keys autocomplete and dictation listen for (Tab, `, your dictation key). Accessibility usually covers this; allow it if those keys don't respond."
        case .screenRecording: "To capture slides when someone shares their screen in a call. Only the call window is captured, and the pictures stay on this Mac."
        case .calendar: "To name meeting notes after the calendar event and list who was invited. Nothing leaves this Mac."
        }
    }

    /// The System Settings pane where it's granted.
    public var settingsURL: String {
        let pane = switch self {
        case .microphone: "Privacy_Microphone"
        case .systemAudio: "Privacy_AudioCapture"
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .screenRecording: "Privacy_ScreenCapture"
        case .calendar: "Privacy_Calendars"
        }
        return "x-apple.systempreferences:com.apple.preference.security?\(pane)"
    }
}

public enum PermissionState: String, Codable, Sendable {
    case granted, denied, notDetermined
    /// macOS offers no way to ask (system audio before the first recording).
    case unknown
}
