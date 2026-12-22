import ApplicationServices
import Foundation
import MindoraCore

/// The focused field, as a spelling fix needs it: a protocol so tests use a pretend field and
/// never touch the one you're typing in.
protocol ReplaceableField: Sendable {
    var isTrusted: Bool { get }
    /// The selection (a caret has length 0) and whether the field is secure; nil when unreadable.
    func selection() -> (location: Int, length: Int, secure: Bool)?
    /// The field's text in a UTF-16 range; nil when it can't be read.
    func text(location: Int, length: Int) -> String?
    func select(location: Int, length: Int) -> Bool
    func setSelectedText(_ text: String) -> Bool
    /// Rich text with a caret: its paragraph up to the caret, read through the caret's text marker
    /// (R1); whether the field's own count indexes its text instead; or that neither holds.
    func caretParagraph() -> CaretParagraph
}

/// Keys for a spelling fix: Backspace, then typing.
protocol ReplacementKeys: Sendable {
    var canPost: Bool { get }
    func backspace(times: Int, pause: Duration) async
    func type(_ chunks: [KeystrokeChunk], pause: Duration) async
}

/// Swaps one misspelled word for its fix (M3.3b). Accessibility selects exactly the word's range,
/// checks it still holds the word and what followed it, sets the fix, and puts the caret back
/// after the suffix. Keystrokes Backspace over the word and suffix, then type the fix and suffix.
/// Never touches the clipboard, never a secure field, and never anything but that one word.
public struct WordReplacer: WordReplacing {
    let field: any ReplaceableField
    let keys: any ReplacementKeys
    var keystrokePause: Duration = .milliseconds(5)

    public init() {
        self.init(field: AccessibilityReplaceableField(), keys: HIDKeySender())
    }

    init(field: any ReplaceableField, keys: any ReplacementKeys) {
        self.field = field
        self.keys = keys
    }

    @concurrent public func replace(
        _ replacement: SpellingReplacement, using method: InsertionMethod, bundleID: String?, fieldIsBehind: Bool
    ) async -> Bool {
        switch method {
        // Ranges come from the app's own positions, which are stale while it's behind.
        case .accessibility: return fieldIsBehind ? false : replaceThroughAccessibility(replacement)
        case .keystrokes: return await replaceWithKeys(replacement, checkField: !fieldIsBehind)
        case .paste: return false
        }
    }

    /// Where the word starts, if the text before the caret still ends with it (and its suffix) and
    /// no letter runs into it from the left; nil otherwise, and then nothing is changed.
    func confirmedStart(_ replacement: SpellingReplacement, caret: Int) -> Int? {
        let start = caret - replacement.unitsBeforeCaret
        // The field may hold a just-typed space as U+00A0, which readings turn into a space (R5a):
        // compared the same way here, or every fix after a space was refused (review fix).
        guard start >= 0,
            let typed = field.text(location: start, length: replacement.unitsBeforeCaret).map(TextContext.plainSpaces),
            typed == replacement.word + replacement.suffix
        else { return nil }
        if start > 0, let previous = field.text(location: start - 1, length: 1)?.last,
            previous.isLetter || previous.isNumber || previous == "'" || previous == "’"
        {
            return nil
        }
        return start
    }

    func replaceThroughAccessibility(_ replacement: SpellingReplacement) -> Bool {
        guard field.isTrusted, let selection = field.selection(), !selection.secure, selection.length == 0,
            let start = confirmedStart(replacement, caret: selection.location)
        else { return false }
        let caret = selection.location
        guard field.select(location: start, length: replacement.wordUnits),
            let selected = field.selection(), selected.location == start, selected.length == replacement.wordUnits
        else {
            _ = field.select(location: caret, length: 0)
            return false
        }
        guard field.setSelectedText(replacement.fix) else {
            _ = field.select(location: caret, length: 0)
            return false
        }
        if field.text(location: start, length: replacement.unitsBeforeCaret) == replacement.word + replacement.suffix {
            // The app took the write and ignored it (Chromium does): unchanged, so keys may go.
            _ = field.select(location: caret, length: 0)
            return false
        }
        _ = field.select(location: start + replacement.caretAfterFix, length: 0)
        return true
    }

    /// `checkField`: confirm the word in the field's own text first. Off while the app is behind
    /// (it hasn't drawn the latest keys, so its text can't show the word yet); the controller
    /// confirmed it against what was typed, and keystrokes act at the real caret.
    func replaceWithKeys(_ replacement: SpellingReplacement, checkField: Bool = true) async -> Bool {
        guard keys.canPost else { return false }
        if let selection = field.selection() {
            // Never a password field, behind or not.
            guard !selection.secure else { return false }
            if checkField {
                guard selection.length == 0 else { return false }
                // Checked here too where the field can be read; the controller already checked its reading.
                guard selection.location > 0 else { return false }
                switch field.caretParagraph() {
                case .text(let paragraph):
                    // Rich text: the word must end the caret's own line, so the Backspaces never take a
                    // line break (R1: at a line's start Chrome's count put the caret on the line above).
                    guard RichText.endsWithWord(TextContext.plainSpaces(paragraph), word: replacement.word + replacement.suffix) else { return false }
                case .unknown:
                    // Rich text whose paragraph can't be read: the app's count would check the wrong
                    // letters, so nothing is typed (review fix).
                    return false
                case .notRichText:
                    let readable = field.text(location: selection.location - 1, length: 1) != nil
                    if readable, confirmedStart(replacement, caret: selection.location) == nil { return false }
                }
            }
        }
        await keys.backspace(times: replacement.backspaces, pause: keystrokePause)
        await keys.type(KeystrokeChunker.chunks(replacement.retyped), pause: keystrokePause)
        return true
    }
}

extension HIDKeySender: ReplacementKeys {
    func backspace(times: Int, pause: Duration) async {
        await pressBackspace(times: times, pause: pause)
    }
}

/// The focused field through Accessibility; every call asks for the focused element afresh.
struct AccessibilityReplaceableField: ReplaceableField {
    let focus = AccessibilityFocus()

    var isTrusted: Bool { focus.isTrusted }

    func selection() -> (location: Int, length: Int, secure: Bool)? {
        guard let element = focus.focusedElement() else { return nil }
        let state = AccessibilityFocus.state(of: element, withValue: false)
        guard let selection = state.selection else { return nil }
        return (selection.location, selection.length, state.isSecure)
    }

    func text(location: Int, length: Int) -> String? {
        guard location >= 0, length > 0, let element = focus.focusedElement() else { return nil }
        if let text = AccessibilityFocus.string(element, location: location, length: length) { return text }
        // The whole value only for a field of known, bounded length (Q3).
        guard let count = (AccessibilityFocus.attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue,
            count <= AccessibilityFocus.wholeValueLimit,
            let value = AccessibilityFocus.attribute(element, kAXValueAttribute) as? String
        else { return nil }
        let units = Array(value.utf16)
        guard location + length <= units.count else { return nil }
        return String(decoding: units[location..<(location + length)], as: UTF16.self)
    }

    func select(location: Int, length: Int) -> Bool {
        guard let element = focus.focusedElement() else { return false }
        // Rich text whose count differs from its text's (Chromium with blocks or objects) would read
        // these numbers its own way and select the wrong letters: never set, so keys go instead.
        let state = AccessibilityFocus.state(of: element, withValue: false)
        if RichTextReader.countIsntTextIndex(element, role: state.role, length: state.length) { return false }
        var range = CFRange(location: location, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    func setSelectedText(_ text: String) -> Bool {
        focus.setSelectedText(text)
    }

    func caretParagraph() -> CaretParagraph {
        guard let element = focus.focusedElement() else { return .notRichText }
        let state = AccessibilityFocus.state(of: element, withValue: false)
        // A secure field is refused before this is asked; nothing is read of it here either.
        guard !state.isSecure else { return .unknown }
        return RichTextReader.caretParagraph(element, role: state.role, selection: state.selection, length: state.length)
    }
}
