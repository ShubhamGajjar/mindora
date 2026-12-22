import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MindoraCore

/// The focused field as Accessibility reads it: enough to tell whether an insertion took.
struct FieldState: Sendable, Equatable {
    struct Selection: Sendable, Equatable {
        var location: Int
        var length: Int
    }

    var role: String?
    var subrole: String?
    /// Its text, only when short enough to compare (`AccessibilityFocus.compareLimit` UTF-16 units).
    var value: String?
    /// Its length in UTF-16 units.
    var length: Int?
    /// The app's own count. In Chromium's rich text (Obsidian, Gmail, Notion…) that leaves out the
    /// line breaks between blocks and embedded objects, so there it only tells whether the field
    /// changed; the text around the caret comes from its text marker (`RichTextReader`, R1).
    var selection: Selection?
    /// Secure event input is on in this field's app (a password prompt, a terminal's Secure
    /// Keyboard Entry), even if the field doesn't say it's a password field.
    var secureInput = false

    static let secureRole = "AXSecureTextField"

    var isSecure: Bool { secureInput || role == Self.secureRole || subrole == Self.secureRole }

    /// Whether the field changed between two readings: true, false, or nil when they can't be
    /// compared (unreadable, or focus moved to another kind of element).
    static func changed(from before: FieldState?, to after: FieldState?) -> Bool? {
        guard let before, let after, before.role == after.role else { return nil }
        var compared = false
        if let old = before.value, let new = after.value {
            if old != new { return true }
            compared = true
        }
        if let old = before.length, let new = after.length {
            if old != new { return true }
            compared = true
        }
        // A caret that moved is a change; one that didn't proves nothing on its own.
        if let old = before.selection, let new = after.selection, old != new { return true }
        return compared ? false : nil
    }
}

/// The focused field, through Accessibility: a protocol so tests use a pretend field and never
/// touch the one you're typing in.
protocol FocusedFieldAccess: Sendable {
    /// Mindora may use Accessibility.
    var isTrusted: Bool { get }
    /// The focused field now; nil when nothing readable has focus.
    func state() -> FieldState?
    /// Secure event input is on in the app you're typing in (for when no field can be read).
    func secureInputActive() -> Bool
    /// The focused element takes `AXSelectedText` writes.
    func canSetSelectedText() -> Bool
    /// Replaces the selection (or inserts at the caret) through `AXSelectedText`; false when refused.
    func setSelectedText(_ text: String) -> Bool
    /// What has focus, for `TextInserting.target()`.
    func target() -> InsertionTarget
    /// The field's text, at most `limit` UTF-16 units (around the caret when it's longer).
    func fieldText(limit: Int) -> String?
}

/// The real thing. Every call asks for the focused element afresh; questions time out after 0.25 s,
/// so an app that stops answering can't hold up a dictation for long.
struct AccessibilityFocus: FocusedFieldAccess {
    static let timeout: Float = 0.25
    /// A field's text is read for comparing only up to this length (UTF-16 units).
    static let compareLimit = 20_000
    /// A longer selection isn't handed out at all: a rewrite of part of it would lose the rest.
    static let selectionLimit = 8_000
    static let titleLimit = 300
    static let urlLimit = 2_000

    var isTrusted: Bool { AXIsProcessTrusted() }

    func state() -> FieldState? {
        focusedElement().map { Self.state(of: $0, withValue: true) }
    }

    func secureInputActive() -> Bool {
        Self.secureInputHeld(by: [focusedElement().flatMap(Self.pid), NSWorkspace.shared.frontmostApplication?.processIdentifier])
    }

    func canSetSelectedText() -> Bool {
        focusedElement().map { Self.settable($0, kAXSelectedTextAttribute) } ?? false
    }

    func setSelectedText(_ text: String) -> Bool {
        guard let element = focusedElement() else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    func target() -> InsertionTarget {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let element = focusedElement()
        let elementPID = element.flatMap(Self.pid)
        let app = Self.owner(elementPID, frontmost: frontmost)
        var target = InsertionTarget(bundleID: app?.bundleIdentifier, appName: app?.localizedName)
        let state = element.map { Self.state(of: $0, withValue: false) }
        target.isSecure = state?.isSecure ?? Self.secureInputHeld(by: [elementPID, frontmost?.processIdentifier])
        // Nothing more is read around a password field.
        guard !target.isSecure else { return target }
        let window = app.flatMap { Self.focusedWindow(pid: $0.processIdentifier, element: element) }
        target.windowTitle = window.flatMap { Self.text(Self.attribute($0, kAXTitleAttribute), limit: Self.titleLimit) }
        target.url = Self.pageURL(from: element, window: window, isBrowser: Self.isBrowser(app?.bundleIdentifier))
        guard let element, let state else { return target }
        if let selection = state.selection {
            target.hasSelection = selection.length > 0
            // Rich text: the caret's own paragraph, or a line break at a line's start (R1: dictation
            // there no longer starts with a space). Elsewhere the value's own count holds.
            switch RichTextReader.caretParagraph(element, role: state.role, selection: selection, length: state.length) {
            case .text(let paragraph):
                target.textBeforeCaret = RichText.charactersBeforeCaret(paragraph: paragraph, textAbove: selection.location > 0, count: 3)
            case .unknown:
                // Where the caret is in the text isn't known: unknown, not the wrong three letters.
                target.textBeforeCaret = nil
            case .notRichText:
                target.textBeforeCaret = Self.textBefore(selection.location, in: element, length: state.length)
            }
            if target.hasSelection, selection.length <= Self.selectionLimit {
                target.selectedText = Self.selectedText(of: element, selection: selection, role: state.role, length: state.length)
            }
        }
        target.isEditable = Self.isEditable(element, role: state.role)
        return target
    }

    func fieldText(limit: Int) -> String? {
        guard let element = focusedElement() else { return nil }
        let state = Self.state(of: element, withValue: false)
        guard !state.isSecure else { return nil }
        // Rich text whose count isn't its text's (Chrome with blocks): a window placed by that count
        // would miss the caret in a long note, so the caret's paragraphs instead (R1 review fix).
        if let selection = state.selection, selection.length == 0,
            RichTextReader.countIsntTextIndex(element, role: state.role, length: state.length)
        {
            var cache: RichText.Cached?
            switch RichTextReader.read(
                element, fieldID: "", length: state.length, caretOffset: selection.location, budget: limit * 3 / 4, afterBudget: limit / 4,
                cache: &cache)
            {
            case .paragraphs(let before, let after, _, _): return before + after
            case .unknown: return nil
            case .plain, .agreed: break
            }
        }
        if let length = state.length, length > limit {
            // A long document: the stretch around the caret, where the dictation went.
            let start = Self.window(caret: state.selection?.location, length: length, limit: limit)
            if let text = Self.string(element, location: start, length: limit) { return Self.trimmedEnds(text) }
            // No range read on a very long document: not its whole value either (Q3).
            if length > Self.wholeValueLimit { return nil }
        }
        guard let value = Self.attribute(element, kAXValueAttribute) as? String else { return nil }
        let units = Array(value.utf16)
        guard units.count > limit else { return value }
        let start = Self.window(caret: state.selection?.location, length: units.count, limit: limit)
        return Self.trimmedEnds(String(decoding: units[start..<(start + limit)], as: UTF16.self))
    }

    // MARK: Reading

    /// The element with keyboard focus, system-wide (a panel such as Spotlight's included).
    func focusedElement() -> AXUIElement? {
        // Mindora in front: the system-wide question would be answered by Mindora itself, on this
        // thread. Its own fields are never read.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier { return nil }
        let system = AXUIElementCreateSystemWide()
        // On the system-wide element this is the process-wide timeout.
        AXUIElementSetMessagingTimeout(system, Self.timeout)
        guard let element = Self.element(Self.attribute(system, kAXFocusedUIElementAttribute)) else { return nil }
        // Mindora's own windows are never read through Accessibility: for its own process macOS
        // answers on the asking thread, which made SwiftUI build views off the main thread (a crash
        // when the main window was clicked while autocomplete was watching).
        guard !Self.isOwnProcess(element) else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.timeout)
        return element
    }

    static func state(of element: AXUIElement, withValue: Bool) -> FieldState {
        let values = attributes(
            element, [kAXRoleAttribute, kAXSubroleAttribute, kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute])
        var state = FieldState(
            role: values[0] as? String, subrole: values[1] as? String, length: (values[2] as? NSNumber)?.intValue,
            selection: selection(values[3]))
        state.secureInput = secureInputHeld(by: [pid(element), NSWorkspace.shared.frontmostApplication?.processIdentifier])
        // A field that doesn't report its length is still read (review fix): this is how an ignored
        // write is noticed, and the value is checked against the limit just after.
        if withValue, !state.isSecure, (state.length ?? 0) <= compareLimit,
            let value = attribute(element, kAXValueAttribute) as? String, value.utf16.count <= compareLimit
        {
            state.value = value
            if state.length == nil { state.length = value.utf16.count }
        }
        return state
    }

    /// Secure event input (a password field, a terminal's Secure Keyboard Entry) is on in one of
    /// `pids`' apps. macOS names the app holding it; secure input held by some other app (one that
    /// forgot to turn it off) doesn't count. When macOS doesn't say who holds it, it counts.
    static func secureInputHeld(by pids: [pid_t?]) -> Bool {
        guard IsSecureEventInputEnabled() else { return false }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
            let holder = (session["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
        else { return true }
        return pids.contains(holder)
    }

    /// The app you're typing in: the focused element's when it's another real app than the
    /// frontmost one (a panel such as Spotlight or Raycast takes the keys without becoming frontmost).
    static func owner(_ pid: pid_t?, frontmost: NSRunningApplication?) -> NSRunningApplication? {
        guard let pid, pid != frontmost?.processIdentifier, let app = NSRunningApplication(processIdentifier: pid),
            app.bundleIdentifier != nil, app.activationPolicy != .prohibited
        else { return frontmost }
        return app
    }

    static func focusedWindow(pid: pid_t, element: AXUIElement?) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        if let window = self.element(attribute(app, kAXFocusedWindowAttribute)) { return window }
        return element.flatMap { self.element(attribute($0, kAXWindowAttribute)) }
    }

    /// The longest field whose whole value is ever copied as a fallback (Q3).
    static let wholeValueLimit = 200_000

    /// Up to three characters before the caret; "" at the very start.
    static func textBefore(_ location: Int, in element: AXUIElement, length: Int?) -> String? {
        guard location > 0 else { return location == 0 ? "" : nil }
        let start = max(0, location - 8)
        var text = string(element, location: start, length: location - start)
        if text == nil, let length, length <= compareLimit, let value = attribute(element, kAXValueAttribute) as? String {
            let units = Array(value.utf16)
            if location <= units.count { text = String(decoding: units[start..<location], as: UTF16.self) }
        }
        // The range may begin inside a surrogate pair: what's left of it is dropped.
        return text.map { String($0.drop { $0 == "\u{FFFD}" }.suffix(3)) }
    }

    static func selectedText(of element: AXUIElement, selection: FieldState.Selection, role: String?, length: Int?) -> String? {
        var text = attribute(element, kAXSelectedTextAttribute) as? String
        // The range fallback uses the app's own count, which in Chrome's rich text isn't the text's.
        if text == nil, !RichTextReader.countIsntTextIndex(element, role: role, length: length) {
            text = string(element, location: selection.location, length: selection.length)
        }
        guard let text, !text.isEmpty, text.utf16.count <= selectionLimit else { return nil }
        return text
    }

    static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"]
    static let fixedRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole, kAXSliderRole, kAXImageRole,
        kAXListRole, kAXOutlineRole, kAXTableRole, kAXRowRole, kAXBrowserRole, kAXWindowRole, kAXSheetRole, kAXToolbarRole,
        kAXTabGroupRole, kAXMenuItemRole, kAXMenuRole, kAXMenuBarRole, kAXMenuBarItemRole, kAXStaticTextRole, "AXLink",
        kAXDisclosureTriangleRole, kAXApplicationRole, "AXDockItem", kAXIncrementorRole, kAXColorWellRole,
        kAXProgressIndicatorRole, kAXScrollBarRole, kAXSplitterRole,
    ]

    /// Text roles are editable; buttons, lists and the like aren't; anything else is editable when
    /// its selected text can be set, or (Chromium) it sits in an editable region; else unknown.
    static func isEditable(_ element: AXUIElement, role: String?) -> Bool? {
        guard let role else { return nil }
        if textRoles.contains(role) { return true }
        if fixedRoles.contains(role) { return false }
        if settable(element, kAXSelectedTextAttribute) { return true }
        if attribute(element, "AXEditableAncestor") != nil { return true }
        return nil
    }

    static let browsers = [
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "com.brave.browser", "com.microsoft.edgemac",
        "com.vivaldi.vivaldi", "com.operasoftware.opera", "company.thebrowser.", "org.mozilla.firefox", "org.chromium.chromium",
        "app.zen-browser.zen", "com.kagi.kagimacos", "ai.perplexity.comet",
    ]

    static func isBrowser(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return browsers.contains { id.hasPrefix($0) }
    }

    /// The web page you're in: the outermost web area above the focused element (the page, not one
    /// of its frames); in a browser with focus elsewhere (the address bar), the first web area in
    /// the window, within a small budget. Web addresses only (not an Electron app's own files).
    static func pageURL(from element: AXUIElement?, window: AXUIElement?, isBrowser: Bool) -> String? {
        var found: String?
        var current = element
        for _ in 0..<40 {
            guard let node = current else { break }
            let values = attributes(node, [kAXRoleAttribute, kAXParentAttribute, kAXURLAttribute])
            let role = values[0] as? String
            if role == "AXWebArea", let url = webURL(values[2]) { found = url }
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            current = self.element(values[1])
        }
        if let found { return found }
        guard isBrowser, let window else { return nil }
        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var budget = 120
        let deadline = ProcessInfo.processInfo.systemUptime + 0.05
        while !queue.isEmpty, budget > 0, ProcessInfo.processInfo.systemUptime < deadline {
            let (node, depth) = queue.removeFirst()
            budget -= 1
            let values = attributes(node, [kAXRoleAttribute, kAXChildrenAttribute, kAXURLAttribute])
            if values[0] as? String == "AXWebArea" {
                if let url = webURL(values[2]) { return url }
                continue
            }
            guard depth < 12, let children = values[1] as? [AXUIElement] else { continue }
            queue += children.prefix(30).map { ($0, depth + 1) }
        }
        return nil
    }

    static func webURL(_ value: AnyObject?) -> String? {
        guard let address = (value as? URL)?.absoluteString ?? (value as? String),
            let scheme = URL(string: address)?.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return nil }
        return address.count <= urlLimit ? address : String(address.prefix(urlLimit))
    }

    /// Where a `limit`-long window of a `length`-long text starts: mostly before the caret (the end
    /// when it's unknown), inside the text.
    static func window(caret: Int?, length: Int, limit: Int) -> Int {
        let caret = min(max(caret ?? length, 0), length)
        return max(0, min(caret - limit * 3 / 4, length - limit))
    }

    /// Drops a broken surrogate left at either end by a cut range.
    static func trimmedEnds(_ text: String) -> String {
        var text = Substring(text)
        while text.first == "\u{FFFD}" { text = text.dropFirst() }
        while text.last == "\u{FFFD}" { text = text.dropLast() }
        return String(text)
    }

    // MARK: Accessibility calls

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    /// Several attributes in one round trip; nil for each one the element doesn't have.
    static func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject?] {
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
            let values = raw as? [AnyObject], values.count == names.count
        else { return names.map { _ in nil } }
        return values.map { value in
            if value is NSNull { return nil }
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(unsafeDowncast(value, to: AXValue.self)) == .axError { return nil }
            return value
        }
    }

    static func element(_ value: AnyObject?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    static func parameterized(_ element: AXUIElement, _ name: String, _ parameter: AnyObject) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &value) == .success else { return nil }
        return value
    }

    static func selection(_ value: AnyObject?) -> FieldState.Selection? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let range = unsafeDowncast(value, to: AXValue.self)
        var raw = CFRange()
        guard AXValueGetType(range) == .cfRange, AXValueGetValue(range, .cfRange, &raw) else { return nil }
        return FieldState.Selection(location: raw.location, length: raw.length)
    }

    static func string(_ element: AXUIElement, location: Int, length: Int) -> String? {
        var range = CFRange(location: location, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value) == .success
        else { return nil }
        return value as? String
    }

    static func settable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    /// The element belongs to Mindora itself.
    static func isOwnProcess(_ element: AXUIElement) -> Bool {
        pid(element) == ProcessInfo.processInfo.processIdentifier
    }

    static func pid(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid > 0 ? pid : nil
    }

    static func text(_ value: AnyObject?, limit: Int) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text.count <= limit ? text : String(text.prefix(limit))
    }
}
