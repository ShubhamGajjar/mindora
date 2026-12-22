import Foundation

// What the S2 spike's local API methods return. No field's text is ever in here: lengths, roles,
// rectangles, bundle IDs, timings and flags only, so the reports can be printed and pasted.

/// `autocomplete.probe`: one detailed reading of the frontmost app's focused field.
public struct CaretProbeReport: Codable, Sendable, Equatable {
    /// One caret method's try.
    public struct Attempt: Codable, Sendable, Equatable {
        public var method: CaretMethod
        public var rect: ScreenRect?
        public var milliseconds: Double
        /// The Accessibility error's name when it failed ("attributeUnsupported").
        public var error: String?
        /// What was done to the answer ("line from neighbour").
        public var note: String?

        public init(method: CaretMethod, rect: ScreenRect? = nil, milliseconds: Double, error: String? = nil, note: String? = nil) {
            self.method = method
            self.rect = rect
            self.milliseconds = milliseconds
            self.error = error
            self.note = note
        }
    }

    /// Milliseconds per step.
    public struct Timings: Codable, Sendable, Equatable {
        public var focus = 0.0
        public var attributes = 0.0
        public var text = 0.0
        public var caret = 0.0
        public var font = 0.0
        public var hints = 0.0
        public var total = 0.0

        public init() {}
    }

    public var accessibilityTrusted: Bool
    public var bundleID: String?
    public var appName: String?
    public var adapter: String?
    /// "allow", or why not (`DenyReason`).
    public var policy: String
    /// The app embeds Electron (or its adapter says it's Chromium inside).
    public var electron: Bool
    /// What setting `AXManualAccessibility` did: "set", "failed (…)", or nil when not needed.
    public var manualAccessibility: String?
    public var role: String?
    public var subrole: String?
    public var secure: Bool
    /// Secure event input held by this app (a password prompt, a terminal's Secure Keyboard Entry).
    public var secureEventInput: Bool
    public var editable: Bool?
    public var inBrowser: Bool
    public var fieldLength: Int?
    public var selectionLocation: Int?
    public var selectionLength: Int?
    /// Characters the context reader would keep before and after the caret.
    public var beforeLength: Int
    public var afterLength: Int
    /// The caret the reader would use, and how it got it.
    public var caret: ScreenRect?
    public var caretMethod: CaretMethod
    /// Every method tried, in order.
    public var attempts: [Attempt]
    public var elementFrame: ScreenRect?
    public var windowFrame: ScreenRect?
    public var trust: CaretTrust
    public var font: FieldFont?
    public var hints: [HintSummary]
    public var windowTitleLength: Int?
    public var timings: Timings
    public var note: String?
    /// How a text area's text was read (R1): "plain", "agreed", "paragraphs" or "unknown".
    public var richText: String?
    /// Paragraphs walked back for the text before the caret ("paragraphs" only).
    public var paragraphUnits: Int?

    public init(
        accessibilityTrusted: Bool, bundleID: String? = nil, appName: String? = nil, adapter: String? = nil, policy: String = "allow",
        electron: Bool = false, manualAccessibility: String? = nil, role: String? = nil, subrole: String? = nil, secure: Bool = false,
        secureEventInput: Bool = false, editable: Bool? = nil, inBrowser: Bool = false, fieldLength: Int? = nil,
        selectionLocation: Int? = nil, selectionLength: Int? = nil, beforeLength: Int = 0, afterLength: Int = 0, caret: ScreenRect? = nil,
        caretMethod: CaretMethod = .none, attempts: [Attempt] = [], elementFrame: ScreenRect? = nil, windowFrame: ScreenRect? = nil,
        trust: CaretTrust = .none, font: FieldFont? = nil, hints: [HintSummary] = [], windowTitleLength: Int? = nil,
        timings: Timings = Timings(), note: String? = nil, richText: String? = nil, paragraphUnits: Int? = nil
    ) {
        self.accessibilityTrusted = accessibilityTrusted
        self.bundleID = bundleID
        self.appName = appName
        self.adapter = adapter
        self.policy = policy
        self.electron = electron
        self.manualAccessibility = manualAccessibility
        self.role = role
        self.subrole = subrole
        self.secure = secure
        self.secureEventInput = secureEventInput
        self.editable = editable
        self.inBrowser = inBrowser
        self.fieldLength = fieldLength
        self.selectionLocation = selectionLocation
        self.selectionLength = selectionLength
        self.beforeLength = beforeLength
        self.afterLength = afterLength
        self.caret = caret
        self.caretMethod = caretMethod
        self.attempts = attempts
        self.elementFrame = elementFrame
        self.windowFrame = windowFrame
        self.trust = trust
        self.font = font
        self.hints = hints
        self.windowTitleLength = windowTitleLength
        self.timings = timings
        self.note = note
        self.richText = richText
        self.paragraphUnits = paragraphUnits
    }
}

/// A field's identity, length and caret, without its text: enough to tell whether a key reached it.
public struct FieldFingerprint: Codable, Sendable, Equatable {
    public var bundleID: String?
    public var fieldID: String?
    public var role: String?
    public var length: Int?
    public var selectionLocation: Int?
    public var selectionLength: Int?

    public init(
        bundleID: String? = nil, fieldID: String? = nil, role: String? = nil, length: Int? = nil, selectionLocation: Int? = nil,
        selectionLength: Int? = nil
    ) {
        self.bundleID = bundleID
        self.fieldID = fieldID
        self.role = role
        self.length = length
        self.selectionLocation = selectionLocation
        self.selectionLength = selectionLength
    }

    /// Whether anything about the field changed between two readings: the text's length, the
    /// caret, or which element has focus. Nil when either reading is missing.
    public static func changed(_ before: FieldFingerprint?, _ after: FieldFingerprint?) -> Bool? {
        guard let before, let after else { return nil }
        return before != after
    }
}

/// `autocomplete.tabtest`: what a consuming Tab tap caught while it was armed.
public struct TabTestReport: Codable, Sendable, Equatable {
    public var armed = false
    public var seconds: Double
    /// Plain Tab key-downs swallowed (auto-repeats included).
    public var caught = 0
    /// ⌥Tab key-downs let through, as a real Tab.
    public var optionTabPassed = 0
    /// ⇧Tab, ⌘Tab and ⌃Tab key-downs let through.
    public var otherTabPassed = 0
    /// Other key-downs seen meanwhile (counted only).
    public var otherKeys = 0
    /// Mindora pressed the keys itself (`press`).
    public var pressed: Bool
    public var bundleID: String?
    public var fieldBefore: FieldFingerprint?
    /// After the plain Tabs (with `press`), or at the end.
    public var fieldAfterTabs: FieldFingerprint?
    /// After the ⌥Tab (with `press`).
    public var fieldAfterOptionTab: FieldFingerprint?
    /// Whether the app got the swallowed Tabs; nil when that can't be told (nothing caught, or
    /// other keys pressed meanwhile).
    public var appReceivedTabs: Bool?
    /// Whether the ⌥Tab reached the app (with `press`).
    public var optionTabReachedApp: Bool?
    /// The tap was removed at the end.
    public var disarmed = false
    public var error: String?

    public init(seconds: Double, pressed: Bool) {
        self.seconds = seconds
        self.pressed = pressed
    }

    /// Fills in `appReceivedTabs` and `optionTabReachedApp` from the counts and readings. Without
    /// `press`, a field that changed tells something only when nothing but plain Tabs was pressed.
    public mutating func evaluate() {
        guard caught > 0 else {
            appReceivedTabs = nil
            optionTabReachedApp = pressed && optionTabPassed > 0 ? FieldFingerprint.changed(fieldAfterTabs, fieldAfterOptionTab) : nil
            return
        }
        if pressed {
            appReceivedTabs = FieldFingerprint.changed(fieldBefore, fieldAfterTabs)
            optionTabReachedApp = optionTabPassed > 0 ? FieldFingerprint.changed(fieldAfterTabs, fieldAfterOptionTab) : nil
        } else {
            let onlyTabs = otherKeys == 0 && optionTabPassed == 0 && otherTabPassed == 0
            appReceivedTabs = onlyTabs ? FieldFingerprint.changed(fieldBefore, fieldAfterTabs) : nil
            optionTabReachedApp = nil
        }
    }
}

/// `autocomplete.overlay`: where the ghost text went.
public struct OverlayReport: Codable, Sendable, Equatable {
    public var shown: Bool
    public var bundleID: String?
    /// The rectangle the text was put after: the caret, or the field's frame for a mirror.
    public var anchor: ScreenRect?
    public var caretMethod: CaretMethod
    public var trust: CaretTrust
    public var fontSize: Double?
    public var seconds: Double
    public var reason: String?

    public init(
        shown: Bool, bundleID: String? = nil, anchor: ScreenRect? = nil, caretMethod: CaretMethod = .none, trust: CaretTrust = .none,
        fontSize: Double? = nil, seconds: Double, reason: String? = nil
    ) {
        self.shown = shown
        self.bundleID = bundleID
        self.anchor = anchor
        self.caretMethod = caretMethod
        self.trust = trust
        self.fontSize = fontSize
        self.seconds = seconds
        self.reason = reason
    }
}
