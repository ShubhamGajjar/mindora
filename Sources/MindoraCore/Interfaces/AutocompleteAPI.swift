import Foundation
import Synchronization

/// Autocomplete's platform parts, for the local API (S2, M3.2).
public struct AutocompleteParts: Sendable {
    public var reader: any TextContextReading
    public var probe: any CaretProbing
    public var overlay: any GhostOverlaying
    public var tabs: any TabCaptureTesting
    /// A new listen-only key tap; nil to poll only.
    public var keystrokes: (@Sendable () -> any KeystrokeMonitoring)?
    public var apps: any RunningAppsListing
    public var accessibilityTrusted: @Sendable () -> Bool

    public init(
        reader: any TextContextReading, probe: any CaretProbing, overlay: any GhostOverlaying, tabs: any TabCaptureTesting,
        keystrokes: (@Sendable () -> any KeystrokeMonitoring)?, apps: any RunningAppsListing,
        accessibilityTrusted: @escaping @Sendable () -> Bool
    ) {
        self.reader = reader
        self.probe = probe
        self.overlay = overlay
        self.tabs = tabs
        self.keystrokes = keystrokes
        self.apps = apps
        self.accessibilityTrusted = accessibilityTrusted
    }
}

/// `autocomplete.status`: the settings in effect, the frontmost app's verdict, and conflicting tools.
public struct AutocompleteStatus: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var accessibility: Bool
    public var frontmost: String?
    /// "allow", or why not.
    public var frontmostPolicy: String
    public var adapter: String
    public var conflicts: [AutocompleteConflict]
    public var before: Int
    public var after: Int
    public var rules: Int
}

/// `autocomplete.watch`: what the context watcher did for a few seconds, without any text.
public struct ContextWatchReport: Codable, Sendable, Equatable {
    public var seconds: Double
    /// Readings taken.
    public var reads: Int
    /// Readings that differed from the one before.
    public var changes: Int
    /// The listen-only key tap ran (otherwise it only polled).
    public var keyTap: Bool
    /// Keystrokes and clicks seen, by kind.
    public var keystrokes: [String: Int]
    public var readMillisecondsMedian: Double?
    public var readMillisecondsMax: Double?
    /// The last readings that changed (up to 20).
    public var contexts: [TextContext.Summary]
}

struct AutocompleteProbeParams: Decodable, Sendable {
    /// Probe this app's own focused element, frontmost or not, and nothing of any other app.
    var bundleID: String?
}

struct AutocompleteOverlayParams: Decodable, Sendable {
    var text: String?
    var seconds: Double?
    var bundleID: String?
}

struct AutocompleteTabTestParams: Decodable, Sendable {
    var seconds: Double?
    var press: Bool?
    var bundleID: String?
}

struct AutocompleteWatchParams: Decodable, Sendable {
    var seconds: Double?
    var bundleID: String?
}

extension JSONRPCRouter {
    /// The longest ghost text `autocomplete.overlay` shows.
    static let overlayTextLimit = 120

    /// Registers `autocomplete.status`, `autocomplete.probe`, `autocomplete.overlay`,
    /// `autocomplete.tabtest` and `autocomplete.watch` (S2, M3.2). None returns a field's text.
    public func installAutocompleteAPI(_ parts: AutocompleteParts, config: ConfigStore) {
        let tabTestRunning = Mutex(false)

        register("autocomplete.status") { () async -> AutocompleteStatus in
            let settings = await config.config.autocomplete
            let policy = AutocompletePolicy(rules: settings.apps)
            let frontmost = await parts.probe.frontmostBundleID()
            return AutocompleteStatus(
                enabled: settings.enabled, accessibility: parts.accessibilityTrusted(), frontmost: frontmost,
                frontmostPolicy: policy.denial(bundleID: frontmost, secure: false)?.rawValue ?? "allow",
                adapter: policy.adapter(for: frontmost).id, conflicts: ConflictDetector.detect(await parts.apps.running()),
                before: settings.before, after: settings.after, rules: settings.apps.count)
        }

        // With "bundleID", that app's own focused element (it needn't be frontmost) and no other app's.
        register("autocomplete.probe", params: AutocompleteProbeParams.self) { params async -> CaretProbeReport in
            await parts.probe.probe(ContextReadRequest(await config.config.autocomplete, app: params.bundleID))
        }

        // Grey text at the caret for a few seconds, to check the caret rectangle by eye.
        register("autocomplete.overlay", params: AutocompleteOverlayParams.self) { params async throws -> OverlayReport in
            guard let text = params.text?.trimmingCharacters(in: .newlines), !text.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw JSONRPCError.invalidParams("autocomplete.overlay needs \"text\".")
            }
            guard text.count <= Self.overlayTextLimit else {
                throw JSONRPCError.invalidParams("autocomplete.overlay shows at most \(Self.overlayTextLimit) characters.")
            }
            let seconds = min(max(params.seconds ?? 3, 0.5), 15)
            let report = await parts.probe.probe(
                ContextReadRequest(await config.config.autocomplete, includeHints: false, app: params.bundleID))
            var result = OverlayReport(
                shown: false, bundleID: report.bundleID, caretMethod: report.caretMethod, trust: report.trust, fontSize: report.font?.size,
                seconds: seconds)
            guard !report.secure else {
                result.reason = "secure field"
                return result
            }
            if let caret = report.caret {
                result.anchor = caret
            } else if let field = report.elementFrame, field.width > 0 {
                // A mirror: just under the field's left edge.
                let height = report.font?.size.map { $0 * 1.25 } ?? 18
                result.anchor = ScreenRect(x: field.minX, y: field.maxY + 2, width: 0, height: height)
            }
            guard let anchor = result.anchor else {
                result.reason = report.accessibilityTrusted ? "no caret or field frame" : "Accessibility isn't granted"
                return result
            }
            await parts.overlay.show(text, at: anchor, font: report.font, seconds: seconds)
            result.shown = true
            return result
        }

        // Arms a consuming Tab tap for a few seconds. With "press", Mindora presses the keys itself,
        // and only into the app named by "bundleID" while it's frontmost.
        register("autocomplete.tabtest", params: AutocompleteTabTestParams.self) { params async throws -> TabTestReport in
            let seconds = min(max(params.seconds ?? 10, 1), 30)
            let press = params.press ?? false
            let frontmost = await parts.probe.frontmostBundleID()
            if press {
                guard let wanted = params.bundleID, wanted == frontmost else {
                    throw JSONRPCError.invalidParams(
                        "autocomplete.tabtest presses keys only into the app named by \"bundleID\", while it's frontmost (now: \(frontmost ?? "none")).")
                }
            }
            guard tabTestRunning.withLock({ running in
                defer { running = true }
                return !running
            }) else { throw JSONRPCError.invalidParams("A Tab test is already running.") }
            defer { tabTestRunning.withLock { $0 = false } }
            var report = await parts.tabs.run(seconds: seconds, press: press)
            report.bundleID = report.bundleID ?? frontmost
            return report
        }

        // Runs the context watcher for a few seconds and reports what it saw, as lengths.
        register("autocomplete.watch", params: AutocompleteWatchParams.self) { params async -> ContextWatchReport in
            let seconds = min(max(params.seconds ?? 5, 1), 30)
            let timed = TimedReader(parts.reader)
            let watcher = ContextWatcher(
                reader: timed, keystrokes: parts.keystrokes, request: ContextReadRequest(await config.config.autocomplete, app: params.bundleID))
            let updates = await watcher.start()
            let collector = Task {
                var keystrokes: [String: Int] = [:]
                var contexts: [TextContext.Summary] = []
                var changes = 0
                for await update in updates {
                    switch update {
                    case .typing(let kind): keystrokes[kind.rawValue, default: 0] += 1
                    case .characters: break  // Never reported: it's what was typed.
                    case .context(let context):
                        changes += 1
                        contexts.append(context.summary)
                        if contexts.count > 20 { contexts.removeFirst() }
                    }
                }
                return (keystrokes, contexts, changes)
            }
            try? await Task.sleep(for: .seconds(seconds))
            let reads = await watcher.reads
            let keyTap = await watcher.keyTapRunning
            await watcher.stop()
            let (keystrokes, contexts, changes) = await collector.value
            let times = timed.milliseconds.sorted()
            return ContextWatchReport(
                seconds: seconds, reads: reads, changes: changes, keyTap: keyTap, keystrokes: keystrokes,
                readMillisecondsMedian: times.isEmpty ? nil : (times[times.count / 2] * 10).rounded() / 10,
                readMillisecondsMax: times.last.map { ($0 * 10).rounded() / 10 }, contexts: contexts)
        }
    }
}

/// A reader that notes how long each reading took.
private final class TimedReader: TextContextReading {
    private let reader: any TextContextReading
    private let times = Mutex<[Double]>([])

    init(_ reader: any TextContextReading) { self.reader = reader }

    var milliseconds: [Double] { times.withLock { $0 } }

    func read(_ request: ContextReadRequest) async -> TextContext {
        let start = ProcessInfo.processInfo.systemUptime
        let context = await reader.read(request)
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        times.withLock { $0.append(elapsed) }
        return context
    }
}
