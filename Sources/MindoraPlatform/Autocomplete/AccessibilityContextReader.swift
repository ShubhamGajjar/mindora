import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MindoraCore
import Synchronization

/// Reads the focused text field for autocomplete (M3.2) and for the S2 probe, through
/// Accessibility, on a serial queue of its own: questions block until the app answers (at most
/// 0.25 s each, `AccessibilityFocus.timeout`), so never on the main actor.
///
/// - A secure field (or secure keyboard entry in the app) is never read: not its text, not its caret.
/// - Where the policy denies the app, no text is read; the probe still measures the caret there.
/// - Chromium inside an app (Electron, WebView2) gets `AXManualAccessibility` once per process
///   when its focused element can't be read. `AXEnhancedUserInterface` is never used.
public final class AccessibilityContextReader: TextContextReading, CaretProbing {
    private struct State {
        /// What setting `AXManualAccessibility` did, by process.
        var manual: [ProcessKey: String] = [:]
        /// Whether each process's app embeds Chromium (Electron, or the Chromium Embedded Framework).
        var electron: [ProcessKey: Bool] = [:]
        /// The last caret in a field, for the trust score's size check.
        var lastCaretField: String?
        var lastCaret: ScreenRect?
        /// The text leaf that held the caret, by field (the leaf walk tries it first).
        var leafField: String?
        var leaf: LeafRef?
        /// Rich text's earlier paragraphs, kept while you type within one (R1).
        var richCache: RichText.Cached?
        /// The last focused element's page (Q1): walking up to 40 parents was the costliest part of
        /// every browser reading, and the page changes only with the element.
        var page: PageRef?
        /// The last browser window judged private or not by its toolbar, and when.
        var privateWindow: PrivateRef?
    }

    /// A browser window and whether it's private (only touched on the reader's queue).
    struct PrivateRef: @unchecked Sendable {
        let window: AXUIElement
        let isPrivate: Bool
        let at: Double
    }

    /// A focused element and its page's host and innermost web area, with the web area the host
    /// was read from (checked again before the host is trusted).
    struct PageRef: @unchecked Sendable {
        let element: AXUIElement
        let host: String?
        let webArea: AXUIElement?
        let hostArea: AXUIElement?
        let at: Double
    }

    /// An Accessibility element kept between readings (only touched on the reader's queue).
    struct LeafRef: @unchecked Sendable {
        let element: AXUIElement
    }

    private let queue = DispatchQueue(label: "dev.mindora.autocomplete.ax", qos: .userInitiated)
    private let state = Mutex(State())
    private let focus = AccessibilityFocus()

    /// The whole value is read (when a range can't be) only up to this many UTF-16 units.
    static let valueLimit = 100_000
    static let titleLimit = 300
    /// Hints get this long in all, so a big window can't slow a reading down.
    static let hintBudget = 0.04

    /// A process by its pid and launch: a pid macOS hands to a new process later is a different key,
    /// so a new app never inherits a dead one's cached answers.
    struct ProcessKey: Hashable {
        var pid: pid_t
        var launched: Date?
        var bundleID: String?

        init(pid: pid_t, launched: Date?, bundleID: String?) {
            self.pid = pid
            self.launched = launched
            self.bundleID = bundleID
        }

        init(_ app: NSRunningApplication) {
            self.init(pid: app.processIdentifier, launched: app.launchDate, bundleID: app.bundleIdentifier)
        }
    }

    public init() {}

    public func read(_ request: ContextReadRequest) async -> TextContext {
        await onQueue { self.inspect(request, probing: false).context }
    }

    public func probe(_ request: ContextReadRequest) async -> CaretProbeReport {
        await onQueue { self.inspect(request, probing: true).report }
    }

    public func fingerprint() async -> FieldFingerprint? {
        await onQueue {
            guard AXIsProcessTrusted(), let element = self.focus.focusedElement() else { return nil }
            let kind = AccessibilityFocus.attributes(element, [kAXRoleAttribute, kAXSubroleAttribute])
            let pid = AccessibilityFocus.pid(element)
            let frontmost = NSWorkspace.shared.frontmostApplication
            let role = kind[0] as? String
            var print = FieldFingerprint(
                bundleID: AccessibilityFocus.owner(pid, frontmost: frontmost)?.bundleIdentifier, fieldID: Self.fieldID(element), role: role)
            let secure = role == FieldState.secureRole || kind[1] as? String == FieldState.secureRole
                || AccessibilityFocus.secureInputHeld(by: [pid, frontmost?.processIdentifier])
            guard !secure else { return print }
            let values = AccessibilityFocus.attributes(element, [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute])
            print.length = (values[0] as? NSNumber)?.intValue
            let selection = AccessibilityFocus.selection(values[1])
            print.selectionLocation = selection?.location
            print.selectionLength = selection?.length
            return print
        }
    }

    public func frontmostBundleID() async -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    // MARK: - One reading

    private struct Inspection {
        var context = TextContext()
        var trusted = true
        var attempts: [CaretProbeReport.Attempt] = []
        var timings = CaretProbeReport.Timings()
        var electron = false
        var manual: String?
        var secureEventInput = false
        var inBrowser = false
        var windowFrame: ScreenRect?
        var selection: FieldState.Selection?
        /// How a text area's text was read (R1); nil when no text was read.
        var richText: RichTextReading?

        /// Lengths, roles, rectangles and timings: nothing of the text.
        var report: CaretProbeReport {
            let c = context
            var timings = timings
            for path in [\CaretProbeReport.Timings.focus, \.attributes, \.text, \.caret, \.font, \.hints, \.total] {
                timings[keyPath: path] = (timings[keyPath: path] * 100).rounded() / 100
            }
            return CaretProbeReport(
                accessibilityTrusted: trusted, bundleID: c.bundleID, appName: c.appName, adapter: c.adapterID,
                policy: c.denied?.rawValue ?? "allow", electron: electron, manualAccessibility: manual, role: c.role, subrole: c.subrole,
                secure: c.isSecure, secureEventInput: secureEventInput, editable: c.isEditable, inBrowser: inBrowser, fieldLength: c.fieldLength,
                selectionLocation: selection?.location, selectionLength: selection?.length, beforeLength: c.before.count,
                afterLength: c.after.count, caret: c.caret?.rounded, caretMethod: c.caretMethod,
                attempts: attempts.map { attempt in
                    var attempt = attempt
                    attempt.rect = attempt.rect?.rounded
                    attempt.milliseconds = (attempt.milliseconds * 100).rounded() / 100
                    return attempt
                },
                elementFrame: c.fieldFrame?.rounded, windowFrame: windowFrame?.rounded, trust: c.trust, font: c.font,
                hints: c.hints.map { HintSummary(kind: $0.kind, length: $0.value.count) }, windowTitleLength: c.windowTitle?.count,
                timings: timings, richText: richText?.name, paragraphUnits: richText.flatMap {
                    if case .paragraphs(_, _, _, let units) = $0 { units } else { nil }
                })
        }
    }

    private func inspect(_ request: ContextReadRequest, probing: Bool) -> Inspection {
        let started = Self.now()
        var result = Inspection()
        result.context.readAt = started
        func done() -> Inspection {
            result.context = result.context.withPlainSpaces()
            result.timings.total = Self.ms(since: started)
            result.context.readMilliseconds = result.timings.total
            return result
        }
        guard AXIsProcessTrusted() else {
            result.trusted = false
            result.context.denied = .noAccessibility
            return done()
        }

        // Focus, asking an Electron app for its tree when there's nothing to read yet.
        var mark = Self.now()
        let frontmost = NSWorkspace.shared.frontmostApplication
        // A named app: its own focused element, frontmost or not, and never another app's.
        let target: NSRunningApplication?
        if let id = request.app {
            guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else {
                result.context.bundleID = id
                result.context.denied = .noApp
                return done()
            }
            target = running
        } else {
            target = nil
        }
        let focused = { [focus] () -> AXUIElement? in
            if let target { return Self.focusedElement(in: target) }
            return focus.focusedElement()
        }
        let owner = { (element: AXUIElement?) -> NSRunningApplication? in
            target ?? AccessibilityFocus.owner(element.flatMap(AccessibilityFocus.pid), frontmost: frontmost)
        }
        var element = focused()
        var app = owner(element)
        var chromiumInside = app.map(isChromiumInside) ?? false
        var adapter = request.policy.adapter(for: app?.bundleIdentifier, chromiumInside: chromiumInside)
        if let current = app {
            result.electron = adapter.manualAccessibility || chromiumInside
            // Never for an app the policy denies (VS Code, 1Password, terminals): its tree stays off.
            if result.electron, Self.mayAskForTree(request.policy, bundleID: current.bundleIdentifier), Self.needsTree(element) {
                let (outcome, asked) = askForTree(current)
                result.manual = asked ? outcome : "\(outcome) earlier"
                if asked {
                    element = focused()
                    app = owner(element)
                    chromiumInside = app.map(isChromiumInside) ?? false
                }
            }
        }
        result.context.bundleID = app?.bundleIdentifier
        result.context.appName = app?.localizedName
        result.context.adapterID = adapter.id
        result.timings.focus = Self.ms(since: mark)
        guard let element else {
            result.secureEventInput = AccessibilityFocus.secureInputHeld(by: [app?.processIdentifier ?? frontmost?.processIdentifier])
            result.context.isSecure = result.secureEventInput
            result.context.denied = result.secureEventInput ? .secureField : .noFocus
            return done()
        }

        // What the field is, first: a secure field gets nothing more asked of it, not even its length.
        mark = Self.now()
        let kind = AccessibilityFocus.attributes(element, [kAXRoleAttribute, kAXSubroleAttribute])
        let role = kind[0] as? String
        let subrole = kind[1] as? String
        let pid = AccessibilityFocus.pid(element)
        result.context.role = role
        result.context.subrole = subrole
        result.secureEventInput = AccessibilityFocus.secureInputHeld(by: [pid, frontmost?.processIdentifier])
        result.context.isSecure = result.secureEventInput || role == FieldState.secureRole || subrole == FieldState.secureRole
        if result.context.isSecure {
            result.timings.attributes = Self.ms(since: mark)
            result.context.denied = .secureField
            return done()
        }
        // The rest of its attributes, in one round trip.
        let values = AccessibilityFocus.attributes(
            element, [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute, kAXPositionAttribute, kAXSizeAttribute])
        let length = (values[0] as? NSNumber)?.intValue
        result.context.fieldID = Self.fieldID(element)
        result.context.fieldFrame = Self.frame(position: values[2], size: values[3])
        result.timings.attributes = Self.ms(since: mark)
        // The app's own count. Chromium's rich text counts it without the line breaks between blocks
        // or its objects, so there it only says whether the field changed; its text comes from the
        // caret's text marker below (R1).
        let selection = AccessibilityFocus.selection(values[1]).flatMap { selection in
            // NSNotFound and other nonsense mean there's no caret to speak of.
            selection.location >= 0 && selection.length >= 0 && selection.location <= (length ?? Int.max) ? selection : nil
        }
        result.selection = selection
        result.context.fieldLength = length
        result.context.caretLocation = selection?.location
        result.context.selectionLength = selection?.length ?? 0

        // In a browser, the page's host can pick a site's adapter (Gmail, Docs).
        let bundleID = result.context.bundleID
        result.inBrowser = AccessibilityFocus.isBrowser(bundleID)
        var webArea: AXUIElement?
        if result.inBrowser {
            let page = cachedPage(above: element)
            result.context.host = page.host
            webArea = page.webArea
        } else if chromiumInside {
            // An Electron app's page: only its web area, for text markers when the field answers none.
            // Its address (app://, file://) is the app's own, never a site's, so no host is taken from it.
            webArea = cachedPage(above: element, needsHost: false).webArea
        }
        adapter = request.policy.adapter(for: bundleID, host: result.context.host, chromiumInside: chromiumInside)
        result.context.adapterID = adapter.id
        result.context.denied = request.policy.denial(bundleID: bundleID, host: result.context.host, secure: false)
        // A private browsing window: refused before anything in it is read. Checked in every browser
        // reading, refused or not, so its website is never kept anywhere (review fix).
        if result.inBrowser, let browserPID = pid ?? app?.processIdentifier,
            let window = AccessibilityFocus.focusedWindow(pid: browserPID, element: element), isPrivateWindow(window)
        {
            result.context.isPrivateWindow = true
            if result.context.denied == nil, !request.policy.readsPrivateWindows { result.context.denied = .privateWindow }
        }
        let known = AccessibilityFocus.isEditable(element, role: role)
        // Unknown elsewhere: a web page all the same when a web area holds it (a Chromium browser
        // not on the list, a web view in a native app; review fix). Walked only when unknown.
        let inWebPage = result.inBrowser || chromiumInside || (known == nil && Self.insideWebArea(element, role: role))
        result.context.isEditable = Self.editable(known, inWebPage: inWebPage)
        if result.context.denied == nil, result.context.isEditable == false { result.context.denied = .notEditable }
        let allowed = result.context.denied == nil
        guard allowed || probing else { return done() }

        // The text around the caret: only where allowed, and only now, after the deny verdict (R1:
        // nothing of a denied app's text is read, not its value, not its text markers).
        if allowed, let selection {
            mark = Self.now()
            readText(of: element, selection: selection, role: role, length: length, request: request, into: &result)
            result.timings.text = Self.ms(since: mark)
        }
        // A caret whose place in the text isn't known reads as denied from here on: no suggestion.
        let readable = allowed && result.context.denied == nil

        // The caret, by the adapter's methods in order (all of them when probing).
        mark = Self.now()
        let windowElement = (pid ?? app?.processIdentifier).flatMap { AccessibilityFocus.focusedWindow(pid: $0, element: element) }
        result.windowFrame = windowElement.flatMap(Self.frame(of:))
        result.context.windowFrame = result.windowFrame
        let lineBreakBefore = readable ? result.context.before.last.map(\.isNewline) : nil
        var found: (method: CaretMethod, rect: ScreenRect)?
        for source in adapter.caret {
            let attempts =
                switch source {
                case .native: Self.nativeCaret(element, selection: selection, lineBreakBefore: lineBreakBefore)
                case .textMarker: Self.textMarkerCaret(element, webArea: webArea, lineBreakBefore: lineBreakBefore)
                }
            result.attempts += attempts
            if found == nil, let hit = attempts.last, let rect = hit.rect, Self.usable(rect),
                CaretTrust.isCaretShaped(rect, selectionLength: result.context.selectionLength)
            {
                found = (hit.method, rect)
            }
            if found != nil, !probing { break }
        }
        // Chromium contenteditables (Gmail compose): neither method gives a caret, but the text
        // leaves do (S2's leaf walk, M3.3). Needs the text, so only where it may be read.
        if found == nil, readable, selection?.length == 0, result.inBrowser || adapter.caret.first == .textMarker {
            let field = result.context.fieldID
            let cached = state.withLock { $0.leafField == field ? $0.leaf?.element : nil }
            let (leaf, used) = Self.leafCaret(element, before: result.context.before, after: result.context.after, cached: cached)
            state.withLock {
                $0.leafField = field
                $0.leaf = used.map(LeafRef.init)
            }
            result.attempts.append(leaf)
            if let rect = leaf.rect { found = (.nativeAdjacent, rect) }
        }
        result.context.caret = found?.rect
        result.context.caretMethod = found?.method ?? (result.context.fieldFrame != nil ? .elementFrame : .none)
        let fieldID = result.context.fieldID
        let previous = state.withLock { $0.lastCaretField == fieldID ? $0.lastCaret : nil }
        result.context.trust = CaretTrust.evaluate(CaretEvidence(
            method: result.context.caretMethod, rect: found?.rect, field: result.context.fieldFrame, window: result.windowFrame,
            screens: Self.screens(), selectionLength: result.context.selectionLength, reliability: adapter.caretReliability,
            previous: previous, inlineAllowed: adapter.inline))
        if let rect = found?.rect {
            state.withLock {
                $0.lastCaretField = fieldID
                $0.lastCaret = rect
            }
        }
        result.timings.caret = Self.ms(since: mark)

        guard readable else { return done() }
        if request.includeFont || probing, let selection {
            mark = Self.now()
            result.context.font = Self.font(of: element, at: selection.location, length: length)
            result.timings.font = Self.ms(since: mark)
        }
        // The selection's text, for the selection toolbar (M3.12): only where reading is allowed, and
        // only up to what the toolbar offers to change.
        if readable, let selection, selection.length > 0, selection.length <= SelectionActions.maxCharacters * 2 {
            result.context.selectedText = AccessibilityFocus.text(
                AccessibilityFocus.attribute(element, kAXSelectedTextAttribute), limit: SelectionActions.maxCharacters * 2)
        }
        // The conversation above a short field (R5b): only where reading is allowed, and only when asked.
        if readable, request.includeConversation, ConversationContext.wanted(for: result.context) {
            result.context.conversation = ConversationReader.read(above: element, field: result.context.fieldFrame, window: windowElement)
        }
        mark = Self.now()
        result.context.windowTitle = windowElement.flatMap {
            AccessibilityFocus.text(AccessibilityFocus.attribute($0, kAXTitleAttribute), limit: Self.titleLimit)
        }
        if request.includeHints {
            result.context.hints = Self.hints(
                for: adapter, title: result.context.windowTitle, window: windowElement, deadline: Self.now() + Self.hintBudget)
        }
        result.timings.hints = Self.ms(since: mark)
        return done()
    }

    /// An app's own focused element (it keeps one while in the background).
    static func focusedElement(in app: NSRunningApplication) -> AXUIElement? {
        // Never Mindora itself (see `AccessibilityFocus.focusedElement`).
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, AccessibilityFocus.timeout)
        guard let focused = AccessibilityFocus.element(AccessibilityFocus.attribute(element, kAXFocusedUIElementAttribute)) else { return nil }
        AXUIElementSetMessagingTimeout(focused, AccessibilityFocus.timeout)
        return focused
    }

    // MARK: - Text by path (R1)

    /// The text around the selection into `result`: rich text (a text area with a caret that answers
    /// text markers) by its paragraphs when its counts differ from its value's, else the value.
    private func readText(
        of element: AXUIElement, selection: FieldState.Selection, role: String?, length: Int?, request: ContextReadRequest,
        into result: inout Inspection
    ) {
        var rich = RichTextReading.plain
        let fieldID = result.context.fieldID
        var cache = state.withLock { $0.richCache }
        defer { state.withLock { $0.richCache = cache } }
        func readRich(force: Bool) -> RichTextReading {
            guard let fieldID else { return .unknown }
            return RichTextReader.read(
                element, fieldID: fieldID, length: length, caretOffset: selection.location, budget: request.before, afterBudget: request.after,
                forceParagraphs: force, cache: &cache)
        }
        if role == kAXTextAreaRole, selection.length == 0, fieldID != nil { rich = readRich(force: false) }

        if case .plain = rich {
            apply(Self.text(around: selection, in: element, length: length, before: request.before, after: request.after), to: &result)
        } else if case .agreed(let paragraphBefore) = rich {
            let window = Self.text(around: selection, in: element, length: length, before: request.before, after: request.after)
            if let paragraphBefore, !RichText.ends(window.before, with: paragraphBefore) {
                // The counts agree, but not because nothing is missing: a line break the caret's count
                // leaves out cancelled an object's. By paragraphs, then (review fix).
                rich = readRich(force: true)
            } else {
                apply(window, to: &result)
                // A caret at the start of a line the value doesn't show (an empty line reads as the end
                // of the line above): the line break it stands after.
                if paragraphBefore?.isEmpty == true, let last = result.context.before.last, !last.isNewline, last != RichText.object {
                    result.context.before += "\n"
                }
            }
        }
        switch rich {
        case .paragraphs(let before, let after, let truncatedBefore, _):
            result.context.before = before
            result.context.after = after
            result.context.truncatedBefore = truncatedBefore
            result.context.truncatedAfter = false
        case .unknown:
            // Chrome's own offset would put the text "before" the caret in the wrong place: nothing.
            result.context.before = ""
            result.context.after = ""
            result.context.denied = .caretUnknown
        case .plain, .agreed:
            break
        }
        result.richText = rich
    }

    private func apply(_ window: TextWindow.Result, to result: inout Inspection) {
        result.context.before = window.before
        result.context.after = window.after
        result.context.truncatedBefore = window.truncatedBefore
        result.context.truncatedAfter = window.truncatedAfter
    }

    // MARK: - Private windows

    /// Whether a browser window is private: its title first (one call), then its toolbar's labels,
    /// remembered per window for a minute (a window doesn't change; its tabs' titles do).
    private func isPrivateWindow(_ window: AXUIElement) -> Bool {
        let title = AccessibilityFocus.attribute(window, kAXTitleAttribute) as? String
        if PrivateBrowsing.titleSaysPrivate(title) { return true }
        let now = ProcessInfo.processInfo.systemUptime
        if let known = state.withLock({ $0.privateWindow }), now - known.at < 60, CFEqual(known.window, window) { return known.isPrivate }
        let walk = Self.chromeLabels(window)
        let found = PrivateBrowsing.isPrivate(title: title, chromeLabels: walk.labels)
        // A walk cut short can't say it isn't private: refused for this reading, and not remembered,
        // so the next reading looks again (review fix: it used to read as normal for a minute).
        guard found || walk.complete else { return true }
        let remembered = PrivateRef(window: window, isPrivate: found, at: now)
        state.withLock { $0.privateWindow = remembered }
        return found
    }

    /// The labels of a window's own controls (toolbar, tab strip), never inside a web page: a
    /// bounded walk, for private-window markers.
    /// Roles whose many children are tabs, list rows or page content, never the private-mode
    /// indicator: skipped, so a window with a hundred tabs is walked as fast as one with two.
    /// Whether the focused element takes typing. In a web page (a browser, or an Electron app's
    /// page) only an element that says so does: text fields and areas (which rich editors such as
    /// Obsidian's, Gmail's and Dia's chat report), a settable selection, or an editable ancestor.
    /// The page itself, a video player or any other focused part also answers a caret, so keys meant
    /// for the page (f for full screen while watching a show) brought suggestions (fix, 2026-12-18).
    static func editable(_ known: Bool?, inWebPage: Bool) -> Bool? {
        if known == nil, inWebPage { return false }
        return known
    }

    /// The element is a web area or inside one, within a dozen parents.
    static func insideWebArea(_ element: AXUIElement, role: String?) -> Bool {
        if role == "AXWebArea" { return true }
        var current = AccessibilityFocus.element(AccessibilityFocus.attributes(element, [kAXParentAttribute])[0])
        for _ in 0..<12 {
            guard let node = current else { return false }
            let values = AccessibilityFocus.attributes(node, [kAXRoleAttribute, kAXParentAttribute])
            let role = values[0] as? String
            if role == "AXWebArea" { return true }
            if role == kAXWindowRole || role == kAXApplicationRole { return false }
            current = AccessibilityFocus.element(values[1])
        }
        return false
    }

    static let skippedChromeRoles: Set<String> = ["AXWebArea", "AXTabGroup", "AXList", "AXOutline", "AXTable", "AXBrowser"]

    /// The labels of a window's own controls (toolbar, title bar), never inside a web page, and
    /// whether the walk finished within its bounds.
    static func chromeLabels(_ window: AXUIElement) -> (labels: [String], complete: Bool) {
        var labels: [String] = []
        var queue: [(AXUIElement, Int)] = (AccessibilityFocus.attribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []).map { ($0, 1) }
        var visited = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 0.05
        while !queue.isEmpty, visited < 800, ProcessInfo.processInfo.systemUptime < deadline {
            let (node, depth) = queue.removeFirst()
            visited += 1
            let values = AccessibilityFocus.attributes(node, [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute])
            if let role = values[0] as? String, skippedChromeRoles.contains(role) { continue }
            for value in [values[1], values[2]] { if let text = value as? String, !text.isEmpty, text.count < 40 { labels.append(text) } }
            if depth < 9, let kids = values[3] as? [AXUIElement] { queue += kids.map { ($0, depth + 1) } }
        }
        return (labels, queue.isEmpty)
    }

    // MARK: - Electron

    /// Nothing readable has focus yet: no element, or one with no caret that isn't a button or the like.
    static func needsTree(_ element: AXUIElement?) -> Bool {
        guard let element else { return true }
        let kind = AccessibilityFocus.attributes(element, [kAXRoleAttribute, kAXSubroleAttribute])
        let role = kind[0] as? String
        // A password field is readable as far as it needs to be: nothing more is asked of it.
        if role == FieldState.secureRole || kind[1] as? String == FieldState.secureRole { return false }
        guard AccessibilityFocus.attribute(element, kAXSelectedTextRangeAttribute) == nil else { return false }
        return role.map { !AccessibilityFocus.fixedRoles.contains($0) || $0 == kAXWindowRole || $0 == kAXApplicationRole } ?? true
    }

    /// `AXManualAccessibility` may be set only on an app the policy allows (judged by bundle ID,
    /// before anything else is read): a denied Electron app keeps its tree off.
    static func mayAskForTree(_ policy: AutocompletePolicy, bundleID: String?) -> Bool {
        if policy.denial(bundleID: bundleID, secure: false) == nil { return true }
        // A browser turned off whose website you turned on: its tree is needed to see the page's
        // address at all (review fix). Asking for the tree reads no text.
        return AccessibilityFocus.isBrowser(bundleID) && policy.sites.values.contains { $0.enabled == true }
    }

    /// Frameworks that put Chromium inside an app.
    static let chromiumFrameworks = ["Electron Framework.framework", "Chromium Embedded Framework.framework"]

    /// Whether an app embeds Chromium, from its bundle (once per process).
    private func isChromiumInside(_ app: NSRunningApplication) -> Bool {
        let key = ProcessKey(app)
        if let known = state.withLock({ $0.electron[key] }) { return known }
        let found = app.bundleURL.map { bundle in
            Self.chromiumFrameworks.contains {
                FileManager.default.fileExists(atPath: bundle.appending(path: "Contents/Frameworks/\($0)").path)
            }
        } ?? false
        state.withLock { $0.electron[key] = found }
        return found
    }

    /// Chromium builds its tree only when an assistive app asks: `AXManualAccessibility` on the app,
    /// once per process (a busy app that times out is asked again next time).
    private func askForTree(_ running: NSRunningApplication) -> (outcome: String, asked: Bool) {
        let key = ProcessKey(running)
        if let earlier = state.withLock({ $0.manual[key] }) { return (earlier, false) }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(app, AccessibilityFocus.timeout)
        let error = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let outcome = error == .success ? "set" : "failed (\(Self.name(error)))"
        if error != .cannotComplete { state.withLock { $0.manual[key] = outcome } }
        return (outcome, true)
    }

    // MARK: - Text

    /// The text around the selection, read as a range with room for two UTF-16 units a character,
    /// or (when the app answers no ranges) from the whole value up to `valueLimit`.
    static func text(around selection: FieldState.Selection, in element: AXUIElement, length: Int?, before: Int, after: Int) -> TextWindow.Result {
        if let length {
            // Anchored on a grid (R2): from the last grid line at least `before` units back, so the
            // window's start, and the engine's cache from it, holds while you type at the caret.
            let start = TextWindow.anchor(caret: selection.location, before: before, chunk: TextWindow.anchorChunk)
            // Each term within the field first (Q2): a selection length of NSNotFound overflowed the sum.
            let location = min(max(selection.location, 0), length)
            let end = min(length, location + min(max(selection.length, 0), length - location) + min(after * 2, length))
            if end > start, let text = AccessibilityFocus.string(element, location: start, length: end - start) {
                return TextWindow.make(
                    text: text, offset: start, caret: selection.location, selectionLength: selection.length,
                    before: before + TextWindow.anchorChunk, after: after, fieldLength: length, anchored: true)
            }
            if end <= start { return TextWindow.Result.empty }
        }
        if (length ?? 0) <= valueLimit, let value = AccessibilityFocus.attribute(element, kAXValueAttribute) as? String,
            value.utf16.count <= valueLimit
        {
            return TextWindow.make(
                text: value, caret: selection.location, selectionLength: selection.length, before: before, after: after,
                fieldLength: value.utf16.count)
        }
        return TextWindow.Result.empty
    }

    // MARK: - Caret

    /// A rectangle that could be a caret or a character: some height, not all zeros, not a page.
    static func usable(_ rect: ScreenRect) -> Bool {
        !rect.isZero && rect.height > 0 && rect.height <= 500 && rect.width >= 0
    }

    /// `kAXBoundsForRangeParameterizedAttribute` at the caret; when that's empty, the character
    /// before it (its right edge; not across a line break) or after it (its left edge).
    static func nativeCaret(_ element: AXUIElement, selection: FieldState.Selection?, lineBreakBefore: Bool?) -> [CaretProbeReport.Attempt] {
        guard let selection else {
            return [CaretProbeReport.Attempt(method: .native, milliseconds: 0, error: "no selected text range")]
        }
        var attempts: [CaretProbeReport.Attempt] = []
        var mark = now()
        let (rect, error) = bounds(element, location: selection.location, length: 0)
        attempts.append(CaretProbeReport.Attempt(method: .native, rect: rect, milliseconds: ms(since: mark), error: error.map(name)))
        let usePrevious = selection.location > 0 && lineBreakBefore != true
        if let rect, usable(rect), CaretTrust.isCaretShaped(rect, selectionLength: selection.length) {
            // AppKit answers a zero-length range a whole line too high (S2: TextEdit, y off by the
            // line's height). A neighbouring character whose edge meets the caret's x gives the line.
            mark = now()
            let (neighbour, _) = bounds(element, location: usePrevious ? selection.location - 1 : selection.location, length: 1)
            if let neighbour, usable(neighbour), CaretTrust.isCaretShaped(neighbour, selectionLength: 0),
                abs((usePrevious ? neighbour.maxX : neighbour.minX) - rect.x) <= 2,
                abs(neighbour.y - rect.y) > 0.5
            {
                let corrected = ScreenRect(x: rect.x, y: neighbour.y, width: rect.width, height: neighbour.height)
                attempts.append(
                    CaretProbeReport.Attempt(method: .native, rect: corrected, milliseconds: ms(since: mark), note: "line from neighbour"))
            }
            return attempts
        }

        mark = now()
        let (adjacent, adjacentError) = bounds(element, location: usePrevious ? selection.location - 1 : selection.location, length: 1)
        let caret = adjacent.flatMap {
            usable($0) && CaretTrust.isCaretShaped($0, selectionLength: 0)
                ? ScreenRect(x: usePrevious ? $0.maxX : $0.minX, y: $0.y, width: 0, height: $0.height) : $0
        }
        attempts.append(CaretProbeReport.Attempt(method: .nativeAdjacent, rect: caret, milliseconds: ms(since: mark), error: adjacentError.map(name)))
        return attempts
    }

    /// Chromium and WebKit: `AXSelectedTextMarkerRange` → `AXBoundsForTextMarkerRange` (undocumented),
    /// asked of the focused element, then of its web area. A collapsed range with no rectangle falls
    /// back to the character before the caret (or after it, past a line break).
    static func textMarkerCaret(_ element: AXUIElement, webArea: AXUIElement?, lineBreakBefore: Bool?) -> [CaretProbeReport.Attempt] {
        var mark = now()
        var target = element
        var (range, error) = copy(element, "AXSelectedTextMarkerRange")
        if range == nil, let webArea {
            (range, error) = copy(webArea, "AXSelectedTextMarkerRange")
            target = webArea
        }
        guard let range else {
            return [CaretProbeReport.Attempt(method: .textMarker, milliseconds: ms(since: mark), error: error.map(name) ?? "no marker range")]
        }
        var attempts: [CaretProbeReport.Attempt] = []
        let (bounds, boundsError) = parameterized(target, "AXBoundsForTextMarkerRange", range)
        let rect = bounds.flatMap(Self.rect(from:))
        attempts.append(CaretProbeReport.Attempt(method: .textMarker, rect: rect, milliseconds: ms(since: mark), error: boundsError.map(name)))
        if let rect, usable(rect), CaretTrust.isCaretShaped(rect, selectionLength: 0) { return attempts }

        // The character next to the caret, through the public marker-range calls.
        mark = now()
        let usePrevious = lineBreakBefore != true
        var adjacent: ScreenRect?
        var adjacentError: String?
        if CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() {
            let markers = unsafeDowncast(range, to: AXTextMarkerRange.self)
            let edge = usePrevious ? AXTextMarkerRangeCopyStartMarker(markers) : AXTextMarkerRangeCopyEndMarker(markers)
            let step = usePrevious ? "AXPreviousTextMarkerForTextMarker" : "AXNextTextMarkerForTextMarker"
            let (next, nextError) = parameterized(target, step, edge)
            if let next, CFGetTypeID(next) == AXTextMarkerGetTypeID() {
                let neighbour = unsafeDowncast(next, to: AXTextMarker.self)
                let pair = usePrevious ? AXTextMarkerRangeCreate(nil, neighbour, edge) : AXTextMarkerRangeCreate(nil, edge, neighbour)
                let (box, boxError) = parameterized(target, "AXBoundsForTextMarkerRange", pair)
                // Only a character's box makes a caret; Chrome answers a contenteditable's whole frame.
                adjacent = box.flatMap(Self.rect(from:)).map {
                    usable($0) && CaretTrust.isCaretShaped($0, selectionLength: 0)
                        ? ScreenRect(x: usePrevious ? $0.maxX : $0.minX, y: $0.y, width: 0, height: $0.height) : $0
                }
                adjacentError = boxError.map { "bounds: \(name($0))" }
            } else {
                adjacentError = "\(usePrevious ? "previous" : "next") marker: " + (nextError.map(name) ?? "none")
            }
        } else {
            adjacentError = "not a marker range"
        }
        attempts.append(CaretProbeReport.Attempt(method: .textMarkerAdjacent, rect: adjacent, milliseconds: ms(since: mark), error: adjacentError))
        if let adjacent, usable(adjacent), CaretTrust.isCaretShaped(adjacent, selectionLength: 0) { return attempts }

        // An empty line: Chrome answers the whole line's box for the caret and its neighbour (CodeMirror,
        // so Obsidian, on every empty line). The caret stands at the line's start: the box's left edge,
        // moved in to where the text of the paragraph above starts when that's just inside it.
        guard lineBreakBefore != false, let line = rect, usable(line), line.height <= emptyLineMaxHeight,
            CFGetTypeID(range) == AXTextMarkerRangeGetTypeID()
        else { return attempts }
        mark = now()
        let caret = AXTextMarkerRangeCopyStartMarker(unsafeDowncast(range, to: AXTextMarkerRange.self))
        var x = line.x
        if let previous = parameterized(target, "AXPreviousTextMarkerForTextMarker", caret).0, CFGetTypeID(previous) == AXTextMarkerGetTypeID(),
            let paragraph = parameterized(target, "AXParagraphTextMarkerRangeForTextMarker", previous).0,
            let box = parameterized(target, "AXBoundsForTextMarkerRange", paragraph).0.flatMap(Self.rect(from:)),
            usable(box), box.x >= line.x, box.x - line.x <= emptyLineInset
        {
            x = box.x
        }
        attempts.append(
            CaretProbeReport.Attempt(
                method: .textMarkerAdjacent, rect: ScreenRect(x: x, y: line.y, width: 0, height: line.height), milliseconds: ms(since: mark)))
        return attempts
    }

    /// The tallest box read as one empty line rather than a field.
    static let emptyLineMaxHeight = 60.0
    /// The furthest in from a line's edge its text may start (an editor's padding, not an indent).
    static let emptyLineInset = 24.0

    static func bounds(_ element: AXUIElement, location: Int, length: Int) -> (ScreenRect?, AXError?) {
        var range = CFRange(location: location, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return (nil, .failure) }
        let (value, error) = parameterized(element, kAXBoundsForRangeParameterizedAttribute, parameter)
        return (value.flatMap(rect(from:)), error)
    }

    // MARK: - Font

    /// The font of the character before the caret (or after it, at the start), from the attributed
    /// string's `AXFont`. The character itself is dropped.
    static func font(of element: AXUIElement, at location: Int, length: Int?) -> FieldFont? {
        let starts = [location > 0 ? location - 1 : nil, location < (length ?? Int.max) ? location : nil].compactMap { $0 }
        for start in starts {
            var range = CFRange(location: start, length: 1)
            guard let parameter = AXValueCreate(.cfRange, &range),
                let attributed = parameterized(element, kAXAttributedStringForRangeParameterizedAttribute, parameter).value as? NSAttributedString,
                attributed.length > 0
            else { continue }
            if let font = parseFont(attributed.attribute(NSAttributedString.Key("AXFont"), at: 0, effectiveRange: nil)) { return font }
        }
        return nil
    }

    /// `AXFont`'s dictionary: `AXFontName`, `AXFontFamily`, `AXFontSize`.
    static func parseFont(_ value: Any?) -> FieldFont? {
        guard let font = value as? [String: Any] else { return nil }
        let name = font["AXFontName"] as? String
        let size = (font["AXFontSize"] as? NSNumber)?.doubleValue
        guard name != nil || size != nil else { return nil }
        return FieldFont(name: name, family: font["AXFontFamily"] as? String, size: size)
    }

    // MARK: - Hints

    static func hints(for adapter: AppAdapter, title: String?, window: AXUIElement?, deadline: Double) -> [ContextHint] {
        var hints: [ContextHint] = []
        for source in adapter.hints {
            switch source {
            case .windowTitle:
                if let title, let style = adapter.titleStyle { hints += ThreadTitle.hints(from: title, style: style) }
            case .mailHeaders:
                if let window { hints += mailHeaders(in: window, deadline: deadline) }
            case .heading:
                if let window, let heading = firstHeading(in: window, deadline: deadline) { hints.append(ContextHint(.thread, heading)) }
            }
        }
        // One of each kind, the first found.
        var seen = Set<ContextHint.Kind>()
        return hints.filter { seen.insert($0.kind).inserted }
    }

    /// Which header a field's label names: "To:", "To recipients", "Cc", "Subject", "Add a subject".
    static func headerKind(label: String) -> ContextHint.Kind? {
        let label = label.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces))
        if label == "to" || label.hasPrefix("to recipients") || label == "to:" { return .recipient }
        if label == "cc" || label.hasPrefix("cc recipients") { return .cc }
        if label.contains("subject") { return .subject }
        return nil
    }

    /// Mail-style header fields in `window`, by their labels, within a small budget of elements and time.
    static func mailHeaders(in window: AXUIElement, deadline: Double) -> [ContextHint] {
        let fieldRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXTokenField"]
        var hints: [ContextHint] = []
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var budget = 400
        while !queue.isEmpty, budget > 0, now() < deadline, hints.count < 3 {
            let (node, depth) = queue.removeFirst()
            budget -= 1
            let values = attributes(
                node, [kAXRoleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute, kAXChildrenAttribute, kAXSubroleAttribute])
            // A password field is never read, whatever it's labelled.
            if values[0] as? String == FieldState.secureRole || values[5] as? String == FieldState.secureRole { continue }
            if let role = values[0] as? String, fieldRoles.contains(role) {
                var labels = [values[1], values[2], values[3]].compactMap { $0 as? String }
                if labels.allSatisfy({ headerKind(label: $0) == nil }),
                    let titleElement = element(attribute(node, kAXTitleUIElementAttribute)),
                    let label = attribute(titleElement, kAXValueAttribute) as? String ?? attribute(titleElement, kAXTitleAttribute) as? String
                {
                    labels.append(label)
                }
                if let kind = labels.lazy.compactMap(headerKind(label:)).first, !hints.contains(where: { $0.kind == kind }),
                    let value = attribute(node, kAXValueAttribute) as? String
                {
                    let cleaned = value.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { hints.append(ContextHint(kind, String(cleaned.prefix(ContextHint.valueLimit)))) }
                }
                continue
            }
            guard depth < 14, let children = values[4] as? [AXUIElement] else { continue }
            queue += children.prefix(40).map { ($0, depth + 1) }
        }
        return hints
    }

    /// The window's first heading (a chat's header in web and Electron apps), short and non-empty.
    static func firstHeading(in window: AXUIElement, deadline: Double) -> String? {
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var budget = 300
        while !queue.isEmpty, budget > 0, now() < deadline {
            let (node, depth) = queue.removeFirst()
            budget -= 1
            let values = attributes(node, [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXChildrenAttribute])
            if values[0] as? String == "AXHeading" {
                let text = [values[1], values[2], values[3]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty && $0.count <= 80 }
                if let text { return text }
            }
            guard depth < 16, let children = values[4] as? [AXUIElement] else { continue }
            queue += children.prefix(40).map { ($0, depth + 1) }
        }
        return nil
    }

    // MARK: - Pages, frames, screens

    /// `page(above:)` for the focused element, reused while focus stays on it (at most 30 s, in
    /// case the page navigates under the same element). Only on the reader's queue.
    private func cachedPage(above element: AXUIElement, needsHost: Bool = true) -> (host: String?, webArea: AXUIElement?) {
        let now = ProcessInfo.processInfo.systemUptime
        // Only the web area wanted (an Electron app): the same element's area serves for a while.
        if !needsHost, let cached = state.withLock({ $0.page }), now - cached.at < 30, CFEqual(cached.element, element),
            let area = cached.webArea
        {
            return (nil, area)
        }
        // The host decides a site's deny rule, so it's trusted only after one read shows the page
        // still has it: an element can compare equal after the tab navigated (review fix).
        if let cached = state.withLock({ $0.page }), now - cached.at < 30, CFEqual(cached.element, element),
            let host = cached.host, let area = cached.hostArea,
            let address = AccessibilityFocus.webURL(Self.attributes(area, [kAXURLAttribute])[0]),
            URL(string: address)?.host?.lowercased() == host
        {
            return (host, cached.webArea)
        }
        let page = Self.page(above: element)
        state.withLock { $0.page = PageRef(element: element, host: page.host, webArea: page.webArea, hostArea: page.hostArea, at: now) }
        return (page.host, page.webArea)
    }

    /// Walking up from the focused element: the page's host (the outermost web area with a web
    /// address) and the innermost web area (where text markers live).
    static func page(above element: AXUIElement) -> (host: String?, webArea: AXUIElement?, hostArea: AXUIElement?) {
        var host: String?
        var hostArea: AXUIElement?
        var innermost: AXUIElement?
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let node = current else { break }
            let values = attributes(node, [kAXRoleAttribute, kAXParentAttribute, kAXURLAttribute])
            let role = values[0] as? String
            if role == "AXWebArea" {
                if innermost == nil { innermost = node }
                if let address = AccessibilityFocus.webURL(values[2]), let found = URL(string: address)?.host?.lowercased() {
                    host = found
                    hostArea = node
                }
            }
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            current = self.element(values[1])
        }
        return (host, innermost, hostArea)
    }

    static func frame(of element: AXUIElement) -> ScreenRect? {
        let values = attributes(element, [kAXPositionAttribute, kAXSizeAttribute])
        return frame(position: values[0], size: values[1])
    }

    static func frame(position: AnyObject?, size: AnyObject?) -> ScreenRect? {
        guard let position = axValue(position, .cgPoint), let size = axValue(size, .cgSize) else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return ScreenRect(x: point.x, y: point.y, width: extent.width, height: extent.height)
    }

    static func rect(from value: AnyObject) -> ScreenRect? {
        guard let value = axValue(value, .cgRect) else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(value, .cgRect, &rect) else { return nil }
        return ScreenRect(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
    }

    /// The displays' bounds in global coordinates (top-left origin, as Accessibility uses).
    static func screens() -> [ScreenRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map {
            let bounds = CGDisplayBounds($0)
            return ScreenRect(x: bounds.origin.x, y: bounds.origin.y, width: bounds.width, height: bounds.height)
        }
    }

    /// The element's identity within its process: equal elements hash alike.
    static func fieldID(_ element: AXUIElement) -> String {
        "\(AccessibilityFocus.pid(element) ?? 0):\(CFHash(element))"
    }

    // MARK: - Accessibility calls

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? { AccessibilityFocus.attribute(element, name) }
    static func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject?] { AccessibilityFocus.attributes(element, names) }
    static func element(_ value: AnyObject?) -> AXUIElement? { AccessibilityFocus.element(value) }

    static func copy(_ element: AXUIElement, _ name: String) -> (value: AnyObject?, error: AXError?) {
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return error == .success ? (value, nil) : (nil, error)
    }

    static func parameterized(_ element: AXUIElement, _ name: String, _ parameter: AnyObject) -> (value: AnyObject?, error: AXError?) {
        var value: AnyObject?
        let error = AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &value)
        return error == .success ? (value, nil) : (nil, error)
    }

    static func axValue(_ value: AnyObject?, _ type: AXValueType) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        return AXValueGetType(axValue) == type ? axValue : nil
    }

    /// An `AXError`'s name, for reports.
    static func name(_ error: AXError) -> String {
        switch error {
        case .success: "success"
        case .failure: "failure"
        case .illegalArgument: "illegalArgument"
        case .invalidUIElement: "invalidUIElement"
        case .invalidUIElementObserver: "invalidUIElementObserver"
        case .cannotComplete: "cannotComplete"
        case .attributeUnsupported: "attributeUnsupported"
        case .actionUnsupported: "actionUnsupported"
        case .notificationUnsupported: "notificationUnsupported"
        case .notImplemented: "notImplemented"
        case .notificationAlreadyRegistered: "notificationAlreadyRegistered"
        case .notificationNotRegistered: "notificationNotRegistered"
        case .apiDisabled: "apiDisabled"
        case .noValue: "noValue"
        case .parameterizedAttributeUnsupported: "parameterizedAttributeUnsupported"
        case .notEnoughPrecision: "notEnoughPrecision"
        @unknown default: "error \(error.rawValue)"
        }
    }

    static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    static func ms(since start: Double) -> Double { (now() - start) * 1000 }
}
