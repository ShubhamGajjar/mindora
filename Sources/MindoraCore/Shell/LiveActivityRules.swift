import Foundation

/// What a menu-bar Live Activity shows (N2): the shell's top activity, as plain values the app's
/// ActivityKit layer copies into its own content state.
public struct LiveActivityContent: Sendable, Equatable, Codable {
    public struct Button: Sendable, Equatable, Codable {
        public var id: String
        public var title: String
        public var isPrimary: Bool

        public init(id: String, title: String, isPrimary: Bool) {
            self.id = id
            self.title = title
            self.isPrimary = isPrimary
        }
    }

    public var activityID: String
    public var kind: ActivityKind
    public var title: String
    public var detail: String?
    public var badge: String?
    public var symbol: String
    /// The recording's start, for a timer the system draws itself.
    public var started: Date?
    public var warning: String?
    public var buttons: [Button]
    /// How many other activities wait under this one.
    public var more: Int

    public init(
        activityID: String, kind: ActivityKind, title: String, detail: String? = nil, badge: String? = nil, symbol: String,
        started: Date? = nil, warning: String? = nil, buttons: [Button] = [], more: Int = 0
    ) {
        self.activityID = activityID
        self.kind = kind
        self.title = title
        self.detail = detail
        self.badge = badge
        self.symbol = symbol
        self.started = started
        self.warning = warning
        self.buttons = buttons
        self.more = more
    }
}

/// When to publish a menu-bar Live Activity and what it says (N2). Pure, so it's tested without
/// ActivityKit.
public enum LiveActivityRules {
    /// A caption-only change waits this long before the activity is updated.
    public static let detailInterval: TimeInterval = 10

    /// The switch is on and live activity uses the pill: the Live Activity takes its place.
    public static func shouldPublish(enabled: Bool, placement: NotchPlacement) -> Bool {
        enabled && placement == .pill
    }

    /// The content for the stack's top activity; nil when there's nothing to show. Now playing is
    /// never published: macOS shows its own.
    public static func content(for stack: [Activity]) -> LiveActivityContent? {
        let shown = stack.filter { $0.kind != .nowPlaying }
        guard let top = shown.first else { return nil }
        return LiveActivityContent(
            activityID: top.id, kind: top.kind, title: top.title, detail: top.detail, badge: top.badge, symbol: top.symbol,
            started: top.kind == .recording ? top.started : nil, warning: top.warning,
            buttons: top.actions.filter { $0.id != "never" }.map { LiveActivityContent.Button(id: $0.id, title: $0.title, isPrimary: $0.isPrimary) },
            more: shown.count - 1)
    }

    /// Whether `next` should go out now, after `last` went out at `lastSent`. Anything but the
    /// detail goes at once; the detail alone waits `detailInterval`.
    public static func shouldSend(_ next: LiveActivityContent, after last: LiveActivityContent?, lastSent: Date?, now: Date = Date()) -> Bool {
        guard let last else { return true }
        guard next != last else { return false }
        var withOldDetail = next
        withOldDetail.detail = last.detail
        if withOldDetail != last { return true }
        guard let lastSent else { return true }
        return now.timeIntervalSince(lastSent) >= detailInterval
    }
}
