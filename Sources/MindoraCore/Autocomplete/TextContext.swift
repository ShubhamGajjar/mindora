import Foundation

// MARK: - Geometry

/// A rectangle in screen points the way Accessibility gives it: the origin at the top left of the
/// main screen, y growing down.
public struct ScreenRect: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midY: Double { y + height / 2 }

    /// All four zero: what many apps answer when they have no rectangle.
    public var isZero: Bool { x == 0 && y == 0 && width == 0 && height == 0 }

    /// `other` lies inside, give or take `tolerance` points on each side.
    public func contains(_ other: ScreenRect, tolerance: Double = 0) -> Bool {
        other.minX >= minX - tolerance && other.maxX <= maxX + tolerance && other.minY >= minY - tolerance
            && other.maxY <= maxY + tolerance
    }

    /// They overlap or touch.
    public func intersects(_ other: ScreenRect) -> Bool {
        other.minX <= maxX && other.maxX >= minX && other.minY <= maxY && other.maxY >= minY
    }

    /// To the nearest half point, for comparing readings and for reports.
    public var rounded: ScreenRect {
        func half(_ value: Double) -> Double { (value * 2).rounded() / 2 }
        return ScreenRect(x: half(x), y: half(y), width: half(width), height: half(height))
    }
}

// MARK: - Caret

/// Where a caret rectangle came from.
public enum CaretMethod: String, Codable, Sendable, CaseIterable {
    /// `kAXSelectedTextRange` → `kAXBoundsForRangeParameterizedAttribute` at the caret.
    case native
    /// The same, for the character just before (or after) the caret, when the caret itself has no rectangle.
    case nativeAdjacent
    /// Chromium and WebKit: `AXSelectedTextMarkerRange` → `AXBoundsForTextMarkerRange`.
    case textMarker
    /// The same, for the character just before the caret.
    case textMarkerAdjacent
    /// No caret: only the field's frame.
    case elementFrame
    case none
}

/// The two ways of asking for a caret, in the order an app answers them best.
public enum CaretSource: String, Codable, Sendable, CaseIterable {
    case native
    case textMarker
}

/// The field's font, from the Accessibility attributed string, so ghost text can match it.
public struct FieldFont: Codable, Sendable, Equatable {
    /// PostScript name ("Helvetica-Bold").
    public var name: String?
    public var family: String?
    public var size: Double?

    public init(name: String? = nil, family: String? = nil, size: Double? = nil) {
        self.name = name
        self.family = family
        self.size = size
    }
}

// MARK: - Hints

/// Something about who or what you're writing to, from the window around the field.
public struct ContextHint: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Mail's To field.
        case recipient
        case cc
        case subject
        /// A chat's header: the person or group.
        case thread
        /// A Slack or Teams channel.
        case channel
        case workspace
    }

    public var kind: Kind
    public var value: String

    public init(_ kind: Kind, _ value: String) {
        self.kind = kind
        self.value = value
    }

    /// Hint values are kept short.
    public static let valueLimit = 200
}

// MARK: - Deny

/// Why autocomplete won't read or complete in the focused field.
public enum DenyReason: String, Codable, Sendable, CaseIterable {
    case noAccessibility
    /// Nothing readable has keyboard focus.
    case noFocus
    case noApp
    /// A password field, or secure keyboard entry: never read, never configurable.
    case secureField
    /// A button, list or other element that doesn't take text.
    case notEditable
    /// Turned off for this app in `autocomplete.apps`.
    case userDisabled
    case terminal
    case codeEditor
    case passwordManager
    case banking
    case remoteDesktop
    /// Mindora's own windows.
    case mindora
    /// Rich text whose caret can't be placed in its text (Chrome's count leaves out line breaks and
    /// objects, and the caret's paragraph couldn't be read): nothing is suggested rather than
    /// something built on the wrong text (R1).
    case caretUnknown
    /// A private browsing window (Safari Private, Chrome or Dia Incognito, Edge InPrivate): nothing
    /// in it is read, suggested or learned from.
    case privateWindow
}

/// Whether a browser window is a private one, from what its window chrome says: its title and the
/// labels of its toolbar (never the page). Chrome-based browsers end the title with "(Incognito)"
/// and show an "Incognito" button; Edge ends it with "(InPrivate)". Only those exact forms count
/// (review fix): a page titled "…private browsing…" or a bookmark folder named "Private" doesn't.
public enum PrivateBrowsing {
    /// Window-title endings, after the page's own title.
    static let titleSuffixes = ["(incognito)", "(inprivate)", "— private browsing", "- private browsing"]
    /// A whole window title that's only this: a private window's empty tab.
    static let wholeTitles: Set<String> = ["private browsing", "new incognito tab", "new inprivate tab"]
    /// The private-mode indicator's whole label.
    static let labels: Set<String> = ["incognito", "inprivate", "you're incognito", "private browsing"]

    public static func isPrivate(title: String?, chromeLabels: [String]) -> Bool {
        if let title = title?.trimmingCharacters(in: .whitespaces).lowercased(),
            titleSuffixes.contains(where: { title.hasSuffix($0) }) || wholeTitles.contains(title)
        {
            return true
        }
        return chromeLabels.contains { labels.contains($0.trimmingCharacters(in: .whitespaces).lowercased()) }
    }

    /// Whether a title alone settles it (the toolbar needn't be walked).
    public static func titleSaysPrivate(_ title: String?) -> Bool { isPrivate(title: title, chromeLabels: []) }
}

// MARK: - The context

/// The focused field as autocomplete sees it (M3.2): bounded text before and after the caret, where
/// the caret is and how far to trust that, and hints about the conversation. It stays in the app:
/// `summary` is what logs and the local API get.
public struct TextContext: Sendable, Equatable {
    public var bundleID: String?
    public var appName: String?
    /// The adapter that read it (`AppAdapter.id`).
    public var adapterID: String?
    public var windowTitle: String?
    /// A browser page's host, for per-site adapters (Gmail, Docs).
    public var host: String?
    public var role: String?
    public var subrole: String?
    /// The focused element's identity within its app: the same while focus stays in the field.
    public var fieldID: String?
    /// nil when Accessibility can't tell.
    public var isEditable: Bool?
    public var isSecure: Bool
    public var denied: DenyReason?

    /// Text before the caret (the selection's start), at most `ContextReadRequest.before` characters.
    public var before: String
    /// Text after the caret (after the selection), at most `ContextReadRequest.after` characters.
    public var after: String
    /// The field has more text than `before` shows.
    public var truncatedBefore: Bool
    public var truncatedAfter: Bool
    /// The caret in the field, in UTF-16 units.
    public var caretLocation: Int?
    public var selectionLength: Int
    /// The field's whole length, in UTF-16 units.
    public var fieldLength: Int?

    public var caret: ScreenRect?
    /// Letters typed that the app hasn't drawn yet, added to `before` by autocomplete's catch-up;
    /// `caret` stands before them, so a ghost moves right by their width. Empty for a real reading.
    public var undrawn = ""
    /// The app hadn't drawn everything typed or inserted when this was read, so `before` was
    /// completed by autocomplete's catch-up: the app's own positions (caret, selection) are stale,
    /// and changes go in as keystrokes at the real caret.
    public var behind = false
    public var caretMethod: CaretMethod
    public var trust: CaretTrust
    /// The field's own frame, for a mirror card when the caret isn't trusted.
    public var fieldFrame: ScreenRect?
    public var font: FieldFont?
    public var hints: [ContextHint]

    /// When it was read (seconds of system uptime) and how long that took.
    public var readAt: Double
    public var readMilliseconds: Double
    /// The conversation above a short field (R5b): the page's or window's text just above it, oldest
    /// first, bounded; nil when not asked for, not found, or not allowed. Never stored or logged.
    public var conversation: String? = nil
    /// The focused field's window, in screen coordinates: the bound for reading the screen above it.
    public var windowFrame: ScreenRect? = nil
    /// A browser's private window, whatever else refused it (or with private windows allowed): its
    /// website is never kept, not even in the recent list (review fix).
    public var isPrivateWindow = false
    /// The selected text, when a short one is selected (M3.11's synonyms); nil otherwise.
    public var selectedText: String? = nil

    public init(
        bundleID: String? = nil, appName: String? = nil, adapterID: String? = nil, windowTitle: String? = nil, host: String? = nil,
        role: String? = nil, subrole: String? = nil, fieldID: String? = nil, isEditable: Bool? = nil, isSecure: Bool = false,
        denied: DenyReason? = nil, before: String = "", after: String = "", truncatedBefore: Bool = false, truncatedAfter: Bool = false,
        caretLocation: Int? = nil, selectionLength: Int = 0, fieldLength: Int? = nil, caret: ScreenRect? = nil,
        caretMethod: CaretMethod = .none, trust: CaretTrust = .none, fieldFrame: ScreenRect? = nil, font: FieldFont? = nil,
        hints: [ContextHint] = [], readAt: Double = 0, readMilliseconds: Double = 0
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.adapterID = adapterID
        self.windowTitle = windowTitle
        self.host = host
        self.role = role
        self.subrole = subrole
        self.fieldID = fieldID
        self.isEditable = isEditable
        self.isSecure = isSecure
        self.denied = denied
        self.before = before
        self.after = after
        self.truncatedBefore = truncatedBefore
        self.truncatedAfter = truncatedAfter
        self.caretLocation = caretLocation
        self.selectionLength = selectionLength
        self.fieldLength = fieldLength
        self.caret = caret
        self.caretMethod = caretMethod
        self.trust = trust
        self.fieldFrame = fieldFrame
        self.font = font
        self.hints = hints
        self.readAt = readAt
        self.readMilliseconds = readMilliseconds
    }

    /// A suggestion may be offered here: allowed, not secure, editable as far as anyone can tell.
    public var canComplete: Bool { denied == nil && !isSecure && isEditable != false }

    /// The same field, text, caret and hints as `other`, whenever each was read.
    public func sameReading(as other: TextContext) -> Bool {
        var a = self
        var b = other
        a.readAt = 0
        a.readMilliseconds = 0
        b.readAt = 0
        b.readMilliseconds = 0
        a.caret = a.caret?.rounded
        b.caret = b.caret?.rounded
        return a == b
    }

    /// What logs and the local API may see: lengths, roles, rectangles and flags, never text.
    public var summary: Summary {
        Summary(
            bundleID: bundleID, adapter: adapterID, role: role, subrole: subrole, denied: denied, secure: isSecure, editable: isEditable,
            beforeLength: before.count, afterLength: after.count, truncatedBefore: truncatedBefore, truncatedAfter: truncatedAfter,
            selectionLength: selectionLength, fieldLength: fieldLength, caret: caret?.rounded, caretMethod: caretMethod,
            trust: trust.score, placement: trust.placement, fontSize: font?.size,
            hints: hints.map { HintSummary(kind: $0.kind, length: $0.value.count) },
            windowTitleLength: windowTitle?.count, readMilliseconds: (readMilliseconds * 10).rounded() / 10)
    }

    /// `TextContext` without its text.
    public struct Summary: Codable, Sendable, Equatable {
        public var bundleID: String?
        public var adapter: String?
        public var role: String?
        public var subrole: String?
        public var denied: DenyReason?
        public var secure: Bool
        public var editable: Bool?
        public var beforeLength: Int
        public var afterLength: Int
        public var truncatedBefore: Bool
        public var truncatedAfter: Bool
        public var selectionLength: Int
        public var fieldLength: Int?
        public var caret: ScreenRect?
        public var caretMethod: CaretMethod
        public var trust: Double
        public var placement: CaretTrust.Placement
        public var fontSize: Double?
        public var hints: [HintSummary]
        public var windowTitleLength: Int?
        public var readMilliseconds: Double
    }
}

/// A hint's kind and length, for reports.
public struct HintSummary: Codable, Sendable, Equatable {
    public var kind: ContextHint.Kind
    public var length: Int

    public init(kind: ContextHint.Kind, length: Int) {
        self.kind = kind
        self.length = length
    }
}

// MARK: - Reading request

/// What a reading may take: limits and the app policy, so the platform reads no text where it mustn't.
public struct ContextReadRequest: Sendable, Equatable {
    public var policy: AutocompletePolicy
    /// Characters before and after the caret (grapheme clusters, as you'd count them).
    public var before: Int
    public var after: Int
    /// The field's font (one more Accessibility call): wanted when ghost text is drawn.
    public var includeFont: Bool
    /// Recipient, subject and thread hints from the window (a bounded walk of its elements).
    public var includeHints: Bool
    /// Read this app's own focused element (by bundle ID), frontmost or not, and nothing of any
    /// other app; nil reads whatever has keyboard focus. For S2's checks against a test app.
    public var app: String?
    /// The conversation above the field too (R5b), when the field is short: a bounded walk back
    /// through the page's text, or the window's text above it.
    public var includeConversation: Bool

    public init(
        policy: AutocompletePolicy = AutocompletePolicy(), before: Int = 1500, after: Int = 300, includeFont: Bool = true,
        includeHints: Bool = true, app: String? = nil, includeConversation: Bool = false
    ) {
        self.policy = policy
        self.before = before
        self.after = after
        self.includeFont = includeFont
        self.includeHints = includeHints
        self.app = app
        self.includeConversation = includeConversation
    }

    /// From the `autocomplete` settings.
    public init(_ settings: MindoraConfig.Autocomplete, includeFont: Bool = true, includeHints: Bool = true, app: String? = nil) {
        self.init(
            policy: AutocompletePolicy(settings: settings), before: settings.before, after: settings.after, includeFont: includeFont,
            includeHints: includeHints, app: app)
    }
}

// MARK: - Windowing

/// Cuts the text around a caret down to the bounded before and after windows (M3.2).
public enum TextWindow {
    public struct Result: Sendable, Equatable {
        public var before: String
        public var after: String
        public var truncatedBefore: Bool
        public var truncatedAfter: Bool

        public init(before: String = "", after: String = "", truncatedBefore: Bool = false, truncatedAfter: Bool = false) {
            self.before = before
            self.after = after
            self.truncatedBefore = truncatedBefore
            self.truncatedAfter = truncatedAfter
        }

        public static let empty = Result()
    }

    /// How far back a cut may move to land on a word boundary.
    static let wordSlack = 40
    /// How far an anchored window's start may move to land on a line's start (R2).
    static let lineSlack = 200
    /// The grid an anchored window's start sits on, in UTF-16 units (R2): it moves a chunk at a time.
    public static let anchorChunk = 1_000

    /// Where a long field's window starts (R2): the last `chunk`-unit grid line at or before
    /// `caret - before`. It stays put while you type at the caret, so the engine's KV cache, which
    /// is kept from the prompt's start, stays valid; it moves on a chunk at a time.
    public static func anchor(caret: Int, before: Int, chunk: Int) -> Int {
        let back = caret - before
        guard back > 0, chunk > 0 else { return 0 }
        return back / chunk * chunk
    }

    /// - Parameters:
    ///   - text: the field's text, or a stretch of it that starts `offset` UTF-16 units into the field.
    ///   - caret: the selection's start in the field, in UTF-16 units; `selectionLength` units after it are skipped.
    ///   - before, after: the most characters (grapheme clusters) to keep on each side.
    ///   - fieldLength: the field's whole length, when known, to tell whether text follows the stretch.
    ///
    /// A cut that falls inside a word moves to the next space (within `wordSlack` characters), so the
    /// model never sees half a word at either end. A broken surrogate pair at a cut is dropped.
    /// - Parameter anchored: the stretch starts at an `anchor` (R2): everything from there is kept (up
    ///   to `before` characters), its start moved forward to a line's start within `lineSlack`
    ///   characters, else a word's, instead of `before` characters counted back from the caret.
    public static func make(
        text: String, offset: Int = 0, caret: Int, selectionLength: Int = 0, before: Int, after: Int, fieldLength: Int? = nil,
        anchored: Bool = false
    ) -> Result {
        let units = Array(text.utf16)
        let start = min(max(caret - offset, 0), units.count)
        // Clamped first (Q2): an app can report a length of NSNotFound, and the sum would overflow.
        let end = min(start + min(max(selectionLength, 0), units.count), units.count)
        var head = trimBroken(String(decoding: units[..<start], as: UTF16.self), leading: true)
        var tail = trimBroken(String(decoding: units[end...], as: UTF16.self), leading: false)
        var truncatedBefore = offset > 0
        var truncatedAfter = fieldLength.map { offset + units.count < $0 } ?? false
        // A stretch that starts mid-field may start mid-word: nothing says otherwise.
        var headCutInWord = truncatedBefore && !(head.first?.isWhitespace ?? true)
        var tailCutInWord = truncatedAfter && !(tail.last?.isWhitespace ?? true)

        let beforeLimit = max(before, 0)
        if head.count > beforeLimit {
            let kept = head.suffix(beforeLimit)
            let dropped = head[..<kept.startIndex].last
            headCutInWord = !(dropped?.isWhitespace ?? true) && !(kept.first?.isWhitespace ?? true)
            head = String(kept)
            truncatedBefore = true
        }
        if anchored, truncatedBefore, let line = head.prefix(lineSlack).firstIndex(where: \.isNewline) {
            // A line's start: the window begins with a whole line, and stays begun there.
            head = String(head[head.index(after: line)...])
        } else if headCutInWord, let space = head.prefix(wordSlack).firstIndex(where: \.isWhitespace) {
            head = String(head[head.index(after: space)...])
        }

        let afterLimit = max(after, 0)
        if tail.count > afterLimit {
            let kept = tail.prefix(afterLimit)
            let dropped = tail[kept.endIndex...].first
            tailCutInWord = !(dropped?.isWhitespace ?? true) && !(kept.last?.isWhitespace ?? true)
            tail = String(kept)
            truncatedAfter = true
        }
        if tailCutInWord, let space = tail.suffix(wordSlack).lastIndex(where: \.isWhitespace) {
            tail = String(tail[..<space])
        }
        return Result(before: head, after: tail, truncatedBefore: truncatedBefore, truncatedAfter: truncatedAfter)
    }

    /// Drops U+FFFD left at the outer end by a range that cut a surrogate pair.
    private static func trimBroken(_ text: String, leading: Bool) -> String {
        var text = Substring(text)
        if leading {
            while text.first == "\u{FFFD}" { text = text.dropFirst() }
        } else {
            while text.last == "\u{FFFD}" { text = text.dropLast() }
        }
        return String(text)
    }
}

extension TextContext {
    /// Rich-text editors in web and Electron apps keep a space you just typed as a no-break space
    /// (U+00A0) until more text follows it. Read as it is, a suggestion's plain space never matched it,
    /// so the suggestion was dropped and asked for again after every word, and the model's prompt
    /// ended in a character it doesn't expect. One scalar for one, so every count stays the same.
    public static func plainSpaces(_ text: String) -> String {
        guard text.unicodeScalars.contains("\u{00A0}") else { return text }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.lazy.map { $0 == "\u{00A0}" ? " " : $0 })
        return String(scalars)
    }

    /// The same reading with no-break spaces read as spaces.
    public func withPlainSpaces() -> TextContext {
        var copy = self
        copy.before = Self.plainSpaces(before)
        copy.after = Self.plainSpaces(after)
        copy.conversation = conversation.map(Self.plainSpaces)
        return copy
    }
}

/// The conversation above a field (R5b): when it's worth reading, and how it's cleaned.
public enum ConversationContext {
    /// A field longer than this is a document, which is its own context.
    public static let shortField = 600
    /// The most characters kept, the newest.
    public static let limit = 1_200
    /// How long a reading of it stays fresh before a pause reads it again.
    public static let freshFor = 10.0

    /// Less than this through Accessibility (a window title, a header) and the screen is read too.
    public static let enough = 40

    /// How far above the field the screen is read (R5b's OCR fallback), at most.
    public static let ocrHeight = 600.0

    /// The screen region read when Accessibility gives no conversation: above the field, a little
    /// wider than it, and never outside its own window (another app's window there isn't read).
    public static func ocrRegion(field: ScreenRect?, window: ScreenRect?) -> ScreenRect? {
        guard let field, let window, field.width > 0, field.height > 0 else { return nil }
        let left = max(window.x, field.x - 40)
        let right = min(window.x + window.width, field.x + field.width + 40)
        let top = max(window.y, field.y - ocrHeight)
        let bottom = min(field.y, window.y + window.height)
        guard right - left >= 60, bottom - top >= 30 else { return nil }
        return ScreenRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Whether a field is short enough (a compose box) for the text above it to matter.
    public static func wanted(for context: TextContext) -> Bool {
        let length = context.fieldLength ?? (context.before.utf16.count + context.after.utf16.count)
        return length <= shortField
    }

    /// Lines joined, blank runs and stray one-letter lines (icons, buttons) dropped, whitespace
    /// collapsed, and the newest `limit` characters kept, cut at a line or word.
    public static func cleaned(_ lines: [String]) -> String? {
        let kept = lines.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { $0.count > 2 }
        guard !kept.isEmpty else { return nil }
        var text = kept.joined(separator: "\n")
        if text.count > limit {
            text = String(text.suffix(limit))
            if let cut = text.firstIndex(where: { $0 == "\n" }) ?? text.firstIndex(of: " ") { text = String(text[text.index(after: cut)...]) }
        }
        return text.isEmpty ? nil : text
    }
}

/// Synonyms for a selected word (M3.11 labs), asked of the autocomplete model with a few examples.
public enum Synonyms {
    /// The most characters, and words, a selection may have to be offered synonyms.
    public static let maxCharacters = 40
    public static let maxWords = 3

    /// The selection, trimmed, when it's a word or short phrase worth offering synonyms for.
    public static func target(_ selected: String?) -> String? {
        guard let text = selected?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= maxCharacters,
            !text.contains(where: \.isNewline)
        else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count <= maxWords, text.contains(where: \.isLetter) else { return nil }
        return text
    }

    /// The prompt a base model continues with a comma-separated list.
    public static func prompt(for word: String) -> String {
        "Synonyms for \"happy\": glad, cheerful, joyful, content\nSynonyms for \"big\": large, huge, sizable, vast\n"
            + "Synonyms for \"\(word)\":"
    }

    /// The list in the model's reply: comma separated, trimmed, without the word itself or repeats,
    /// in the selection's capitals ("Quick" → "Fast"), up to `limit`.
    public static func parse(_ reply: String, for word: String, limit: Int = 5) -> [String] {
        let line = reply.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var seen: Set<String> = [word.lowercased()]
        let capitalized = word.first?.isUppercase == true
        return line.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) }
            .filter { !$0.isEmpty && $0.count <= maxCharacters * 2 && seen.insert($0.lowercased()).inserted }
            .prefix(limit)
            .map { capitalized ? $0.prefix(1).uppercased() + $0.dropFirst() : $0 }
    }
}
