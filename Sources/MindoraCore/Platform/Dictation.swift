import Foundation

// MARK: - Hotkey

/// What starts dictation (M2.1): a modifier on its own, a key with modifiers, or a mouse button.
public struct Hotkey: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// A modifier pressed and released on its own (Right ⌥). Its events are never swallowed.
        case modifier
        /// A key, with `modifiers` held (⌃⌥Space). Consumed.
        case key
        /// A mouse button (3 and up: middle and side buttons). Consumed.
        case mouse
    }

    public var kind: Kind
    /// The virtual key code (modifier keys have their own: 61 Right ⌥, 54 Right ⌘, 63 Fn…), or
    /// the mouse button number (2 = middle in CGEvent's counting, 3 and 4 the side buttons).
    public var code: Int
    /// For `.key`: the modifiers that must be held, as `Hotkey.Modifiers` bits.
    public var modifiers: Modifiers

    public init(kind: Kind, code: Int, modifiers: Modifiers = []) {
        self.kind = kind
        self.code = code
        self.modifiers = modifiers
    }

    /// The default: Right Option, tapped or held.
    public static let rightOption = Hotkey(kind: .modifier, code: 61)

    /// Device-independent modifier bits, the same values as `CGEventFlags`' masks.
    public struct Modifiers: OptionSet, Codable, Sendable, Hashable {
        public let rawValue: UInt64
        public init(rawValue: UInt64) { self.rawValue = rawValue }

        public static let shift = Modifiers(rawValue: 0x0002_0000)
        public static let control = Modifiers(rawValue: 0x0004_0000)
        public static let option = Modifiers(rawValue: 0x0008_0000)
        public static let command = Modifiers(rawValue: 0x0010_0000)
        public static let function = Modifiers(rawValue: 0x0080_0000)

        /// "⌃⌥⇧⌘", in Apple's order.
        public var symbols: String {
            (contains(.function) ? "fn " : "") + (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "")
                + (contains(.shift) ? "⇧" : "") + (contains(.command) ? "⌘" : "")
        }
    }

    /// Modifier keys by code: name, symbol, and the flag that's set while it's down.
    public static let modifierKeys: [Int: (name: String, symbol: String, flag: Modifiers)] = [
        54: ("Right Command", "Right ⌘", .command), 55: ("Left Command", "Left ⌘", .command),
        56: ("Left Shift", "Left ⇧", .shift), 60: ("Right Shift", "Right ⇧", .shift),
        58: ("Left Option", "Left ⌥", .option), 61: ("Right Option", "Right ⌥", .option),
        59: ("Left Control", "Left ⌃", .control), 62: ("Right Control", "Right ⌃", .control),
        63: ("Fn (🌐)", "Fn", .function),
    ]

    /// Names for keys that aren't letters or digits.
    static let keyNames: [Int: String] = [
        49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 53: "Esc", 50: "`", 27: "-", 24: "=", 33: "[", 30: "]",
        41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 42: "\\",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M",
        45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
    ]

    /// How it's shown in Settings: "Right ⌥", "⌃⌥Space", "Mouse button 4".
    public var label: String {
        switch kind {
        case .modifier: Self.modifierKeys[code]?.symbol ?? "Key \(code)"
        case .key: modifiers.symbols + (Self.keyNames[code] ?? "Key \(code)")
        case .mouse: "Mouse button \(code + 1)"
        }
    }
}

/// What the hotkey monitor reports. Times are seconds on a monotonic clock.
public enum HotkeyEvent: Sendable, Equatable {
    /// The hotkey went down (a key's auto-repeat isn't reported again).
    case pressed(at: Double)
    case released(at: Double)
    /// Another key or a click while a modifier hotkey was down: it was a shortcut, not dictation.
    case otherInput(at: Double)
    /// Esc while capture is on (consumed).
    case escape(at: Double)
}

/// Watches for the hotkey system-wide. On macOS: a `CGEventTap` on its own thread.
public protocol HotkeyMonitoring: AnyObject, Sendable {
    /// Starts watching for `hotkey`, replacing any earlier one. Throws when the tap can't be made
    /// (Accessibility not granted).
    func start(_ hotkey: Hotkey) throws -> AsyncStream<HotkeyEvent>
    /// While on, Esc is consumed and reported as `.escape`; only during a dictation.
    func setEscapeCapture(_ on: Bool)
    func stop()
}

// MARK: - Insertion

public enum InsertionMethod: String, Codable, Sendable, CaseIterable {
    /// The focused element's selected text, set through Accessibility.
    case accessibility
    /// The clipboard and ⌘V, with your clipboard put back after.
    case paste
    /// Unicode key events.
    case keystrokes

    public var label: String {
        switch self {
        case .accessibility: "Accessibility"
        case .paste: "Paste"
        case .keystrokes: "Typing"
        }
    }
}

/// Where text would go: the frontmost app and what its focused field says about the caret.
public struct InsertionTarget: Sendable, Equatable {
    public var bundleID: String?
    public var appName: String?
    /// A password field: Mindora never types into one.
    public var isSecure: Bool
    /// Up to a few characters just before the caret, when the field shares them (for spacing).
    public var textBeforeCaret: String?
    /// Text is selected, so the insertion replaces it.
    public var hasSelection: Bool
    /// Something editable has focus, as far as Accessibility can tell (nil: it can't tell).
    public var isEditable: Bool?
    /// The selected text, when there is a selection the field shares (command mode works on it; M2.2).
    public var selectedText: String?
    /// The focused window's title, for context and per-app styles (M2.2).
    public var windowTitle: String?
    /// In a browser, the focused page's address (AXURL of its web area), for per-site styles (M2.2).
    public var url: String?

    public init(
        bundleID: String? = nil, appName: String? = nil, isSecure: Bool = false, textBeforeCaret: String? = nil,
        hasSelection: Bool = false, isEditable: Bool? = nil, selectedText: String? = nil, windowTitle: String? = nil,
        url: String? = nil
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.isSecure = isSecure
        self.textBeforeCaret = textBeforeCaret
        self.hasSelection = hasSelection
        self.isEditable = isEditable
        self.selectedText = selectedText
        self.windowTitle = windowTitle
        self.url = url
    }
}

public enum InsertionOutcome: Sendable, Equatable {
    /// In. `verified` when it was read back from the field.
    case inserted(InsertionMethod, verified: Bool)
    /// That method didn't work here; the reason, for the log.
    case failed(String)
}

/// Puts text where you're typing. On macOS: Accessibility, the clipboard, or key events.
public protocol TextInserting: Sendable {
    /// What has focus now.
    func target() async -> InsertionTarget
    /// Inserts `text` at the caret (replacing a selection) with `method`. `.failed` lets the caller
    /// try the next method; it must leave the field and the clipboard as they were.
    func insert(_ text: String, using method: InsertionMethod, into target: InsertionTarget) async -> InsertionOutcome
    /// Puts `text` on the clipboard for you to paste (the last resort, and for password fields).
    func copyToClipboard(_ text: String) async
    /// The same, marked concealed when `concealed` (org.nspasteboard.ConcealedType) so clipboard
    /// managers don't keep it. A requirement, so the platform's version is the one called.
    func copyToClipboard(_ text: String, concealed: Bool) async
    /// The focused field's whole text now (bounded, e.g. the last 4,000 characters), when
    /// Accessibility shares it; for learning from your corrections after a dictation (M2.3).
    func fieldText() async -> String?
    /// Text copied to the clipboard in the last `seconds`, for context (M2.2); nil otherwise.
    func recentClipboard(within seconds: Double) async -> String?
}

extension TextInserting {
    /// The clipboard, marked concealed (org.nspasteboard.ConcealedType) so clipboard managers
    /// don't keep it: for text dictated into a password field.
    public func copyToClipboard(_ text: String, concealed: Bool) async { await copyToClipboard(text) }
    public func fieldText() async -> String? { nil }
    public func recentClipboard(within seconds: Double) async -> String? { nil }
}

// MARK: - Speech

/// Text from a dictation as it's spoken.
public struct DictationText: Sendable, Equatable {
    public var text: String
    /// The last value of a dictation: the final text, after the audio ended.
    public var isFinal: Bool

    public init(text: String, isFinal: Bool) {
        self.text = text
        self.isFinal = isFinal
    }
}

/// Streaming speech-to-text for one dictation. On macOS: the live recognizers (Parakeet Unified or
/// Nemotron) kept warm for dictation.
public protocol DictationRecognizing: Sendable {
    /// Loads the model for `language` ahead of time, so the first dictation doesn't wait.
    func prepare(language: String, customWords: [String]) async throws
    /// Text so far while `audio` flows (the whole stream is one utterance), then exactly one
    /// final value after `audio` ends. A model that can't load ends the stream with a final empty text.
    func recognize(_ audio: AsyncStream<AudioChunk>, language: String, customWords: [String]) -> AsyncStream<DictationText>
    /// The same, with this dictation's own word list (MQ2): `words` is asked for once, as the
    /// recognizer starts (names in the window, in what was just copied), and replaces `customWords`
    /// when it gives any. Dictation's strict thresholds apply.
    func recognize(
        _ audio: AsyncStream<AudioChunk>, language: String, customWords: [String], words: @escaping @Sendable () async -> [String]
    ) -> AsyncStream<DictationText>
}

extension DictationRecognizing {
    public func recognize(
        _ audio: AsyncStream<AudioChunk>, language: String, customWords: [String], words: @escaping @Sendable () async -> [String]
    ) -> AsyncStream<DictationText> {
        recognize(audio, language: language, customWords: customWords)
    }
}
