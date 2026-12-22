import ActivityKit
import AppKit
import Foundation
import MindoraCore
import MindoraUI
import Observation

/// Publishes the shell's top activity as a menu-bar Live Activity while `shell.liveActivities` is
/// on and live activity uses the pill (N2). The pill stays hidden only while a Live Activity is
/// actually up; if macOS has Live Activities off for Mindora, refuses a request, or the item is
/// dismissed, the pill shows instead.
@available(macOS 27.3, *)
@MainActor
final class LiveActivityPublisher {
    private enum Command: Sendable {
        case update(id: String, state: MindoraActivityAttributes.ContentState, stale: Date)
        case end(id: String)
    }

    private let shell: ShellModel
    private let notch: NotchController
    private let features: NotchFeatures
    /// The Live Activity up now: its ID and what it was last sent.
    private var activityID: String?
    private var sent: LiveActivityContent?
    private var sentAt: Date?
    /// The shell activity a request failed for, or whose item was dismissed: not tried again until
    /// the top activity changes (review fix: a refusal retried on every caption line).
    private var declined: String?
    private var pending: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var authorization: Task<Void, Never>?
    private var terminating: (any NSObjectProtocol)?
    private let info = ActivityAuthorizationInfo()
    /// Updates and ends go out one at a time, in order (review fix: two quick changes could land
    /// the older one last).
    private let commands: AsyncStream<Command>.Continuation
    private let sender: Task<Void, Never>
    /// Kept for the app's lifetime.
    static var current: LiveActivityPublisher?

    /// A sent state counts as current this long; a heartbeat renews it, so after a crash the
    /// card says Mindora isn't running.
    static let staleAfter: TimeInterval = 90
    static let heartbeatEvery: TimeInterval = 45

    init(shell: ShellModel, notch: NotchController, features: NotchFeatures) {
        self.shell = shell
        self.notch = notch
        self.features = features
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        sender = Task {
            for await command in stream {
                switch command {
                case .update(let id, let state, let stale): await Self.update(id: id, state: state, stale: stale)
                case .end(let id): await Self.end(id: id)
                }
            }
        }
    }

    func start() {
        guard watching == nil else { return }
        // A button on the card goes where the notch's buttons go, but only one the card shows now
        // (review fix: the intent took any activity and button).
        ActivityButtons.handler = { [weak self] activity, button in
            guard let self, let sent = self.sent, sent.activityID == activity, sent.buttons.contains(where: { $0.id == button }) else { return }
            self.shell.onAction?(activity, button)
        }
        // Only those already there now (from an earlier launch), so a new one is left alone.
        for id in ActivityKit.Activity<MindoraActivityAttributes>.activities.map(\.id) { commands.yield(.end(id: id)) }
        // Quitting ends it, so no timer keeps counting for a recording that stopped (review fix).
        terminating = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LiveActivityPublisher.current?.endNow() }
        }
        sync()
        watching = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.shell.stack
                        _ = self.shell.placement
                        _ = self.shell.features
                        _ = self.shell.notice
                    } onChange: {
                        continuation.resume()
                    }
                }
                self.sync()
            }
        }
        let updates = info.activityEnablementUpdates
        authorization = Task { [weak self] in
            for await _ in updates {
                self?.declined = nil
                self?.sync()
            }
        }
    }

    private func sync() {
        let wanted = LiveActivityRules.shouldPublish(enabled: shell.isOn(.liveActivities), placement: shell.placement)
        guard wanted, info.areActivitiesEnabled else {
            features.liveActivitiesProblem = wanted ? "Turned off for Mindora in System Settings → Notifications; the pill shows instead" : nil
            declined = nil
            end()
            return
        }
        // Dismissed from the menu bar, or ended by macOS: the pill takes over for this activity.
        if let activityID, !Self.isActive(activityID) {
            declined = sent?.activityID
            self.activityID = nil
            sent = nil
            sentAt = nil
        }
        guard let content = LiveActivityRules.content(for: shell.stack.activities) else {
            end()
            return
        }
        if content.activityID != declined { declined = nil }
        if declined != nil {
            end()
            return
        }
        if activityID == nil {
            request(content)
        } else if LiveActivityRules.shouldSend(content, after: sent, lastSent: sentAt) {
            send(content)
        } else if pending == nil, let sentAt {
            // Only the caption changed: send it once the wait is up.
            let wait = max(0.5, LiveActivityRules.detailInterval - Date().timeIntervalSince(sentAt))
            pending = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, let self else { return }
                self.pending = nil
                self.sync()
            }
        }
        // The pill hides only while the item is up, and comes back for a notice (a volume level,
        // a captured slide), which the Live Activity doesn't carry (review fixes).
        notch.pillReplaced = activityID != nil && shell.notice == nil
    }

    private func request(_ content: LiveActivityContent) {
        do {
            let activity = try ActivityKit.Activity.request(
                attributes: MindoraActivityAttributes(),
                content: ActivityContent(state: Self.state(content), staleDate: Date().addingTimeInterval(Self.staleAfter)), pushType: nil)
            activityID = activity.id
            sent = content
            sentAt = Date()
            features.liveActivitiesProblem = nil
            startHeartbeat()
        } catch {
            // Not again for this activity: the pill shows it (review fix).
            declined = content.activityID
            features.liveActivitiesProblem = "macOS didn't show the Live Activity (\(error.localizedDescription)); the pill shows instead"
        }
    }

    private func send(_ content: LiveActivityContent) {
        guard let activityID else { return }
        pending?.cancel()
        pending = nil
        sent = content
        sentAt = Date()
        commands.yield(.update(id: activityID, state: Self.state(content), stale: Date().addingTimeInterval(Self.staleAfter)))
    }

    private func end() {
        pending?.cancel()
        pending = nil
        heartbeat?.cancel()
        heartbeat = nil
        notch.pillReplaced = false
        guard let activityID else { return }
        self.activityID = nil
        sent = nil
        sentAt = nil
        commands.yield(.end(id: activityID))
    }

    /// Renews the stale date while the item is up, and notices it being dismissed.
    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.heartbeatEvery))
                guard !Task.isCancelled, let self, let sent = self.sent else { return }
                if let id = self.activityID, !Self.isActive(id) {
                    self.sync()
                    return
                }
                self.send(sent)
            }
        }
    }

    /// At quit: end the item before the process goes, waiting at most a second.
    private func endNow() {
        guard let activityID else { return }
        self.activityID = nil
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await Self.end(id: activityID)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }

    // ActivityKit's `Activity` isn't Sendable: these find it by ID where they run, so nothing
    // crosses from the main actor.

    private static func isActive(_ id: String) -> Bool {
        ActivityKit.Activity<MindoraActivityAttributes>.activities.contains { $0.id == id && $0.activityState == .active }
    }

    @concurrent
    private static func update(id: String, state: MindoraActivityAttributes.ContentState, stale: Date) async {
        guard let activity = ActivityKit.Activity<MindoraActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.update(ActivityContent(state: state, staleDate: stale))
    }

    @concurrent
    private static func end(id: String) async {
        guard let activity = ActivityKit.Activity<MindoraActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    static func state(_ content: LiveActivityContent) -> MindoraActivityAttributes.ContentState {
        MindoraActivityAttributes.ContentState(
            activityID: content.activityID, kind: content.kind.rawValue, title: content.title, detail: content.detail, badge: content.badge,
            symbol: content.symbol, started: content.started, warning: content.warning,
            buttons: content.buttons.map { .init(id: $0.id, title: $0.title, isPrimary: $0.isPrimary) }, more: content.more)
    }
}
