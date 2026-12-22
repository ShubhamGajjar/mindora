import Foundation

/// How far a caret rectangle can be trusted, and so where a suggestion goes (PLAN.md §8): inline
/// ghost text at the caret, or a mirror card by the field when the rectangle may be wrong.
public struct CaretTrust: Codable, Sendable, Equatable {
    public enum Placement: String, Codable, Sendable {
        /// Ghost text right after the caret.
        case inline
        /// A card next to the field (or the doubtful caret), showing the suggestion.
        case mirror
        /// Nothing to anchor to.
        case hidden
    }

    /// 0…1.
    public var score: Double
    public var placement: Placement
    /// Short codes for what lowered the score ("outside-field", "off-screen"…), for the S2 matrix.
    public var reasons: [String]

    public init(score: Double, placement: Placement, reasons: [String] = []) {
        self.score = score
        self.placement = placement
        self.reasons = reasons
    }

    public static let none = CaretTrust(score: 0, placement: .hidden, reasons: ["no-rect"])

    /// At or above this, ghost text goes inline.
    public static let inlineThreshold = 0.7
}

/// What a caret reading is judged on.
public struct CaretEvidence: Sendable, Equatable {
    public var method: CaretMethod
    public var rect: ScreenRect?
    /// The focused field's frame.
    public var field: ScreenRect?
    /// Its window's frame.
    public var window: ScreenRect?
    /// The displays' frames, in the same coordinates.
    public var screens: [ScreenRect]
    public var selectionLength: Int
    /// The app adapter's own confidence in its carets (Google Docs draws on a canvas: lower).
    public var reliability: Double
    /// The caret last time in the same field, to catch a rectangle that suddenly jumps in size.
    public var previous: ScreenRect?
    /// The adapter or your settings allow inline ghost text in this app.
    public var inlineAllowed: Bool

    public init(
        method: CaretMethod, rect: ScreenRect?, field: ScreenRect? = nil, window: ScreenRect? = nil, screens: [ScreenRect] = [],
        selectionLength: Int = 0, reliability: Double = 1, previous: ScreenRect? = nil, inlineAllowed: Bool = true
    ) {
        self.method = method
        self.rect = rect
        self.field = field
        self.window = window
        self.screens = screens
        self.selectionLength = selectionLength
        self.reliability = reliability
        self.previous = previous
        self.inlineAllowed = inlineAllowed
    }
}

extension CaretTrust {
    /// Points a caret may poke outside its field or window (borders, insets, rounding).
    static let tolerance = 8.0
    /// A caret taller than this is a whole field or a page, not a line.
    static let maxHeight = 200.0
    static let minHeight = 6.0

    /// A collapsed caret is a thin line, at most a character wide (some apps answer the next
    /// character's box). Anything wider is a line, a field or a page (S2: Chrome answers a
    /// contenteditable's whole frame for its caret).
    public static func isCaretShaped(_ rect: ScreenRect, selectionLength: Int) -> Bool {
        selectionLength > 0 || rect.width <= max(24, rect.height * 1.5)
    }

    /// The base each method starts from: the caret's own rectangle beats a neighbour's, the
    /// documented call beats the undocumented one, and a field frame is only somewhere near.
    static func base(_ method: CaretMethod) -> Double {
        switch method {
        case .native: 0.95
        case .textMarker: 0.9
        case .nativeAdjacent: 0.82
        case .textMarkerAdjacent: 0.78
        case .elementFrame: 0.2
        case .none: 0
        }
    }

    /// Scores a caret reading. Every doubt multiplies the score down; inline needs
    /// `inlineThreshold` and the adapter's leave.
    public static func evaluate(_ evidence: CaretEvidence) -> CaretTrust {
        guard let rect = evidence.rect, evidence.method != .none, evidence.method != .elementFrame else {
            if evidence.field != nil {
                return CaretTrust(score: base(.elementFrame), placement: .mirror, reasons: ["field-only"])
            }
            return .none
        }
        var reasons: [String] = []
        var score = base(evidence.method)
        func doubt(_ factor: Double, _ reason: String) {
            score *= factor
            reasons.append(reason)
        }

        let collapsedMethod = evidence.method == .native || evidence.method == .textMarker
        let notCaret: String? =
            if rect.isZero { "zero-rect" }
            else if rect.height <= 0 || rect.height > maxHeight { "bad-height" }
            else if collapsedMethod, !isCaretShaped(rect, selectionLength: evidence.selectionLength) { "not-a-caret" }
            else { nil }
        if let notCaret {
            // The field (if any) is the only anchor.
            return CaretTrust(score: 0, placement: evidence.field == nil ? .hidden : .mirror, reasons: [notCaret])
        }
        if rect.x == 0 && rect.y == 0 { doubt(0.2, "at-origin") }
        if rect.height < minHeight { doubt(0.5, "tiny") }
        if collapsedMethod, evidence.selectionLength == 0, rect.width > 4 { doubt(0.85, "wide") }
        if let field = evidence.field, field.width > 0, field.height > 0, !field.contains(rect, tolerance: tolerance) {
            doubt(0.4, "outside-field")
        }
        if let window = evidence.window, window.width > 0, window.height > 0, !window.contains(rect, tolerance: tolerance) {
            doubt(0.3, "outside-window")
        }
        if !evidence.screens.isEmpty, !evidence.screens.contains(where: { $0.intersects(rect) }) { doubt(0.1, "off-screen") }
        if evidence.selectionLength > 0 { doubt(0.9, "selection") }
        if let previous = evidence.previous, previous.height > 0,
            abs(previous.height - rect.height) > max(4, rect.height / 2)
        {
            doubt(0.8, "height-jump")
        }
        let reliability = min(max(evidence.reliability, 0), 1)
        if reliability < 1 { doubt(reliability, "app") }

        score = (min(max(score, 0), 1) * 1000).rounded() / 1000
        let inline = score >= inlineThreshold && evidence.inlineAllowed
        if !evidence.inlineAllowed { reasons.append("inline-off") }
        return CaretTrust(score: score, placement: inline ? .inline : .mirror, reasons: reasons)
    }
}
