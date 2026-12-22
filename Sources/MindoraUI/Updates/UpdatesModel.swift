import Foundation
import MindoraCore
import Observation

/// What the app's updater can do (U1). The app target implements it with Sparkle; MindoraUI only
/// shows and changes it, so it never links Sparkle itself.
@MainActor
public protocol UpdaterControl: AnyObject {
    /// False when the build has no feed URL or signing key: the updater never started.
    var isConfigured: Bool { get }
    var automaticallyChecks: Bool { get set }
    var automaticallyInstalls: Bool { get set }
    /// False while a check or an install is already under way.
    var canCheck: Bool { get }
    var lastChecked: Date? { get }
    /// An update found by a scheduled check that hasn't been shown yet ("1.6.0"): the menu bar
    /// offers it rather than a window popping up over your work.
    var waitingUpdate: String? { get }
    /// Called whenever any of the above changes (a check ending, an update found).
    var onChange: (@MainActor () -> Void)? { get set }
    /// Checks now and shows the result: an update to install, or that this is the newest.
    func checkForUpdates()
}

/// Settings › General › Updates and the menus' Check for Updates… (U1).
@MainActor
@Observable
public final class UpdatesModel {
    /// UserDefaults key of the update channel (true: Beta). The app's updater reads it for its channels.
    public nonisolated static let includeBetaKey = "updates.includeBeta"

    public let installed: MindoraVersion?
    public private(set) var isConfigured = false
    public private(set) var automaticallyChecks = true
    public private(set) var automaticallyInstalls = true
    public private(set) var canCheck = false
    public private(set) var lastChecked: Date?
    public private(set) var waitingUpdate: String?
    public private(set) var includeBeta: Bool

    @ObservationIgnored private weak var control: (any UpdaterControl)?
    @ObservationIgnored private let defaults: UserDefaults

    public init(control: (any UpdaterControl)?, installed: MindoraVersion?, defaults: UserDefaults = .standard) {
        self.control = control
        self.installed = installed
        self.defaults = defaults
        includeBeta = Self.includeBeta(defaults: defaults, installed: installed?.channel ?? .stable)
        // Kept from the first launch on: a beta tester who never touched the switch stays on betas
        // after a stable update installs (review fix: the default was worked out again each launch).
        if defaults.object(forKey: Self.includeBetaKey) == nil { defaults.set(includeBeta, forKey: Self.includeBetaKey) }
        control?.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    /// The update channel is Beta: your choice, or on for a pre-release build and off for stable.
    public nonisolated static func includeBeta(defaults: UserDefaults, installed: MindoraVersion.Channel) -> Bool {
        defaults.object(forKey: includeBetaKey) as? Bool ?? UpdateChannels.includesBetaByDefault(installed: installed)
    }

    /// Reads the updater again (Settings appearing, after a check).
    public func refresh() {
        guard let control else { return }
        isConfigured = control.isConfigured
        automaticallyChecks = control.automaticallyChecks
        automaticallyInstalls = control.automaticallyInstalls
        canCheck = control.isConfigured && control.canCheck
        lastChecked = control.lastChecked
        waitingUpdate = control.waitingUpdate
    }

    public func setAutomaticallyChecks(_ on: Bool) {
        control?.automaticallyChecks = on
        refresh()
    }

    public func setAutomaticallyInstalls(_ on: Bool) {
        control?.automaticallyInstalls = on
        refresh()
    }

    public func setIncludeBeta(_ on: Bool) {
        includeBeta = on
        defaults.set(on, forKey: Self.includeBetaKey)
    }

    public func checkForUpdates() {
        guard let control, control.isConfigured else { return }
        control.checkForUpdates()
        refresh()
    }

    /// The line under the switches: what this build is, and when it last looked.
    public var statusLine: String {
        guard isConfigured else { return "Updates aren't set up in this build." }
        if let waitingUpdate { return "Mindora \(waitingUpdate) is ready to install." }
        let version = installed.map { "You have \($0.displayName)." } ?? ""
        guard let lastChecked else { return "\(version) Not checked yet." }
        return "\(version) Last checked \(lastChecked.formatted(.relative(presentation: .named)))."
    }

    /// What turning beta off means on a pre-release build.
    public var betaFootnote: String {
        if includeBeta { return "New features first, in betas and release candidates; they can have rough edges." }
        if let installed, installed.channel != .stable {
            return "Only stable releases from now on: the next one newer than this beta."
        }
        return "Only tested releases."
    }
}
