import Foundation
import MindoraCore
import Synchronization
import Testing
@testable import MindoraPlatform

// M3.3b: the spelling fix's replacement, on a pretend field (never a real app).

/// A text field in memory: a value and a caret or selection, in UTF-16 units.
final class PretendTextField: ReplaceableField {
    struct State {
        var value: String
        var location: Int
        var length = 0
        var secure = false
        var ignoresWrites = false
        var refusesSelection = false
        /// Rich text: the caret's paragraph up to the caret, as its text marker reads it (R1).
        var paragraph: CaretParagraph = .notRichText
    }

    let state: Mutex<State>
    init(_ value: String, caret: Int? = nil) {
        state = Mutex(State(value: value, location: caret ?? value.utf16.count))
    }

    var isTrusted: Bool { true }
    var value: String { state.withLock { $0.value } }
    var caret: Int { state.withLock { $0.location } }

    func selection() -> (location: Int, length: Int, secure: Bool)? {
        state.withLock { ($0.location, $0.length, $0.secure) }
    }

    func text(location: Int, length: Int) -> String? {
        state.withLock { state in
            let units = Array(state.value.utf16)
            guard location >= 0, length > 0, location + length <= units.count else { return nil }
            return String(decoding: units[location..<(location + length)], as: UTF16.self)
        }
    }

    func select(location: Int, length: Int) -> Bool {
        state.withLock { state in
            guard !state.refusesSelection, location >= 0, location + length <= state.value.utf16.count else { return false }
            state.location = location
            state.length = length
            return true
        }
    }

    func caretParagraph() -> CaretParagraph {
        state.withLock { $0.paragraph }
    }

    func setSelectedText(_ text: String) -> Bool {
        state.withLock { state in
            guard !state.ignoresWrites else { return true }
            var units = Array(state.value.utf16)
            units.replaceSubrange(state.location..<(state.location + state.length), with: Array(text.utf16))
            state.value = String(decoding: units, as: UTF16.self)
            state.location += text.utf16.count
            state.length = 0
            return true
        }
    }
}

final class PretendReplacementKeys: ReplacementKeys {
    let backspaces = Mutex(0)
    let typed = Mutex<[KeystrokeChunk]>([])
    var canPost: Bool { true }

    func backspace(times: Int, pause: Duration) async { backspaces.withLock { $0 += times } }
    func type(_ chunks: [KeystrokeChunk], pause: Duration) async { typed.withLock { $0 += chunks } }
}

@Suite struct WordReplacerTests {
    let plan = SpellingReplacement(word: "Recieve", suffix: ", ", fix: "Receive")

    @Test func accessibilityChangesOnlyTheWordAndKeepsTheCaretAfterTheSuffix() async {
        let field = PretendTextField("I will Recieve, ")
        let keys = PretendReplacementKeys()
        let replacer = WordReplacer(field: field, keys: keys)
        #expect(await replacer.replace(plan, using: .accessibility, bundleID: nil))
        #expect(field.value == "I will Receive, ")
        #expect(field.caret == "I will Receive, ".utf16.count)
        #expect(keys.backspaces.withLock { $0 } == 0)
    }

    @Test func textAfterTheCaretIsUntouched() async {
        let text = "I will Recieve, more later"
        let field = PretendTextField(text, caret: "I will Recieve, ".utf16.count)
        #expect(await WordReplacer(field: field, keys: PretendReplacementKeys()).replace(plan, using: .accessibility, bundleID: nil))
        #expect(field.value == "I will Receive, more later")
        #expect(field.caret == "I will Receive, ".utf16.count)
    }

    @Test func nothingChangesWhenTheTextNoLongerEndsWithTheWord() async {
        for text in ["I will Recieve, t", "I will xRecieve, ", "Receive, ", "I will Recieve,"] {
            let field = PretendTextField(text)
            let keys = PretendReplacementKeys()
            let replacer = WordReplacer(field: field, keys: keys)
            #expect(await !replacer.replace(plan, using: .accessibility, bundleID: nil), "\(text)")
            #expect(await !replacer.replace(plan, using: .keystrokes, bundleID: nil), "\(text)")
            #expect(field.value == text)
            #expect(keys.backspaces.withLock { $0 } == 0)
        }
    }

    @Test func anIgnoredWriteFallsThroughWithTheCaretBack() async {
        let field = PretendTextField("I will Recieve, ")
        field.state.withLock { $0.ignoresWrites = true }
        let replacer = WordReplacer(field: field, keys: PretendReplacementKeys())
        #expect(await !replacer.replace(plan, using: .accessibility, bundleID: nil))
        #expect(field.caret == "I will Recieve, ".utf16.count)
        #expect(field.state.withLock { $0.length } == 0)
    }

    @Test func aRefusedSelectionChangesNothing() async {
        let field = PretendTextField("I will Recieve, ")
        field.state.withLock { $0.refusesSelection = true }
        #expect(await !WordReplacer(field: field, keys: PretendReplacementKeys()).replace(plan, using: .accessibility, bundleID: nil))
        #expect(field.value == "I will Recieve, ")
    }

    @Test func keystrokesBackspaceTheWordAndSuffixThenRetype() async {
        let field = PretendTextField("I will Recieve, ")
        let keys = PretendReplacementKeys()
        #expect(await WordReplacer(field: field, keys: keys).replace(plan, using: .keystrokes, bundleID: nil))
        #expect(keys.backspaces.withLock { $0 } == 9)
        #expect(keys.typed.withLock { $0 } == [.text("Receive, ")])
    }

    @Test func neverASecureFieldNorTheClipboard() async {
        let field = PretendTextField("I will Recieve, ")
        field.state.withLock { $0.secure = true }
        let keys = PretendReplacementKeys()
        let replacer = WordReplacer(field: field, keys: keys)
        #expect(await !replacer.replace(plan, using: .accessibility, bundleID: nil))
        #expect(await !replacer.replace(plan, using: .keystrokes, bundleID: nil))
        #expect(await !replacer.replace(plan, using: .paste, bundleID: nil))
        #expect(keys.backspaces.withLock { $0 } == 0)
    }

    /// R1: in rich text Chrome's count puts a caret at the start of a line at the end of the line
    /// above, so the value there still ends with the word; the caret's paragraph says otherwise,
    /// and Backspacing would have taken the line break (the lines merged).
    @Test func richTextAtTheStartOfALineIsNeverFixedByKeys() async {
        // The value as Chrome's count reads it: the word seems to end right at the caret.
        let field = PretendTextField("I will Recieve, ")
        field.state.withLock { $0.paragraph = .text("") }
        let keys = PretendReplacementKeys()
        let replacer = WordReplacer(field: field, keys: keys)
        #expect(await replacer.replace(plan, using: .keystrokes, bundleID: nil) == false)
        #expect(keys.backspaces.withLock { $0 } == 0)
        #expect(keys.typed.withLock { $0 }.isEmpty)
    }

    @Test func richTextMidLineIsFixedWhenItsParagraphEndsWithTheWord() async {
        let field = PretendTextField("Line above\nI will Recieve, ")
        field.state.withLock { $0.paragraph = .text("I will Recieve, ") }
        let keys = PretendReplacementKeys()
        let replacer = WordReplacer(field: field, keys: keys)
        #expect(await replacer.replace(plan, using: .keystrokes, bundleID: nil))
        #expect(keys.backspaces.withLock { $0 } == plan.backspaces)
    }

    @Test func richTextWithALetterRunningIntoTheWordIsLeftAlone() async {
        let field = PretendTextField("I will xRecieve, ")
        field.state.withLock { $0.paragraph = .text("I will xRecieve, ") }
        let keys = PretendReplacementKeys()
        let replacer = WordReplacer(field: field, keys: keys)
        #expect(await replacer.replace(plan, using: .keystrokes, bundleID: nil) == false)
        #expect(keys.backspaces.withLock { $0 } == 0)
    }

    /// Review fix: rich text whose paragraph can't be read must not fall back to the app's own count,
    /// which there checks the letters before Chrome's caret, the end of the line above.
    @Test func richTextWithAnUnreadableParagraphIsNeverFixedByKeys() async {
        let field = PretendTextField("I will Recieve, ")
        field.state.withLock { $0.paragraph = .unknown }
        let keys = PretendReplacementKeys()
        #expect(await WordReplacer(field: field, keys: keys).replace(plan, using: .keystrokes, bundleID: nil) == false)
        #expect(keys.backspaces.withLock { $0 } == 0)
    }

    @Test func spellingLanguagePrefersTheCurrentVariant() {
        #expect(SpellingLanguage.pick("en", available: ["en", "en_GB", "de"], current: "en_GB") == "en_GB")
        #expect(SpellingLanguage.pick("de", available: ["en", "de_DE"], current: "en") == "de_DE")
        #expect(SpellingLanguage.pick("xx", available: ["en"], current: "en") == "en")
        #expect(SpellingLanguage.pick(nil, available: ["en"], current: "en_US") == "en_US")
        #expect(SpellingLanguage.detect("hi") == nil)
    }
}
