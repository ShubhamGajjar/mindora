import AppKit
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

/// M3.3's macOS parts that can be checked without a real field, tap or panel.
@Suite struct AcceptKeyMatcherTests {
    let armed = (word: KeyChord(code: 48, modifiers: []), all: KeyChord(code: 50, modifiers: []))

    func decide(_ code: Int, _ modifiers: Hotkey.Modifiers = [], down: Bool = true, chars: String? = nil, armed: Bool = true, swallowed: inout Set<Int>) -> AcceptKeyDecision {
        AcceptKeyMatcher.decide(code: code, modifiers: modifiers, down: down, characters: chars, armed: armed ? self.armed : nil, swallowed: &swallowed)
    }

    @Test func optionNumbersPickOnlyWhileThatManyAreListed() {
        var swallowed: Set<Int> = []
        let armed = (word: KeyChord(code: 48, modifiers: []), all: KeyChord(code: 50, modifiers: []))
        #expect(AcceptKeyMatcher.decide(code: 19, modifiers: [.option], down: true, characters: "™", armed: armed, picks: 3, swallowed: &swallowed) == .swallow(.pick(2)))
        // More than listed, or no list: the key goes to the app.
        #expect(AcceptKeyMatcher.decide(code: 21, modifiers: [.option], down: true, characters: "¢", armed: armed, picks: 3, swallowed: &swallowed) != .swallow(.pick(4)))
        #expect(AcceptKeyMatcher.decide(code: 18, modifiers: [.option], down: true, characters: "¡", armed: armed, picks: 0, swallowed: &swallowed) == .passTyped("¡"))
        // A plain 1 is typing, never a pick.
        #expect(AcceptKeyMatcher.decide(code: 18, modifiers: [], down: true, characters: "1", armed: armed, picks: 3, swallowed: &swallowed) == .passTyped("1"))
    }

    @Test func disarmedTakesNothing() {
        var swallowed: Set<Int> = []
        #expect(decide(48, armed: false, swallowed: &swallowed) == .pass)
        #expect(decide(53, armed: false, swallowed: &swallowed) == .pass)
    }

    @Test func armedTakesTheAcceptKeysWithExactModifiers() {
        var swallowed: Set<Int> = []
        #expect(decide(48, swallowed: &swallowed) == .swallow(.acceptWord))
        #expect(decide(50, swallowed: &swallowed) == .swallow(.acceptAll))
        #expect(decide(48, [.shift], swallowed: &swallowed) == .pass)
        #expect(decide(48, [.command], swallowed: &swallowed) == .pass)
        // Caps Lock and other flags don't count.
        #expect(decide(48, Hotkey.Modifiers(rawValue: 0x0001_0000), swallowed: &swallowed) == .swallow(.acceptWord))
    }

    @Test func arrowAndFunctionKeysDontCountAsTyping() {
        var swallowed: Set<Int> = []
        // Left arrow writes U+F702, F5 writes U+F708: caret moves, not typing into a suggestion or fix.
        #expect(decide(123, chars: "\u{F702}", swallowed: &swallowed) == .pass)
        #expect(decide(96, chars: "\u{F708}", swallowed: &swallowed) == .pass)
        #expect(decide(0, chars: "a", swallowed: &swallowed) == .passTyped("a"))
    }

    @Test func escapeAndOptionTab() {
        var swallowed: Set<Int> = []
        #expect(decide(53, swallowed: &swallowed) == .swallow(.dismiss))
        #expect(decide(53, [.command], swallowed: &swallowed) == .pass)
        #expect(decide(48, [.option], swallowed: &swallowed) == .realTab)
    }

    @Test func keyUpsOfSwallowedKeysAreSwallowedOnce() {
        var swallowed: Set<Int> = []
        _ = decide(48, swallowed: &swallowed)
        #expect(decide(48, down: false, armed: false, swallowed: &swallowed) == .swallow(nil))
        #expect(decide(48, down: false, armed: false, swallowed: &swallowed) == .pass)
    }

    @Test func typedCharactersPassAndAreReported() {
        var swallowed: Set<Int> = []
        #expect(decide(0, chars: "a", swallowed: &swallowed) == .passTyped("a"))
        #expect(decide(0, [.command], chars: "a", swallowed: &swallowed) == .pass)
        #expect(decide(51, chars: "\u{8}", swallowed: &swallowed) == .pass)
    }

    @Test func theKeyAboveTabResolves() {
        #expect(KeyChord(.keyAboveTab, keyAboveTab: 10) == KeyChord(code: 10, modifiers: []))
        #expect(KeyChord(AutocompleteShortcuts.defaultForce, keyAboveTab: 50) == KeyChord(code: 50, modifiers: [.control]))
        #expect(["`", "§"].contains(KeyboardLayout.keyAboveTabSymbol))
    }

    @Test func carbonModifiers() {
        #expect(CarbonModifiers.from([.control, .option, .command]) == UInt32(4096 | 2048 | 256))
    }
}

@Suite struct LeafWalkTests {
    @Test func findsTheLeafAndOffsetFromTheTextAround() {
        let leaves = ["Hi Priya,", "Thanks for the notes", "Best, Sam"]
        let found = AccessibilityContextReader.alignLeaf(texts: leaves, before: "Hi Priya,\nThanks for the", after: " notes\nBest, Sam")
        #expect(found?.index == 1)
        #expect(found?.offset == 14)
    }

    @Test func prefersTheLeafWhoseRestMatchesWhatFollows() {
        let leaves = ["the cat", "the dog"]
        let found = AccessibilityContextReader.alignLeaf(texts: leaves, before: "I saw the", after: " dog run")
        #expect(found?.index == 1)
    }

    @Test func atTheEndOfALeafAndNoMatch() {
        #expect(AccessibilityContextReader.alignLeaf(texts: ["Hello there"], before: "Hello there", after: "")! == (0, 11))
        #expect(AccessibilityContextReader.alignLeaf(texts: ["Nothing alike"], before: "xyz", after: "") == nil)
    }

    @Test func offsetsAreUTF16() {
        let found = AccessibilityContextReader.alignLeaf(texts: ["नमस्ते 👋 dost"], before: "नमस्ते 👋", after: " dost")
        #expect(found?.offset == "नमस्ते 👋".utf16.count)
    }
}

@Suite struct SuggestionLayoutTests {
    let display = SuggestionDisplay(
        text: " the notes", caret: ScreenRect(x: 100, y: 200, width: 1, height: 16), fieldFrame: ScreenRect(x: 50, y: 150, width: 300, height: 100),
        placement: .inline)

    @Test func inlineOnlyWhenTrustedAndItFits() {
        #expect(SuggestionLayout.fitsInline(display, ghostStartX: 101, textWidth: 100))
        #expect(!SuggestionLayout.fitsInline(display, ghostStartX: 300, textWidth: 200))
        var mirror = display
        mirror.placement = .mirror
        #expect(!SuggestionLayout.fitsInline(mirror, ghostStartX: 101, textWidth: 10))
        var inside = display
        inside.textAfterOnLine = true
        #expect(!SuggestionLayout.fitsInline(inside, ghostStartX: 101, textWidth: 10))
    }

    @Test func theMirrorGoesBelowOrAbove() {
        let anchor = ScreenRect(x: 60, y: 100, width: 0, height: 20)
        #expect(SuggestionLayout.mirrorOrigin(anchor: anchor, cardHeight: 40, screenBottom: 1000) == (60, 124))
        #expect(SuggestionLayout.mirrorOrigin(anchor: ScreenRect(x: 60, y: 980, width: 0, height: 16), cardHeight: 40, screenBottom: 1000) == (60, 936))
    }

    @Test func fontSizeFromTheFieldOrTheCaret() {
        #expect(SuggestionLayout.fontSize(display) == 16 / 1.2)
        var sized = display
        sized.font = FieldFont(size: 13)
        #expect(SuggestionLayout.fontSize(sized) == 13)
    }

    @MainActor @Test func panelsAreHiddenFromScreenSharingAndClickThrough() {
        let panel = SuggestionPanels.makePanel(clickThrough: true)
        #expect(panel.sharingType == .none)
        #expect(panel.ignoresMouseEvents)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(!SuggestionPanels.makePanel(clickThrough: false).ignoresMouseEvents)
    }
}

/// Review fixes in the reader (S2/M3.2 code review).
@Suite struct ReaderReviewFixTests {
    @Test func deniedAppsNeverGetTheirTreeForcedOn() {
        let policy = AutocompletePolicy()
        for denied in ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.1password.1password", "com.bitwarden.desktop", "co.zeit.hyper", "com.termius-dmg.mac"] {
            #expect(!AccessibilityContextReader.mayAskForTree(policy, bundleID: denied), "\(denied)")
        }
        #expect(AccessibilityContextReader.mayAskForTree(policy, bundleID: "com.tinyspeck.slackmacgap"))
        // Your rule turning an editor on lets it be asked.
        #expect(AccessibilityContextReader.mayAskForTree(AutocompletePolicy(rules: ["com.microsoft.VSCode": .init(enabled: true)]), bundleID: "com.microsoft.VSCode"))
    }

    @Test func aReusedPidIsANewProcess() {
        let first = AccessibilityContextReader.ProcessKey(pid: 501, launched: Date(timeIntervalSince1970: 1), bundleID: "com.tinyspeck.slackmacgap")
        let reused = AccessibilityContextReader.ProcessKey(pid: 501, launched: Date(timeIntervalSince1970: 2), bundleID: "com.microsoft.VSCode")
        #expect(first != reused)
    }
}

@Suite struct CompletionModelDownloaderTests {
    @Test func aWrongChecksumDeletesTheFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "model-\(UUID()).gguf")
        try Data("GGUF not really".utf8).write(to: file)
        #expect(throws: ModelLibraryError.self) { try CompletionModelDownloader.verify(file, sha256: String(repeating: "0", count: 64)) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func theRightChecksumPasses() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "model-\(UUID()).gguf")
        try Data("abc".utf8).write(to: file)
        try CompletionModelDownloader.verify(file, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func spellCheckerFlagsTyposNotPrefixes() async {
        let checker = SpellChecker()
        #expect(await checker.looksMisspelled("thnaks", partial: false))
        #expect(!(await checker.looksMisspelled("meeting", partial: false)))
        #expect(!(await checker.looksMisspelled("meeti", partial: true)))
    }
}

// MARK: - M3.3 review fixes and M3.4

@Suite struct LeafWalkReviewTests {
    @Test func aShortMatchNeedsTheRestToFitOrTheWholeLine() {
        // A two-character overlap ("\" ") with nothing after: a wrong leaf mustn't win.
        #expect(AccessibilityContextReader.alignLeaf(texts: ["\" quoted elsewhere"], before: "She said \" ", after: "") == nil)
        // The whole last line of the text before counts, however short.
        #expect(AccessibilityContextReader.alignLeaf(texts: ["Hi there"], before: "Notes\nHi", after: " there")?.index == 0)
        #expect(AccessibilityContextReader.alignLeaf(texts: ["Hi Sam"], before: "Notes\nHi", after: "")?.index == 0)
    }

    @Test func longLeavesOnlyCompareTheOverlap() {
        let before = String(repeating: "x", count: 1500) + "the start of a leaf"
        let leaf = "the start of a leaf and the rest of it"
        #expect(AccessibilityContextReader.alignLeaf(texts: [leaf], before: before, after: " and the rest of it")?.offset == "the start of a leaf".utf16.count)
    }
}

@Suite struct MirrorPlacementTests {
    @Test func staysOnTheAnchorsScreen() {
        // A tall external display to the right, a laptop screen on the left.
        let laptop = ScreenRect(x: 0, y: 0, width: 1512, height: 982)
        let tall = ScreenRect(x: 1512, y: -500, width: 1440, height: 2560)
        let anchor = ScreenRect(x: 1400, y: 960, width: 0, height: 16)
        let origin = SuggestionLayout.mirrorOrigin(anchor: anchor, cardWidth: 300, cardHeight: 40, screens: [laptop, tall])
        // Above the caret (no room below on the laptop), and pulled in from the right edge.
        #expect(origin.y == 960 - 4 - 40)
        #expect(origin.x == 1512 - 300)
        #expect(SuggestionLayout.screen(containing: anchor, among: [laptop, tall]) == laptop)
        let onTall = SuggestionLayout.mirrorOrigin(anchor: ScreenRect(x: 2000, y: 1500, width: 0, height: 16), cardWidth: 300, cardHeight: 40, screens: [laptop, tall])
        #expect(onTall == (2000, 1520))
    }
}

@Suite struct DownloadProgressTests {
    @Test func progressComesFromTheBytesWritten() {
        let half = DownloadDelegate.progress(written: 50, expected: 100, fallback: 999)
        #expect(half.fraction == 0.5)
        let unknownTotal = DownloadDelegate.progress(written: 250, expected: -1, fallback: 1_000)
        #expect(unknownTotal.fraction == 0.25)
        #expect(unknownTotal.total == 1_000)
    }
}

@Suite struct HistoryCryptoTests {
    @Test func aesGCMRoundTripsAndRefusesTamperingOrAnotherKey() throws {
        let crypto = MemoryKeyHistoryCrypto()
        let text = Data("Dear Priya, thanks for the notes".utf8)
        let sealed = try crypto.seal(text)
        #expect(sealed != text)
        #expect(sealed.count == text.count + 12 + 16)  // Nonce and tag.
        #expect(try crypto.open(sealed) == text)
        #expect(try crypto.seal(text) != sealed)  // A new nonce each time.
        var tampered = sealed
        tampered[tampered.startIndex + 20] ^= 1
        #expect(throws: (any Error).self) { try crypto.open(tampered) }
        try crypto.destroyKey()
        #expect(throws: (any Error).self) { try crypto.open(sealed) }
    }
}

@Suite struct InlineFitTests {
    /// One point per character, for the test.
    func measure(_ text: String) -> Double { Double(text.count) }

    @Test func aLongSuggestionIsCutAtTheLastWholeWordThatFits() {
        #expect(SuggestionLayout.fit(" of the event and more", width: 13, measure: measure) == " of the event")
        #expect(SuggestionLayout.fit("ary of the event.", width: 6, measure: measure) == "ary of")
        #expect(SuggestionLayout.fit(" everything", width: 4, measure: measure) == nil)
        #expect(SuggestionLayout.fit(" short", width: 50, measure: measure) == " short")
    }

    @Test func roomIsOnlyForATrustedCaretWithNothingAfterIt() {
        let caret = ScreenRect(x: 100, y: 10, width: 1, height: 16)
        let field = ScreenRect(x: 0, y: 0, width: 300, height: 100)
        let inline = SuggestionDisplay(text: " x", caret: caret, fieldFrame: field, placement: .inline)
        #expect(SuggestionLayout.inlineRoom(inline, ghostStartX: 101) == 239)
        var mirror = inline
        mirror.placement = .mirror
        #expect(SuggestionLayout.inlineRoom(mirror, ghostStartX: 101) == nil)
        var inside = inline
        inside.textAfterOnLine = true
        #expect(SuggestionLayout.inlineRoom(inside, ghostStartX: 101) == nil)
    }
}


/// Fix 2026-12-18: watching a show in Dia, f (full screen) brought suggestions: the focused part of
/// the page answered a caret without saying it takes typing.
@Suite struct WebPageEditableTests {
    @Test func aWebPageNeedsAFieldThatSaysItTakesTyping() {
        #expect(AccessibilityContextReader.editable(nil, inWebPage: true) == false)
        #expect(AccessibilityContextReader.editable(true, inWebPage: true) == true)
        #expect(AccessibilityContextReader.editable(false, inWebPage: true) == false)
        // Native apps keep the benefit of the doubt: their own views often don't say.
        #expect(AccessibilityContextReader.editable(nil, inWebPage: false) == nil)
    }
}

/// A click on Mindora's own overlay (the card's mark, the selection toolbar) isn't a click in the
/// app: the keystroke tap leaves it out, so the suggestion it's about stays (2026-12-20).
@Suite(.serialized) struct OverlayZoneTests {
    @Test func aClickInsideAShownOverlayIsMindoras() {
        defer {
            OverlayZones.set(.card, nil)
            OverlayZones.set(.selection, nil)
        }
        OverlayZones.set(.card, CGRect(x: 100, y: 200, width: 240, height: 38))
        #expect(OverlayZones.contains(CGPoint(x: 120, y: 210)))
        #expect(!OverlayZones.contains(CGPoint(x: 99, y: 210)))
        #expect(!OverlayZones.contains(CGPoint(x: 120, y: 260)))
        OverlayZones.set(.selection, CGRect(x: 500, y: 500, width: 100, height: 30))
        #expect(OverlayZones.contains(CGPoint(x: 550, y: 510)))
        // Hidden: a click there is the app's again.
        OverlayZones.set(.card, nil)
        #expect(!OverlayZones.contains(CGPoint(x: 120, y: 210)))
        #expect(OverlayZones.contains(CGPoint(x: 550, y: 510)))
    }
}
