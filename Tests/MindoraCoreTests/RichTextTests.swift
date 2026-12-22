import Foundation
import Testing
@testable import MindoraCore

// R1: rich text put together by paragraphs. The units below are what Chrome answered on the
// local test page (docs/specs/R1.md), walking back from the caret's paragraph.

@Suite struct RichTextJoinTests {
    let box = "\u{FFFC}"

    @Test func plainLinesGetALineBreakEach() {
        let units = ["First line here", "Second line", "Third line"]
        #expect(RichText.join(units: units, current: "Hi this is a summ") == "First line here\nSecond line\nThird line\nHi this is a summ")
        #expect(RichText.join(units: units, current: "Hi this") == "First line here\nSecond line\nThird line\nHi this")
    }

    @Test func theStartOfALineEndsWithALineBreak() {
        #expect(RichText.join(units: ["First line here", "Second line", "Third line"], current: "") == "First line here\nSecond line\nThird line\n")
        // A caret on an empty line, before its <br>: the line above, then the break.
        #expect(RichText.join(units: ["Alpha line"], current: "") == "Alpha line\n")
        // The very start of the field: nothing at all.
        #expect(RichText.join(units: [], current: "") == "")
    }

    @Test func aBrIsItsOwnUnitAndItsOwnBreak() {
        // One block with <br>s (Gmail): no extra breaks around them.
        let units = ["First line here", "\n", "Second line", "\n"]
        #expect(RichText.join(units: units, current: "") == "First line here\nSecond line\n")
        #expect(RichText.join(units: units, current: "Hi this") == "First line here\nSecond line\nHi this")
        // Empty blocks (CodeMirror's blank line): one break each, as the page's value has them.
        #expect(RichText.join(units: ["Alpha line", "\n", "\n"], current: "Hi this") == "Alpha line\n\nHi this")
    }

    @Test func aCheckboxWidgetDoesntSplitItsLine() {
        // CodeMirror with Obsidian-style checkbox widgets: the widget ends Chrome's unit.
        let units = ["First line here", "\n", "- \(box)", " Buy milk", "- \(box)", " Call mom", "Second line"]
        #expect(RichText.join(units: units, current: "Hi this") == "First line here\n-  Buy milk\n-  Call mom\nSecond line\nHi this")
        #expect(RichText.join(units: units, current: "") == "First line here\n-  Buy milk\n-  Call mom\nSecond line\n")
        // Right after a task's checkbox, the line goes on: no break.
        #expect(RichText.join(units: ["Notes", "- \(box)"], current: "") == "Notes\n- ")
        #expect(RichText.join(units: ["Notes", "1. \(box)"], current: " Buy") == "Notes\n1.  Buy")
    }

    @Test func aBlockCheckboxHungOnTheLineBeforeStillStartsANewLine() {
        // Checkbox inputs at the start of blocks: walking from a line's start, Chrome hangs each one
        // on the end of the unit before it.
        #expect(RichText.join(units: [" Buy milk\(box)", " Call mom"], current: "Hi this") == " Buy milk\n Call mom\nHi this")
        // Walking from the end, they lead their own units.
        #expect(RichText.join(units: ["\(box) Buy milk", "\(box) Call mom"], current: "Hi this is a summ") == " Buy milk\n Call mom\nHi this is a summ")
    }

    @Test func embedsListsAndInlineWidgetsKeepTheirLines() {
        #expect(RichText.join(units: ["Before line", "Embedded note text", "Second embed para"], current: "")
            == "Before line\nEmbedded note text\nSecond embed para\n")
        #expect(RichText.join(units: ["• One item", "• Two item"], current: "Hi") == "• One item\n• Two item\nHi")
        #expect(RichText.join(units: ["See @Arjun about it"], current: "Hi this") == "See @Arjun about it\nHi this")
    }

    @Test func onlyObjectsAreDroppedNeverASpace() {
        #expect(RichText.cleaned("- \(box) Buy milk") == "-  Buy milk")
        #expect(RichText.cleaned("\(box) Buy milk") == " Buy milk")
        #expect(RichText.cleaned("a\(box)b") == "ab")
        #expect(RichText.cleaned("no objects here") == "no objects here")
        // Review fix: a space typed right after a checkbox stays, so the field reads as it is.
        let before = RichText.join(units: ["Notes", "- \(box)"], current: "")
        let typed = RichText.join(units: ["Notes"], current: "- \(box) ")
        #expect(typed == before + " ")
    }
}

@Suite struct RichTextParagraphTests {
    @Test func afterHoldsOnlyWhenTheParagraphIsBeforePlusAfter() {
        #expect(RichText.paragraphAfter(before: "Hi this", after: " is a summ", whole: "Hi this is a summ") == " is a summ")
        #expect(RichText.paragraphAfter(before: "", after: "\n", whole: "\n") == "\n")
        // A caret anchored at a block's very end: Chrome answers the whole block for "after".
        let block = "First line here\nSecond line\nHi this is a summ"
        #expect(RichText.paragraphAfter(before: block, after: block, whole: "") == "")
    }

    @Test func beforeHoldsWhenTheParagraphStartsWithIt() {
        #expect(RichText.paragraphBeforeHolds("Hi this", whole: "Hi this is a summ"))
        #expect(RichText.paragraphBeforeHolds("anything", whole: ""))
        #expect(!RichText.paragraphBeforeHolds("Second", whole: "Hi this is a summ"))
    }

    @Test func dictationSeesALineBreakAtALinesStart() {
        #expect(RichText.charactersBeforeCaret(paragraph: "", textAbove: true, count: 3) == "\n")
        #expect(RichText.charactersBeforeCaret(paragraph: "", textAbove: false, count: 3) == "")
        #expect(RichText.charactersBeforeCaret(paragraph: "Hello", textAbove: true, count: 3) == "llo")
        #expect(RichText.charactersBeforeCaret(paragraph: "\u{FFFC} Hi", textAbove: true, count: 3) == " Hi")
    }

    @Test func aFixMayOnlyTakeTheWordAtTheEndOfTheCaretsLine() {
        #expect(RichText.endsWithWord("I will Recieve, ", word: "Recieve, "))
        #expect(RichText.endsWithWord("Recieve", word: "Recieve"))
        #expect(!RichText.endsWithWord("I will xRecieve, ", word: "Recieve, "))
        #expect(!RichText.endsWithWord("", word: "Recieve, "))
        #expect(!RichText.endsWithWord("I will Recieve, ", word: ""))
    }

    @Test func theValueMustEndTheWayTheCaretsParagraphDoes() {
        #expect(RichText.ends("Line one\nHi this", with: "Hi this"))
        #expect(RichText.ends("anything", with: ""))
        // Objects left out of the paragraph before comparing.
        #expect(RichText.ends("Notes\n-  Buy", with: "- \u{FFFC} Buy"))
        // A line break and an object that cancelled out: the value is a letter short.
        #expect(!RichText.ends("Line one\nHi thi", with: "Hi this"))
    }

    @Test func theWindowKeepsWholeParagraphsAndAFixedStart() {
        let units = (1...30).map { "Paragraph number \($0) has some words in it." }
        let first = RichText.window(units: units, current: "Typing he", budget: 500, slack: 1_000)
        let later = RichText.window(units: units, current: "Typing here goes on", budget: 500, slack: 1_000)
        // The same start while typing in the caret's paragraph.
        #expect(first.text.hasPrefix("Paragraph number 1 "))
        #expect(later.text.hasPrefix("Paragraph number 1 "))
        #expect(!first.truncated)
        // Past budget + slack the oldest paragraph goes whole, never mid-way.
        let tight = RichText.window(units: units, current: "Typing", budget: 500, slack: 100)
        #expect(tight.truncated)
        #expect(tight.text.hasPrefix("Paragraph number "))
        #expect(tight.text.count <= 600)
        // A caret paragraph longer than that on its own is cut at a word start.
        let long = String(repeating: "word ", count: 400)
        let cut = RichText.window(units: [], current: long, budget: 500, slack: 100)
        #expect(cut.truncated)
        #expect(cut.text.count <= 600)
        #expect(cut.text.first == "w")
    }

    @Test func longTextIsCutAtAWordStart() {
        let (text, cut) = RichText.bounded("alpha beta gamma delta", limit: 9)
        #expect(cut)
        #expect(text == "delta")
        #expect(RichText.bounded("short", limit: 9) == ("short", false))
        #expect(RichText.boundedAfter("one two three", limit: 6) == "one")
        #expect(RichText.boundedAfter("one", limit: 6) == "one")
    }
}

@Suite struct RichTextWalkTests {
    /// A pretend field: markers are positions between units, each unit a paragraph.
    struct Field {
        var units: [String]
        var failText = false
        var walk: RichText.Walk<Int> {
            RichText.Walk(
                previousStart: { $0 > 0 ? $0 - 1 : nil },
                text: { from, to in failText ? nil : units[from..<to].joined() })
        }
    }

    @Test func walksBackToTheStart() {
        let field = Field(units: ["a", "bb", "ccc", "dddd"])
        let result = field.walk.units(before: 4, budget: 100, limit: 50)
        #expect(result.units == ["a", "bb", "ccc", "dddd"])
        #expect(result.reachedStart)
    }

    @Test func stopsOnceTheBudgetIsMetOrAtTheUnitLimit() {
        let field = Field(units: ["a", "bb", "ccc", "dddd"])
        let budgeted = field.walk.units(before: 4, budget: 5, limit: 50)
        #expect(budgeted.units == ["ccc", "dddd"])
        #expect(!budgeted.reachedStart)
        let limited = field.walk.units(before: 4, budget: 100, limit: 1)
        #expect(limited.units == ["dddd"])
        #expect(!limited.reachedStart)
    }

    @Test func anAppThatHandsBackTheSamePlaceIsAtTheStart() {
        let walk = RichText.Walk<Int>(previousStart: { _ in 0 }, text: { from, to in from == to ? "" : "x" })
        let result = walk.units(before: 0, budget: 100, limit: 50)
        #expect(result.units.isEmpty)
        #expect(result.reachedStart)
    }

    @Test func aFailedAnswerOrNoTimeLeftStopsTheWalkShortAndSaysSo() {
        var field = Field(units: ["a", "bb"])
        field.failText = true
        let failed = field.walk.units(before: 2, budget: 100, limit: 50)
        #expect(failed.units.isEmpty)
        #expect(!failed.reachedStart)
        #expect(!failed.complete)
        let late = RichText.Walk<Int>(previousStart: { $0 - 1 }, text: { _, _ in "x" }, expired: { true })
        let expired = late.units(before: 5, budget: 100, limit: 50)
        #expect(expired.units.isEmpty)
        #expect(!expired.complete)
        // Budget, limit and start are complete walks.
        #expect(Field(units: ["a", "bb"]).walk.units(before: 2, budget: 100, limit: 50).complete)
        #expect(Field(units: ["a", "bb"]).walk.units(before: 2, budget: 1, limit: 50).complete)
    }

    @Test func theWalkNeverLeavesTheField() {
        // The page above the editor ("Title", "Toolbar") answers too: the field's measure stops the walk.
        let page = Field(units: ["Toolbar", "Title", "First line", "\n", "- \u{FFFC}", " Buy milk"])
        // Measured in markers (UTF-16, objects counted): 10 + 1 + 3 + 9.
        let result = page.walk.units(before: 6, budget: 1500, limit: 50, field: 23)
        #expect(result.units == ["First line", "\n", "- \u{FFFC}", " Buy milk"])
        #expect(result.reachedStart)
        // In the caret's count (objects left out): 10 + 1 + 2 + 9.
        var counted = page.walk
        counted.weigh = RichText.weight
        #expect(counted.units(before: 6, budget: 1500, limit: 50, field: 22).units == ["First line", "\n", "- \u{FFFC}", " Buy milk"])
        #expect(RichText.weight("- \u{FFFC}") == 2)
        // Nothing of the field above the caret's paragraph: no walk at all.
        #expect(page.walk.units(before: 6, budget: 1500, limit: 50, field: 0).units.isEmpty)
    }

    @Test func theCacheHoldsWhileOnlyTheCaretsParagraphChanges() {
        let kept = RichText.Cached(field: "f1", start: 22, outside: 120, units: ["First line", "Second line"], reachedStart: true)
        #expect(kept.holds(field: "f1", start: 22, outside: 120, lastUnit: "Second line"))
        // Text changed outside the paragraph, the line above changed, or another field.
        #expect(!kept.holds(field: "f1", start: 22, outside: 121, lastUnit: "Second line"))
        #expect(!kept.holds(field: "f1", start: 22, outside: 120, lastUnit: "Second lime"))
        #expect(!kept.holds(field: "f2", start: 22, outside: 120, lastUnit: "Second line"))
        // Review fix: another paragraph of the same length under the same line is another paragraph.
        #expect(!kept.holds(field: "f1", start: 40, outside: 120, lastUnit: "Second line"))
        // The first paragraph: nothing above it, then or now.
        let first = RichText.Cached(field: "f1", start: 0, outside: 0, units: [], reachedStart: true)
        #expect(first.holds(field: "f1", start: 0, outside: 0, lastUnit: ""))
        #expect(RichText.Walk<Int>(previousStart: { _ in nil }, text: { _, _ in "x" }).lastUnit(before: 0) == "")
    }
}
