import Foundation

// Autocomplete's OS-facing parts (S2, M3.2). On macOS: Accessibility for the focused field and its
// caret, a listen-only key tap, and, for the S2 spike only, a ghost-text panel and a consuming Tab tap.
// Nothing here hands out what you typed: the platform reads text only into a `TextContext`, which
// stays in the app, and every report meant for logs or the local API carries lengths, never text.

/// Reads the focused text field: bounded text around the caret, the caret's rectangle and hints
/// about who you're writing to. On macOS: Accessibility, on a queue of its own.
public protocol TextContextReading: Sendable {
    /// The focused field now. Never reads a secure field, and reads no text where `request.policy`
    /// denies the app; the result says why in `denied`.
    func read(_ request: ContextReadRequest) async -> TextContext
}

/// Text on screen in a region, read locally with OCR: R5b's fallback for the conversation above a
/// field when Accessibility gives none (a canvas, an app without a tree). Nil without Screen
/// Recording permission, which is never asked for here, or when nothing is read. Never stored.
public protocol ScreenTextReading: Sendable {
    /// The lines in `region` of one window only (the app's window at `window`, of `bundleID`), top to
    /// bottom: nothing another app draws over it is read (review fix).
    func lines(in region: ScreenRect, window: ScreenRect, bundleID: String?) async -> [String]
}

/// Something you did at the keyboard or with the mouse that may have changed the text or moved the
/// caret: the kind only, never which key (M3.2's keystroke triggers).
public protocol KeystrokeMonitoring: AnyObject, Sendable {
    /// Starts watching. On macOS a listen-only `CGEventTap`: it never holds up or swallows a key.
    /// Throws when the tap can't be made (no Accessibility or Input Monitoring).
    func start() throws -> AsyncStream<KeystrokePulse>
    func stop()
}

/// An app or background process that's running, for conflict warnings.
public struct RunningAppInfo: Sendable, Equatable {
    public var bundleID: String?
    /// The app's name, or a background process's executable name.
    public var name: String?

    public init(bundleID: String? = nil, name: String? = nil) {
        self.bundleID = bundleID
        self.name = name
    }
}

/// Lists running apps and processes (Grammarly, Karabiner, TextExpander…).
public protocol RunningAppsListing: Sendable {
    func running() async -> [RunningAppInfo]
}

// MARK: - S2 spike

/// What the S2 probe needs: one detailed reading of the focused field, without text.
public protocol CaretProbing: Sendable {
    /// Every caret method tried, with timings. Text is read only to count it, and not at all in a
    /// secure field or an app the policy denies.
    func probe(_ request: ContextReadRequest) async -> CaretProbeReport
    /// The focused field's identity, length and caret, to tell whether a key reached it.
    func fingerprint() async -> FieldFingerprint?
    /// The frontmost app's bundle ID.
    func frontmostBundleID() async -> String?
}

/// Shows grey ghost text at a caret for a few seconds: a borderless, non-activating, click-through
/// panel (S2's overlay check; M3.3 draws the real suggestions).
public protocol GhostOverlaying: Sendable {
    func show(_ text: String, at caret: ScreenRect, font: FieldFont?, seconds: Double) async
}

/// S2's Tab check: a consuming key tap armed for a few seconds that swallows plain Tab and lets
/// ⌥Tab through, then disarms.
public protocol TabCaptureTesting: Sendable {
    /// With `press`, Mindora presses Tab three times and ⌥Tab once itself, and reads the field
    /// between them; otherwise you press them within `seconds`.
    func run(seconds: Double, press: Bool) async -> TabTestReport
}
