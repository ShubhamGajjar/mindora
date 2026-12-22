import AppKit
import MindoraCore
import MindoraUI
import Sparkle

/// The updater (U1): Sparkle 2 behind MindoraUI's `UpdaterControl`. One feed with channels:
/// stable releases have none, betas and release candidates `beta`, alphas `alpha`. "Get beta
/// versions" (Settings › General › Updates) picks which channels are accepted. A relaunch to
/// install waits while a meeting records.
@MainActor
final class SparkleUpdater: NSObject, UpdaterControl {
    private var controller: SPUStandardUpdaterController!
    private let installed: MindoraVersion.Channel
    /// Whether a meeting is recording now: an install's relaunch waits for it to end.
    private let isRecording: @MainActor () -> Bool
    private var waitingRelaunch: Task<Void, Never>?
    private var observations: [NSKeyValueObservation] = []
    let isConfigured: Bool
    private(set) var waitingUpdate: String? {
        didSet { onChange?() }
    }
    var onChange: (@MainActor () -> Void)?

    init(installed: MindoraVersion.Channel, isRecording: @escaping @MainActor () -> Bool, bundle: Bundle = .main) {
        self.installed = installed
        self.isRecording = isRecording
        // Started only with a feed and a signing key in the build: without them Sparkle would refuse
        // every update, or complain at launch.
        let feed = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? "").trimmingCharacters(in: .whitespaces)
        let key = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "").trimmingCharacters(in: .whitespaces)
        isConfigured = URL(string: feed)?.scheme == "https" && !key.isEmpty
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        if isConfigured { controller.startUpdater() }
        // A check starting or ending, and when it last looked: Settings and the menus follow at once
        // (review fix: after one check the button stayed disabled).
        let changed: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.onChange?() }
        }
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { _, _ in changed() },
            updater.observe(\.lastUpdateCheckDate, options: [.new]) { _, _ in changed() },
        ]
    }

    private var updater: SPUUpdater { controller.updater }

    var automaticallyChecks: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyInstalls: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    var canCheck: Bool { isConfigured && updater.canCheckForUpdates }
    var lastChecked: Date? { updater.lastUpdateCheckDate }

    func checkForUpdates() {
        guard isConfigured else { return }
        // An agent app: bring Mindora forward so Sparkle's window isn't behind the app in front.
        NSApplication.shared.activate()
        waitingUpdate = nil
        controller.checkForUpdates(nil)
    }
}

extension SparkleUpdater: SPUUpdaterDelegate {
    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        MainActor.assumeIsolated {
            UpdateChannels.allowed(
                installed: installed, includeBeta: UpdatesModel.includeBeta(defaults: .standard, installed: installed))
        }
    }

    /// Never relaunch into an update while a meeting records: it waits until the recording ends.
    nonisolated func updater(
        _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        let relaunch = UncheckedSendable(installHandler)
        return MainActor.assumeIsolated {
            guard isRecording() else { return false }
            waitingRelaunch?.cancel()
            waitingRelaunch = Task { @MainActor [weak self] in
                while let self, self.isRecording(), !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                }
                guard !Task.isCancelled else { return }
                relaunch.value()
            }
            return true
        }
    }
}

extension SparkleUpdater: SPUStandardUserDriverDelegate {
    /// Mindora lives in the menu bar: a scheduled check's update is offered there ("Update to
    /// 1.6.0…") rather than as a window behind, or over, whatever you're doing (review fix).
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Sparkle shows it itself only when Mindora is already in front; otherwise the menu offers it.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = update.displayVersionString
        MainActor.assumeIsolated {
            if !handleShowingUpdate { waitingUpdate = version }
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { waitingUpdate = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { waitingUpdate = nil }
    }
}

/// Carries Sparkle's install block into the task that runs it on the main actor.
nonisolated private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
