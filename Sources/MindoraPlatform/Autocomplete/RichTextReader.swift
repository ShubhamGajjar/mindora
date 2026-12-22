import ApplicationServices
import Foundation
import MindoraCore

/// How a text area's text was read (R1, `docs/specs/R1.md`).
enum RichTextReading: Equatable {
    /// Not rich text (no text markers): the value around the selection, as always.
    case plain
    /// Rich text whose counts agree (one block, `<br>` lines, WebKit): the value around the caret,
    /// checked against the caret's paragraph up to the caret, which also tells a line's start the
    /// value can't show (a caret on an empty line reads as the end of the line above).
    case agreed(paragraphBefore: String?)
    /// Rich text whose counts differ (Chrome with blocks): read from text markers by paragraphs.
    case paragraphs(before: String, after: String, truncatedBefore: Bool, units: Int)
    /// The counts differ and the caret's paragraph can't be read: where the caret is isn't known.
    case unknown

    /// For reports: the path's name.
    var name: String {
        switch self {
        case .plain: "plain"
        case .agreed: "agreed"
        case .paragraphs: "paragraphs"
        case .unknown: "unknown"
        }
    }
}

/// The caret's paragraph up to the caret, for dictation's spacing and a spelling fix.
enum CaretParagraph: Equatable {
    /// Not rich text, or rich text whose counts agree: the app's own count indexes its text.
    case notRichText
    case text(String)
    /// Rich text whose count doesn't index its text, and the paragraph couldn't be read: nothing may
    /// be done at a position worked out from the app's count.
    case unknown
}

/// Reads rich text through its text markers, by paragraphs (R1). Chrome counts its caret without
/// the line breaks between blocks or its embedded objects, so its offsets can't index its value;
/// the caret's own marker can. Only ever called after the deny check, and never for a secure field.
enum RichTextReader {
    /// How long one reading's walk back may take in all.
    static let walkBudget = 0.03
    /// The most paragraphs walked back for one reading.
    static let unitLimit = 400
    /// How far past the budget the earlier text may grow before its oldest paragraph goes.
    static let windowSlack = 1_000

    /// The field's two counts, and where its text starts in marker terms.
    struct Counts {
        /// The marker count isn't the field's length (or can't be read): Chrome's blocks or objects.
        var differ: Bool
        /// The field's first marker, for measuring how far into the field a paragraph starts.
        var fieldStart: AXTextMarker?
    }

    /// The caret's marker, for a text area with an empty selection that answers text markers.
    static func caretMarker(_ element: AXUIElement) -> AXTextMarker? {
        guard let range = markerRange(AccessibilityFocus.attribute(element, "AXSelectedTextMarkerRange")) else { return nil }
        return AXTextMarkerRangeCopyStartMarker(range)
    }

    /// The caret's paragraph: its text before the caret and after it, and where it starts. Nil
    /// when the app can't say.
    static func caretParagraph(_ element: AXUIElement, caret: AXTextMarker) -> (before: String, after: String, start: AXTextMarker)? {
        guard let range = markerRange(parameterized(element, "AXParagraphTextMarkerRangeForTextMarker", caret)) else { return nil }
        let start = AXTextMarkerRangeCopyStartMarker(range)
        let end = AXTextMarkerRangeCopyEndMarker(range)
        guard let before = text(element, from: start, to: caret) else { return nil }
        let whole = text(element, from: start, to: end) ?? ""
        guard RichText.paragraphBeforeHolds(before, whole: whole) else { return nil }
        let after = text(element, from: caret, to: end) ?? ""
        return (before, RichText.paragraphAfter(before: before, after: after, whole: whole), start)
    }

    /// The marker count against the field's length; differ when it can't be read (the careful answer).
    static func counts(_ element: AXUIElement, length: Int?) -> Counts {
        guard let range = markerRange(parameterized(element, "AXTextMarkerRangeForUIElement", element)) else {
            return Counts(differ: true, fieldStart: nil)
        }
        let start = AXTextMarkerRangeCopyStartMarker(range)
        guard let length, let count = parameterized(element, "AXLengthForTextMarkerRange", range) as? NSNumber else {
            return Counts(differ: true, fieldStart: start)
        }
        return Counts(differ: count.intValue != length, fieldStart: start)
    }

    /// Rich text whose marker count isn't its length: a selection set from the app's count would land
    /// on other letters there.
    static func countsDiffer(_ element: AXUIElement, length: Int?) -> Bool {
        counts(element, length: length).differ
    }

    /// The text of a text area with a caret: which path, and for `paragraphs` the text itself.
    /// - Parameters:
    ///   - caretOffset: the caret in the app's own count (`kAXSelectedTextRange`). In Chrome's rich
    ///     text it's the field's marker text before the caret without objects: the walk's bound when
    ///     the app can't measure a marker range itself.
    ///   - budget, afterBudget: the most characters before and after the caret (`ContextReadRequest`).
    ///   - forceParagraphs: the counts agree, but the value didn't end where the caret's paragraph
    ///     does (a missing line break cancelled out by an object): read by paragraphs anyway.
    ///   - cache: earlier paragraphs kept for this field between readings.
    static func read(
        _ element: AXUIElement, fieldID: String, length: Int?, caretOffset: Int, budget: Int, afterBudget: Int,
        forceParagraphs: Bool = false, cache: inout RichText.Cached?
    ) -> RichTextReading {
        guard let caret = caretMarker(element) else { return .plain }
        let counts = Self.counts(element, length: length)
        let byParagraphs = counts.differ || forceParagraphs
        guard let paragraph = caretParagraph(element, caret: caret) else {
            return byParagraphs ? .unknown : .agreed(paragraphBefore: nil)
        }
        guard byParagraphs else { return .agreed(paragraphBefore: paragraph.before) }

        // Where the caret's paragraph starts, measured between two markers of the same moment (a key
        // typed meanwhile lands after both). Without that measure, the app's own caret count, read a
        // moment earlier, less the paragraph so far: the same bound in its count (objects left out).
        let measured = counts.fieldStart.flatMap { Self.markerLength(element, from: $0, to: paragraph.start) }
        let start = measured ?? max(0, caretOffset - RichText.weight(paragraph.before))
        let deadline = ProcessInfo.processInfo.systemUptime + walkBudget
        let weigh: (String) -> Int = measured != nil ? { (unit: String) in unit.utf16.count } : { (unit: String) in RichText.weight(unit) }
        let walk = RichText.Walk<AXTextMarker>(
            previousStart: { marker in Self.marker(parameterized(element, "AXPreviousParagraphStartTextMarkerForTextMarker", marker)) },
            text: { from, to in Self.text(element, from: from, to: to) },
            expired: { ProcessInfo.processInfo.systemUptime > deadline },
            weigh: weigh)

        // Earlier paragraphs: the cached ones while only the caret's paragraph changes.
        let outside = (length ?? 0) - paragraph.before.utf16.count - paragraph.after.utf16.count
        var units: [String]
        var reachedStart: Bool
        if let kept = cache, kept.holds(field: fieldID, start: start, outside: outside, lastUnit: walk.lastUnit(before: paragraph.start)) {
            units = kept.units
            reachedStart = kept.reachedStart
        } else {
            let walked = walk.units(before: paragraph.start, budget: budget, limit: unitLimit, field: start)
            units = walked.units
            reachedStart = walked.reachedStart
            // A walk cut short (an answer failed, time ran out) is used once and walked again next time.
            cache = walked.complete ? RichText.Cached(field: fieldID, start: start, outside: outside, units: units, reachedStart: reachedStart) : nil
        }
        let window = RichText.window(units: units, current: paragraph.before, budget: budget, slack: windowSlack)
        let after = RichText.boundedAfter(RichText.cleaned(paragraph.after), limit: afterBudget)
        return .paragraphs(before: window.text, after: after, truncatedBefore: window.truncated || !reachedStart, units: units.count)
    }

    /// For dictation's spacing and a spelling fix: the caret's paragraph up to the caret in rich text
    /// with a caret; whether the app's own count can be used instead; or that neither can.
    static func caretParagraph(_ element: AXUIElement, role: String?, selection: FieldState.Selection?, length: Int?) -> CaretParagraph {
        guard role == kAXTextAreaRole, selection?.length == 0, let caret = caretMarker(element) else { return .notRichText }
        if let paragraph = caretParagraph(element, caret: caret) { return .text(paragraph.before) }
        return countsDiffer(element, length: length) ? .unknown : .notRichText
    }

    /// Rich text (a text area answering text markers) whose count doesn't index its text: no range
    /// may be read or set from the app's own count.
    static func countIsntTextIndex(_ element: AXUIElement, role: String?, length: Int?) -> Bool {
        role == kAXTextAreaRole && markerRange(AccessibilityFocus.attribute(element, "AXSelectedTextMarkerRange")) != nil
            && countsDiffer(element, length: length)
    }

    // MARK: Accessibility calls

    static func text(_ element: AXUIElement, from start: AXTextMarker, to end: AXTextMarker) -> String? {
        parameterized(element, "AXStringForTextMarkerRange", AXTextMarkerRangeCreate(nil, start, end)) as? String
    }

    static func markerLength(_ element: AXUIElement, from start: AXTextMarker, to end: AXTextMarker) -> Int? {
        (parameterized(element, "AXLengthForTextMarkerRange", AXTextMarkerRangeCreate(nil, start, end)) as? NSNumber)?.intValue
    }

    static func parameterized(_ element: AXUIElement, _ name: String, _ parameter: AnyObject) -> AnyObject? {
        AccessibilityFocus.parameterized(element, name, parameter)
    }

    static func marker(_ value: AnyObject?) -> AXTextMarker? {
        guard let value, CFGetTypeID(value) == AXTextMarkerGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXTextMarker.self)
    }

    static func markerRange(_ value: AnyObject?) -> AXTextMarkerRange? {
        guard let value, CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXTextMarkerRange.self)
    }
}
