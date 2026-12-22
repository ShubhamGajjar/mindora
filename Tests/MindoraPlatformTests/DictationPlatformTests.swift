import AppKit
import CoreGraphics
import Foundation
import MindoraCore
import Synchronization
import Testing
@testable import MindoraPlatform

// Dictation's platform pieces (M2.1): the hotkey tap's decisions, typing in chunks, the clipboard
// kept safe around a paste, and the insertion methods against a pretend field. Nothing here posts a
// key event, reads or writes the clipboard you use, or touches the app you're typing in: the
// insertion tests use pretend keys and a pretend field, the clipboard tests a private pasteboard.

// MARK: - Hotkey decisions

/// `CGEventFlags` as real events carry them: the shared bit plus the side's device bit.
private enum Flags {
    static let rightOption: UInt64 = 0x8_0000 | 0x40
    static let leftOption: UInt64 = 0x8_0000 | 0x20
    static let leftCommand: UInt64 = 0x10_0000 | 0x08
    static let leftShift: UInt64 = 0x2_0000 | 0x02
    static let leftControl: UInt64 = 0x4_0000 | 0x01
    static let fn: UInt64 = 0x80_0000
    static let capsLock: UInt64 = 0x1_0000
    /// Set on every real event (NX_NONCOALSESCEDMASK): never a modifier.
    static let base: UInt64 = 0x100
}

private func flagsChanged(_ code: Int, _ flags: UInt64, at time: Double = 0) -> HotkeyInput {
    HotkeyInput(kind: .flagsChanged, keyCode: code, flags: Flags.base | flags, time: time)
}

private func keyDown(_ code: Int, _ flags: UInt64 = 0, repeating: Bool = false, at time: Double = 0) -> HotkeyInput {
    HotkeyInput(kind: .keyDown, keyCode: code, flags: Flags.base | flags, isAutorepeat: repeating, time: time)
}

private func keyUp(_ code: Int, _ flags: UInt64 = 0, at time: Double = 0) -> HotkeyInput {
    HotkeyInput(kind: .keyUp, keyCode: code, flags: Flags.base | flags, time: time)
}

private func mouse(_ kind: HotkeyInput.Kind, button: Int, at time: Double = 0) -> HotkeyInput {
    HotkeyInput(kind: kind, flags: Flags.base, button: button, time: time)
}

/// Feeds events through the classifier the way the tap does, keeping its state between them.
private struct Feed {
    var hotkey: Hotkey
    var escapeCapture = false
    var state = HotkeyTapState()

    init(_ hotkey: Hotkey, escapeCapture: Bool = false) {
        self.hotkey = hotkey
        self.escapeCapture = escapeCapture
    }

    mutating func send(_ input: HotkeyInput) -> (event: HotkeyEvent?, consumed: Bool) {
        let decision = HotkeyClassifier.classify(input, hotkey: hotkey, escapeCapture: escapeCapture, state: state)
        state = decision.state
        return (decision.event, decision.consume)
    }
}

private let optionSpace = Hotkey(kind: .key, code: 49, modifiers: [.control, .option])  // ⌃⌥Space

@Suite struct HotkeyClassifierTests {
    @Test func aModifierTapOrHoldIsPressedThenReleasedAndNeverSwallowed() {
        var feed = Feed(.rightOption)
        let down = feed.send(flagsChanged(61, Flags.rightOption, at: 1))
        #expect(down.event == .pressed(at: 1))
        #expect(!down.consumed)
        let up = feed.send(flagsChanged(61, 0, at: 1.15))
        #expect(up.event == .released(at: 1.15))
        #expect(!up.consumed)

        // A long hold looks the same here; HotkeyGesture tells tap from hold by the times.
        #expect(feed.send(flagsChanged(61, Flags.rightOption, at: 5)).event == .pressed(at: 5))
        #expect(feed.send(flagsChanged(61, 0, at: 8)).event == .released(at: 8))
        #expect(feed.state == HotkeyTapState())
    }

    @Test func aKeyDuringAModifierHoldIsOtherInputOnceAndStillReachesTheApp() {
        var feed = Feed(.rightOption)
        _ = feed.send(flagsChanged(61, Flags.rightOption, at: 1))
        let typed = feed.send(keyDown(14, Flags.rightOption, at: 1.1))  // ⌥E: an accent
        #expect(typed.event == .otherInput(at: 1.1))
        #expect(!typed.consumed)
        #expect(feed.send(keyUp(14, Flags.rightOption)).event == nil)
        #expect(feed.send(keyDown(14, Flags.rightOption)).event == nil)  // Reported once per press.
        #expect(feed.send(flagsChanged(61, 0, at: 2)).event == .released(at: 2))
    }

    @Test func anotherModifierOrAClickDuringAHoldIsOtherInput() {
        var feed = Feed(.rightOption)
        _ = feed.send(flagsChanged(61, Flags.rightOption))
        let shift = feed.send(flagsChanged(56, Flags.rightOption | Flags.leftShift, at: 3))
        #expect(shift.event == .otherInput(at: 3))
        #expect(!shift.consumed)
        _ = feed.send(flagsChanged(56, Flags.rightOption))
        #expect(feed.send(flagsChanged(61, 0, at: 4)).event == .released(at: 4))

        _ = feed.send(flagsChanged(61, Flags.rightOption))
        let click = feed.send(mouse(.mouseDown, button: 0, at: 5))
        #expect(click.event == .otherInput(at: 5))
        #expect(!click.consumed)
    }

    @Test func aModifierPressedWhileAnotherIsHeldIsAShortcutAndReportsNothing() {
        var feed = Feed(.rightOption)
        #expect(feed.send(flagsChanged(55, Flags.leftCommand)).event == nil)  // ⌘ first…
        #expect(feed.send(flagsChanged(61, Flags.leftCommand | Flags.rightOption)).event == nil)  // …then Right ⌥
        #expect(feed.state.hold == .ignored)
        #expect(feed.send(keyDown(9, Flags.leftCommand | Flags.rightOption)).event == nil)  // ⌘⌥V
        #expect(feed.send(flagsChanged(61, Flags.leftCommand)).event == nil)  // No release either.
        #expect(feed.send(flagsChanged(55, 0)).event == nil)
        #expect(feed.state.hold == .up)
        #expect(feed.send(flagsChanged(61, Flags.rightOption, at: 9)).event == .pressed(at: 9))  // A clean press works.
    }

    @Test func aModifierPressedMidDragBelongsToTheDrag() {
        var feed = Feed(.rightOption)
        let grab = feed.send(mouse(.mouseDown, button: 0))  // A drag starts…
        #expect(grab.event == nil)
        #expect(!grab.consumed)
        #expect(feed.send(flagsChanged(61, Flags.rightOption)).event == nil)  // …⌥ to copy instead of move…
        #expect(feed.state.hold == .ignored)
        #expect(feed.send(mouse(.mouseUp, button: 0)).event == nil)  // …dropped…
        #expect(feed.send(flagsChanged(61, 0)).event == nil)  // …and ⌥ let go: no dictation.
        #expect(feed.state == HotkeyTapState())
        #expect(feed.send(flagsChanged(61, Flags.rightOption, at: 2)).event == .pressed(at: 2))
    }

    @Test func capsLockDoesNotStopAModifierHotkey() {
        var feed = Feed(.rightOption)
        #expect(feed.send(flagsChanged(61, Flags.capsLock | Flags.rightOption, at: 1)).event == .pressed(at: 1))
        #expect(feed.send(flagsChanged(61, Flags.capsLock, at: 2)).event == .released(at: 2))
    }

    @Test func leftAndRightModifiersAreToldApart() {
        var feed = Feed(.rightOption)
        // Left ⌥ alone isn't the hotkey.
        #expect(feed.send(flagsChanged(58, Flags.leftOption)).event == nil)
        #expect(feed.send(flagsChanged(58, 0)).event == nil)
        // Right ⌥ held, then Left ⌥: a shortcut. Right ⌥ let go while Left ⌥ is still down: the shared
        // ⌥ flag is still set, but Right ⌥'s own bit isn't, so it's released.
        #expect(feed.send(flagsChanged(61, Flags.rightOption, at: 1)).event == .pressed(at: 1))
        #expect(feed.send(flagsChanged(58, Flags.rightOption | Flags.leftOption, at: 2)).event == .otherInput(at: 2))
        #expect(feed.send(flagsChanged(61, Flags.leftOption, at: 3)).event == .released(at: 3))
        // Left ⌥ still held when Right ⌥ goes down: part of a shortcut.
        #expect(feed.send(flagsChanged(61, Flags.leftOption | Flags.rightOption)).event == nil)
        #expect(feed.state.hold == .ignored)

        var left = Feed(Hotkey(kind: .modifier, code: 58))
        #expect(left.send(flagsChanged(61, Flags.rightOption)).event == nil)
        #expect(left.send(flagsChanged(61, 0)).event == nil)
        #expect(left.send(flagsChanged(58, Flags.leftOption, at: 4)).event == .pressed(at: 4))
        #expect(left.send(flagsChanged(58, 0, at: 5)).event == .released(at: 5))
    }

    @Test func modifierEventsWithoutDeviceBitsFallBackToTheSharedFlag() {
        var feed = Feed(.rightOption)
        #expect(feed.send(flagsChanged(61, 0x8_0000, at: 1)).event == .pressed(at: 1))
        #expect(feed.send(flagsChanged(61, 0, at: 2)).event == .released(at: 2))
    }

    @Test func fnIsAModifierHotkeyToo() {
        var feed = Feed(Hotkey(kind: .modifier, code: 63))
        #expect(feed.send(flagsChanged(63, Flags.fn, at: 1)).event == .pressed(at: 1))
        #expect(feed.send(flagsChanged(56, Flags.fn | Flags.leftShift, at: 2)).event == .otherInput(at: 2))
        #expect(feed.send(flagsChanged(56, Flags.fn)).event == nil)
        #expect(feed.send(flagsChanged(63, 0, at: 3)).event == .released(at: 3))
    }

    @Test func aReleaseThatWentMissingShowsInTheNextModifierEvent() {
        var feed = Feed(.rightOption)
        _ = feed.send(flagsChanged(61, Flags.rightOption, at: 1))
        // Right ⌥'s own up was lost; ⇧'s event carries the whole state, without ⌥.
        #expect(feed.send(flagsChanged(56, Flags.leftShift, at: 2)).event == .released(at: 2))
        #expect(feed.state.hold == .up)
    }

    @Test func aChordIsSwallowedFromDownThroughRepeatsToUp() {
        var feed = Feed(optionSpace)
        let control = Flags.leftControl | Flags.leftOption
        let down = feed.send(keyDown(49, control, at: 1))
        #expect(down.event == .pressed(at: 1))
        #expect(down.consumed)
        let repeated = feed.send(keyDown(49, control, repeating: true, at: 1.5))
        #expect(repeated.event == nil)
        #expect(repeated.consumed)
        // Other keys meanwhile are the app's, and aren't "other input" for a chord.
        let other = feed.send(keyDown(0, control))
        #expect(other.event == nil)
        #expect(!other.consumed)
        let up = feed.send(keyUp(49, control, at: 2))
        #expect(up.event == .released(at: 2))
        #expect(up.consumed)
    }

    @Test func aChordNeedsExactlyItsModifiers() {
        var feed = Feed(optionSpace)
        let plain = feed.send(keyDown(49))  // A space you're typing.
        #expect(plain.event == nil)
        #expect(!plain.consumed)
        #expect(!feed.send(keyUp(49)).consumed)
        let extra = feed.send(keyDown(49, Flags.leftControl | Flags.leftOption | Flags.leftShift))
        #expect(extra.event == nil)
        #expect(!extra.consumed)
        #expect(feed.send(keyDown(49, Flags.leftControl, at: 1)).event == nil)
        // Caps Lock doesn't count.
        #expect(feed.send(keyDown(49, Flags.capsLock | Flags.leftControl | Flags.leftOption, at: 2)).event == .pressed(at: 2))
    }

    @Test func aChordEndsOnItsKeyUpEvenWhenTheModifiersWentFirst() {
        var feed = Feed(optionSpace)
        _ = feed.send(keyDown(49, Flags.leftControl | Flags.leftOption, at: 1))
        let letGo = feed.send(flagsChanged(59, Flags.leftOption))
        #expect(letGo.event == nil)
        #expect(!letGo.consumed)
        #expect(feed.send(keyDown(49, 0, repeating: true)).consumed)  // Bare repeats stay swallowed.
        let up = feed.send(keyUp(49, 0, at: 2))
        #expect(up.event == .released(at: 2))
        #expect(up.consumed)
    }

    @Test func autorepeatNeverStartsAChord() {
        var feed = Feed(optionSpace)
        // Space held first, then ⌃⌥: its repeats now carry the modifiers, but it isn't a press.
        let repeated = feed.send(keyDown(49, Flags.leftControl | Flags.leftOption, repeating: true))
        #expect(repeated.event == nil)
        #expect(!repeated.consumed)
        #expect(!feed.send(keyUp(49, Flags.leftControl | Flags.leftOption)).consumed)  // Its up is the app's.
    }

    @Test func functionKeysAndArrowsIgnoreTheirBuiltInFnFlag() {
        var f5 = Feed(Hotkey(kind: .key, code: 96))
        #expect(f5.send(keyDown(96, Flags.fn, at: 1)).event == .pressed(at: 1))
        // On other keys fn means Fn is held: a different chord.
        var feed = Feed(optionSpace)
        #expect(feed.send(keyDown(49, Flags.leftControl | Flags.leftOption | Flags.fn)).event == nil)
    }

    @Test func aMouseButtonIsSwallowedDownDragAndUp() {
        var feed = Feed(Hotkey(kind: .mouse, code: 3))  // "Mouse button 4"
        let down = feed.send(mouse(.mouseDown, button: 3, at: 1))
        #expect(down.event == .pressed(at: 1))
        #expect(down.consumed)
        let drag = feed.send(mouse(.mouseDragged, button: 3))
        #expect(drag.event == nil)
        #expect(drag.consumed)
        let click = feed.send(mouse(.mouseDown, button: 0))
        #expect(click.event == nil)
        #expect(!click.consumed)
        let up = feed.send(mouse(.mouseUp, button: 3, at: 2))
        #expect(up.event == .released(at: 2))
        #expect(up.consumed)
        let other = feed.send(mouse(.mouseDown, button: 2))
        #expect(other.event == nil)
        #expect(!other.consumed)
        #expect(!feed.send(mouse(.mouseUp, button: 3)).consumed)  // An up it didn't see go down.
    }

    @Test func leftAndRightClicksAreNeverAHotkey() {
        var feed = Feed(Hotkey(kind: .mouse, code: 0))
        let click = feed.send(mouse(.mouseDown, button: 0))
        #expect(click.event == nil)
        #expect(!click.consumed)
    }

    @Test func escIsTheAppsUnlessCaptureIsOn() {
        var off = Feed(.rightOption)
        let passed = off.send(keyDown(53, at: 1))
        #expect(passed.event == nil)
        #expect(!passed.consumed)

        var on = Feed(.rightOption, escapeCapture: true)
        let esc = on.send(keyDown(53, at: 2))
        #expect(esc.event == .escape(at: 2))
        #expect(esc.consumed)
        let repeated = on.send(keyDown(53, repeating: true))
        #expect(repeated.event == nil)
        #expect(repeated.consumed)
        // Capture ends (the dictation was cancelled) before the key comes up: its up is still swallowed.
        on.escapeCapture = false
        #expect(on.send(keyUp(53)).consumed)
        #expect(!on.send(keyDown(53)).consumed)
    }

    @Test func forceQuitAlwaysGetsItsEsc() {
        var feed = Feed(.rightOption, escapeCapture: true)
        let forceQuit = feed.send(keyDown(53, Flags.leftCommand | Flags.leftOption))
        #expect(forceQuit.event == nil)
        #expect(!forceQuit.consumed)
    }

    @Test func aNewEscPressAfterALostKeyUpIsntSwallowed() {
        var feed = Feed(.rightOption, escapeCapture: true)
        _ = feed.send(keyDown(53))
        feed.escapeCapture = false
        let next = feed.send(keyDown(53))  // Not a repeat: a new press, its key-up was lost.
        #expect(!next.consumed)
        #expect(!feed.state.escapeDown)
    }

    @Test func escDuringAModifierHoldIsEscapeNotOtherInput() {
        var feed = Feed(.rightOption, escapeCapture: true)
        _ = feed.send(flagsChanged(61, Flags.rightOption, at: 1))
        let esc = feed.send(keyDown(53, Flags.rightOption, at: 2))
        #expect(esc.event == .escape(at: 2))
        #expect(esc.consumed)
        #expect(feed.send(keyDown(14, Flags.rightOption)).event == nil)
        #expect(feed.send(flagsChanged(61, 0, at: 3)).event == .released(at: 3))
    }

    @Test func resyncReportsAReleaseThatWentMissing() {
        let down = HotkeyTapState(hold: .down, escapeDown: true, buttonsDown: 0b1)
        let lost = HotkeyClassifier.resync(hotkey: .rightOption, state: down, hotkeyDown: false, escapeDown: false, buttonsDown: 0, time: 7)
        #expect(lost.event == .released(at: 7))
        #expect(lost.state == HotkeyTapState())
        let held = HotkeyClassifier.resync(hotkey: .rightOption, state: down, hotkeyDown: true, escapeDown: true, buttonsDown: 0b1, time: 7)
        #expect(held.event == nil)
        #expect(held.state == down)
        let ignored = HotkeyClassifier.resync(
            hotkey: .rightOption, state: HotkeyTapState(hold: .ignored), hotkeyDown: false, escapeDown: false, buttonsDown: 0b10, time: 7)
        #expect(ignored.event == nil)
        #expect(ignored.state == HotkeyTapState(buttonsDown: 0b10))
    }

    @Test func everyModifierInTheHotkeyTableHasItsSideBit() {
        // IOLLEvent.h's NX_DEVICE…KEYMASK, by key code; Fn (63) has none.
        let expected: [Int: UInt64] = [54: 0x10, 55: 0x08, 56: 0x02, 60: 0x04, 58: 0x20, 61: 0x40, 59: 0x01, 62: 0x2000]
        for code in Hotkey.modifierKeys.keys where code != 63 {
            #expect(HotkeyClassifier.deviceBits[code]?.own == expected[code], "key \(code)")
            #expect(HotkeyClassifier.isModifierDown(code, flags: Hotkey.modifierKeys[code]!.flag.rawValue | expected[code]!))
        }
        #expect(Hotkey.rightOption.label == "Right ⌥")
        #expect(optionSpace.label == "⌃⌥Space")
        #expect(Hotkey(kind: .mouse, code: 3).label == "Mouse button 4")
    }

    @Test func cgEventsBecomeClassifierInputs() throws {
        // Made, never posted.
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 14, keyDown: true))
        key.flags = CGEventFlags(rawValue: Flags.rightOption)
        key.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        let input = try #require(HotkeyInput(.keyDown, key, time: 3))
        #expect(input == HotkeyInput(kind: .keyDown, keyCode: 14, flags: key.flags.rawValue, isAutorepeat: true, time: 3))
        #expect(input.flags & Flags.rightOption == Flags.rightOption)

        let button = try #require(CGMouseButton(rawValue: 3))
        let side = try #require(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero, mouseButton: button))
        #expect(HotkeyInput(.otherMouseDown, side, time: 0)?.button == 3)
        #expect(HotkeyInput(.otherMouseDown, side, time: 0)?.kind == .mouseDown)
        let click = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left))
        #expect(HotkeyInput(.leftMouseUp, click, time: 0) == HotkeyInput(kind: .mouseUp, flags: click.flags.rawValue, button: 0, time: 0))
        #expect(HotkeyInput(.scrollWheel, side, time: 0) == nil)
    }
}

// MARK: - The tap itself

@Suite struct HotkeyTapTests {
    /// The runner may or may not have Accessibility, so either outcome is fine; the stream must end
    /// when the tap is replaced or stopped.
    @Test(.timeLimit(.minutes(1))) func startsOrSaysWhyNot() async {
        let tap = HotkeyTap()
        // An unlikely chord (⌃⌥⇧⌘F19), so a real tap swallows nothing you type meanwhile.
        let hotkey = Hotkey(kind: .key, code: 80, modifiers: [.control, .option, .shift, .command])
        do {
            let first = try tap.start(hotkey)
            tap.setEscapeCapture(false)
            let second = try tap.start(hotkey)
            for await _ in first {}  // Replaced: ended.
            tap.stop()
            for await _ in second {}  // Stopped: ended.
        } catch {
            #expect(error as? HotkeyTapError == .accessibilityNotGranted)
            #expect(error.localizedDescription.contains("Accessibility"))
        }
    }
}

// MARK: - Typing in chunks

@Suite struct KeystrokeChunkerTests {
    private func texts(_ chunks: [KeystrokeChunk]) -> [String] {
        chunks.compactMap { if case .text(let text) = $0 { text } else { nil } }
    }

    /// Every chunk fits, none starts or ends inside a surrogate pair, and nothing is lost.
    private func checkChunks(_ chunks: [KeystrokeChunk], of text: String) {
        for chunk in texts(chunks) {
            #expect(!chunk.isEmpty)
            #expect(chunk.utf16.count <= KeystrokeChunker.maxUnits)
            #expect(!(0xDC00...0xDFFF).contains(chunk.utf16.first!))
            #expect(!(0xD800...0xDBFF).contains(chunk.utf16.last!))
        }
        #expect(texts(chunks).joined() == text.filter { !$0.isNewline })
    }

    @Test func longTextComesInTwentyUnitPieces() {
        let text = String(repeating: "abcdefghij", count: 4) + "klmno"
        let chunks = KeystrokeChunker.chunks(text)
        #expect(texts(chunks).map(\.count) == [20, 20, 5])
        checkChunks(chunks, of: text)
        #expect(KeystrokeChunker.chunks("").isEmpty)
    }

    @Test func emojiAreNeverCut() {
        let thumbs = String(repeating: "👍🏽", count: 6)  // 4 UTF-16 units each
        let chunks = KeystrokeChunker.chunks(thumbs)
        #expect(texts(chunks) == [String(repeating: "👍🏽", count: 5), "👍🏽"])
        checkChunks(chunks, of: thumbs)

        let family = "👨‍👩‍👧‍👦👨‍👩‍👧‍👦"  // 11 units each: one per chunk
        #expect(texts(KeystrokeChunker.chunks(family)) == ["👨‍👩‍👧‍👦", "👨‍👩‍👧‍👦"])
        let flags = String(repeating: "🇮🇳", count: 6)  // 4 units each
        checkChunks(KeystrokeChunker.chunks(flags), of: flags)
    }

    @Test func devanagariConjunctsStayWhole() {
        let text = "नमस्ते दुनिया, यह क्षत्रिय परीक्षण है और श्रीमान् ज्ञानी जी आए"
        let chunks = KeystrokeChunker.chunks(text)
        checkChunks(chunks, of: text)
        // Cut only between characters: each chunk's characters are the text's, in order.
        #expect(texts(chunks).flatMap { Array($0) } == Array(text))
        #expect(chunks.count > 1)
    }

    @Test func lineBreaksBecomeNewlines() {
        #expect(KeystrokeChunker.chunks("a\nb\r\nc\rd") == [.text("a"), .newline, .text("b"), .newline, .text("c"), .newline, .text("d")])
        #expect(KeystrokeChunker.chunks("\n\n") == [.newline, .newline])
    }

    @Test func aCharacterLongerThanAChunkIsSplitBetweenItsScalars() {
        let stacked = "e" + String(repeating: "\u{0301}", count: 30) + "x"  // One 31-unit character, then x.
        let chunks = KeystrokeChunker.chunks(stacked)
        #expect(texts(chunks).map(\.utf16.count) == [20, 11, 1])
        checkChunks(chunks, of: stacked)
    }
}

// MARK: - Clipboard

/// A private pasteboard, released at the end: never the one you copy and paste with.
private func privatePasteboard() -> (NSPasteboard, NSPasteboard.Name) {
    let name = NSPasteboard.Name("mindora-test-\(UUID().uuidString)")
    return (NSPasteboard(name: name), name)
}

private let customType = NSPasteboard.PasteboardType("dev.mindora.test-custom")

/// Two items: rich text with a custom type, and HTML with plain text.
private func fill(_ pasteboard: NSPasteboard) {
    pasteboard.clearContents()
    let first = NSPasteboardItem()
    first.setString("hello", forType: .string)
    first.setData(Data(#"{\rtf1 hello}"#.utf8), forType: .rtf)
    first.setData(Data([0, 1, 2, 255]), forType: customType)
    let second = NSPasteboardItem()
    second.setData(Data("<b>second</b>".utf8), forType: .html)
    second.setString("second", forType: .string)
    pasteboard.writeObjects([first, second])
}

@Suite struct PasteboardSnapshotTests {
    @Test func saveAndRestoreKeepsEveryItemAndFormat() throws {
        let (pasteboard, _) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        fill(pasteboard)
        let saved = PasteboardSnapshot(of: pasteboard)
        #expect(saved.items.count == 2)
        // At least what was written: the pasteboard may add types it derives (UTF-16 text), and
        // those are saved and put back too.
        let types = saved.items.map { Set($0.representations.map(\.type)) }
        #expect(types[0].isSuperset(of: [NSPasteboard.PasteboardType.string.rawValue, NSPasteboard.PasteboardType.rtf.rawValue, customType.rawValue]))
        #expect(types[1].isSuperset(of: [NSPasteboard.PasteboardType.html.rawValue, NSPasteboard.PasteboardType.string.rawValue]))

        pasteboard.clearContents()
        pasteboard.setString("dictated words", forType: .string)
        saved.restore(to: pasteboard)

        #expect(PasteboardSnapshot(of: pasteboard) == saved)
        let items = try #require(pasteboard.pasteboardItems)
        #expect(items.count == 2)
        #expect(items[0].data(forType: customType) == Data([0, 1, 2, 255]))
        #expect(items[0].string(forType: .string) == "hello")
        #expect(items[1].string(forType: .html) == "<b>second</b>")
    }

    @Test func anEmptyClipboardIsPutBackEmpty() {
        let (pasteboard, _) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let saved = PasteboardSnapshot(of: pasteboard)
        #expect(saved.items.isEmpty)
        _ = ClipboardMarkers.writeTransient("words", to: pasteboard)
        saved.restore(to: pasteboard)
        #expect((pasteboard.pasteboardItems ?? []).isEmpty)
    }

    @Test func somethingCopiedMeanwhileIsntOverwritten() {
        let (pasteboard, _) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        fill(pasteboard)
        let saved = PasteboardSnapshot(of: pasteboard)

        let ours = ClipboardMarkers.writeTransient("dictated", to: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("copied meanwhile", forType: .string)
        #expect(saved.restore(to: pasteboard, ifChangeCountIs: ours) == nil)
        #expect(pasteboard.string(forType: .string) == "copied meanwhile")

        let again = ClipboardMarkers.writeTransient("dictated", to: pasteboard)
        let restored = saved.restore(to: pasteboard, ifChangeCountIs: again)
        #expect(restored == pasteboard.changeCount)
        #expect(PasteboardSnapshot(of: pasteboard) == saved)
    }

    @Test func theDictationIsMarkedForClipboardManagersToSkip() {
        let (pasteboard, _) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let count = ClipboardMarkers.writeTransient("dictated", to: pasteboard)
        #expect(count == pasteboard.changeCount)
        #expect(pasteboard.string(forType: .string) == "dictated")
        let types = Set(pasteboard.types ?? [])
        #expect(types.isSuperset(of: [ClipboardMarkers.transient, ClipboardMarkers.autoGenerated]))
    }

    @Test func recentClipboardIsWhatYouJustCopied() {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("there before", forType: .string)
        let watcher = ClipboardWatcher(name: name, pollEvery: nil)
        #expect(watcher.recent(within: 3, now: 100) == nil)  // Already there when watching began.

        pasteboard.clearContents()
        pasteboard.setString("the context", forType: .string)
        watcher.poll(now: 200)
        #expect(watcher.recent(within: 3, now: 201) == "the context")
        #expect(watcher.recent(within: 3, now: 204) == nil)  // Too long ago.

        // Mindora's own writes don't count.
        watcher.noteOwn(ClipboardMarkers.writeTransient("dictated", to: pasteboard))
        #expect(watcher.recent(within: 3, now: 205) == nil)

        // Nor does a password, or another app's throwaway item.
        for marker in [ClipboardMarkers.concealed, ClipboardMarkers.transient] {
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString("hunter2", forType: .string)
            item.setData(Data(), forType: marker)
            pasteboard.writeObjects([item])
            #expect(watcher.recent(within: 3, now: 300) == nil)
        }
    }
}

// MARK: - Insertion methods, with pretend keys and a pretend field

/// A text field: what the insertion methods read and write instead of the app you're using.
private final class PretendField: FocusedFieldAccess {
    struct Field {
        var text = "Hello"
        var role = "AXTextArea"
        var subrole: String?
        /// Accessibility can find it at all.
        var focused = true
        /// It shares its text and caret.
        var readable = true
        var settable = true
        /// Takes Accessibility writes (Chromium says yes and ignores them: false).
        var appliesWrites = true
    }

    let field: Mutex<Field>

    init(_ field: Field = Field()) {
        self.field = Mutex(field)
    }

    var text: String { field.withLock { $0.text } }

    /// What an app does with keys or a paste.
    func receive(_ text: String) {
        field.withLock { $0.text += text }
    }

    var isTrusted: Bool { true }

    func state() -> FieldState? {
        field.withLock { field in
            guard field.focused else { return nil }
            guard field.readable else { return FieldState(role: field.role, subrole: field.subrole) }
            let length = field.text.utf16.count
            return FieldState(
                role: field.role, subrole: field.subrole, value: field.text, length: length, selection: .init(location: length, length: 0))
        }
    }

    func secureInputActive() -> Bool { false }
    func canSetSelectedText() -> Bool { field.withLock { $0.settable } }

    func setSelectedText(_ text: String) -> Bool {
        field.withLock { field in
            if field.appliesWrites { field.text += text }
            return true
        }
    }

    func target() -> InsertionTarget { InsertionTarget(bundleID: "dev.mindora.tests") }
    func fieldText(limit: Int) -> String? { text }
}

/// Keys that go nowhere: they note what was pressed, and play the app's part on the pretend field.
private final class PretendKeys: KeySending {
    struct Paste: Equatable {
        var text: String?
        var types: Set<String>
    }

    struct Log {
        var pastes: [Paste] = []
        var typed: [KeystrokeChunk] = []
    }

    let canPost: Bool
    let pasteboard: String
    let field: PretendField?
    /// You copy this while the paste is underway.
    let copyMeanwhile: String?
    let log = Mutex(Log())

    init(canPost: Bool = true, pasteboard: NSPasteboard.Name, field: PretendField?, copyMeanwhile: String? = nil) {
        self.canPost = canPost
        self.pasteboard = pasteboard.rawValue
        self.field = field
        self.copyMeanwhile = copyMeanwhile
    }

    func pressPaste() {
        let board = NSPasteboard(name: NSPasteboard.Name(pasteboard))
        let text = board.string(forType: .string)
        log.withLock { $0.pastes.append(Paste(text: text, types: Set((board.types ?? []).map(\.rawValue)))) }
        if let text { field?.receive(text) }
        if let copyMeanwhile {
            board.clearContents()
            board.setString(copyMeanwhile, forType: .string)
        }
    }

    func type(_ chunks: [KeystrokeChunk], pause: Duration) async {
        log.withLock { $0.typed += chunks }
        for chunk in chunks {
            switch chunk {
            case .text(let text): field?.receive(text)
            case .newline: field?.receive("\n")
            }
        }
    }
}

private func inserter(_ name: NSPasteboard.Name, keys: PretendKeys, field: PretendField, clipboard: ClipboardWatcher? = nil) -> TextInserter {
    TextInserter(
        pasteWait: .milliseconds(5), keystrokePause: .zero, pasteboardName: name, keys: keys, focus: field, clipboard: clipboard)
}

@Suite struct TextInserterTests {
    @Test func pasteTypesTheTextThenPutsYourClipboardBack() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        fill(pasteboard)
        let saved = PasteboardSnapshot(of: pasteboard)
        let field = PretendField()
        let keys = PretendKeys(pasteboard: name, field: field)

        let outcome = await inserter(name, keys: keys, field: field).insert(" world", using: .paste, into: InsertionTarget())
        #expect(outcome == .inserted(.paste, verified: true))
        #expect(field.text == "Hello world")
        let pastes = keys.log.withLock { $0.pastes }
        #expect(pastes.count == 1)
        #expect(pastes.first?.text == " world")
        #expect(pastes.first?.types.isSuperset(of: [ClipboardMarkers.transient.rawValue, ClipboardMarkers.autoGenerated.rawValue]) == true)
        #expect(PasteboardSnapshot(of: pasteboard) == saved)
    }

    @Test func pasteLeavesWhatYouCopiedMeanwhile() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        fill(pasteboard)
        let field = PretendField()
        let keys = PretendKeys(pasteboard: name, field: field, copyMeanwhile: "copied meanwhile")

        let outcome = await inserter(name, keys: keys, field: field).insert(" world", using: .paste, into: InsertionTarget())
        #expect(outcome == .inserted(.paste, verified: true))
        #expect(pasteboard.string(forType: .string) == "copied meanwhile")
    }

    @Test func pasteIntoAFieldThatCantBeReadIsUnverifiedNotFailed() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let field = PretendField(.init(focused: false))
        let keys = PretendKeys(pasteboard: name, field: nil)
        let outcome = await inserter(name, keys: keys, field: field).insert("words", using: .paste, into: InsertionTarget())
        #expect(outcome == .inserted(.paste, verified: false))
    }

    @Test func anAccessibilityWriteIsReadBack() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let field = PretendField()
        let keys = PretendKeys(pasteboard: name, field: field)
        let outcome = await inserter(name, keys: keys, field: field).insert(" there", using: .accessibility, into: InsertionTarget())
        #expect(outcome == .inserted(.accessibility, verified: true))
        #expect(field.text == "Hello there")
        #expect(keys.log.withLock { $0.pastes.isEmpty && $0.typed.isEmpty })
    }

    @Test func anIgnoredAccessibilityWriteFailsAndLeavesTheFieldAlone() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let field = PretendField(.init(appliesWrites: false))
        let keys = PretendKeys(pasteboard: name, field: field)
        let outcome = await inserter(name, keys: keys, field: field).insert(" there", using: .accessibility, into: InsertionTarget())
        guard case .failed = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(field.text == "Hello")
    }

    @Test func aFieldThatDoesntTakeAccessibilityTextFails() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let field = PretendField(.init(settable: false))
        let keys = PretendKeys(pasteboard: name, field: field)
        let outcome = await inserter(name, keys: keys, field: field).insert(" there", using: .accessibility, into: InsertionTarget())
        #expect(outcome == .failed("the field doesn't take text through Accessibility"))
        #expect(field.text == "Hello")
    }

    @Test func anAccessibilityWriteToAFieldThatSharesNothingIsUnverified() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let field = PretendField(.init(readable: false))
        let keys = PretendKeys(pasteboard: name, field: field)
        let outcome = await inserter(name, keys: keys, field: field).insert(" there", using: .accessibility, into: InsertionTarget())
        #expect(outcome == .inserted(.accessibility, verified: false))
    }

    @Test func keystrokesTypeTheChunksInOrder() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("yours", forType: .string)
        let field = PretendField(.init(text: ""))
        let keys = PretendKeys(pasteboard: name, field: field)
        let outcome = await inserter(name, keys: keys, field: field).insert("hello\nworld", using: .keystrokes, into: InsertionTarget())
        #expect(outcome == .inserted(.keystrokes, verified: true))
        #expect(keys.log.withLock { $0.typed } == [.text("hello"), .newline, .text("world")])
        #expect(field.text == "hello\nworld")
        #expect(pasteboard.string(forType: .string) == "yours")  // Typing leaves the clipboard alone.
    }

    @Test func nothingGoesIntoAPasswordField() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        fill(pasteboard)
        let saved = PasteboardSnapshot(of: pasteboard)
        let secureField = PretendField(.init(role: "AXTextField", subrole: FieldState.secureRole))
        let plainField = PretendField()
        for method in InsertionMethod.allCases {
            // The field says it's a password field…
            let keys = PretendKeys(pasteboard: name, field: secureField)
            #expect(await inserter(name, keys: keys, field: secureField).insert("pw", using: method, into: InsertionTarget()) == .failed("password field"))
            // …or the target found earlier did.
            let others = PretendKeys(pasteboard: name, field: plainField)
            let target = InsertionTarget(isSecure: true)
            #expect(await inserter(name, keys: others, field: plainField).insert("pw", using: method, into: target) == .failed("password field"))
            #expect(keys.log.withLock { $0.pastes.isEmpty && $0.typed.isEmpty })
            #expect(others.log.withLock { $0.pastes.isEmpty && $0.typed.isEmpty })
        }
        #expect(secureField.text == "Hello")
        #expect(plainField.text == "Hello")
        #expect(PasteboardSnapshot(of: pasteboard) == saved)
    }

    @Test func withoutKeyAccessPasteAndTypingFailUntouched() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        fill(pasteboard)
        let saved = PasteboardSnapshot(of: pasteboard)
        let field = PretendField()
        let keys = PretendKeys(canPost: false, pasteboard: name, field: field)
        for method in [InsertionMethod.paste, .keystrokes] {
            #expect(await inserter(name, keys: keys, field: field).insert("words", using: method, into: InsertionTarget()) == .failed(TextInserter.noKeyAccess))
        }
        #expect(field.text == "Hello")
        #expect(PasteboardSnapshot(of: pasteboard) == saved)
    }

    @Test func copyToClipboardIsPlainTextYoursToPaste() async {
        let (pasteboard, name) = privatePasteboard()
        defer { pasteboard.releaseGlobally() }
        let watcher = ClipboardWatcher(name: name, pollEvery: nil)
        let field = PretendField()
        let subject = inserter(name, keys: PretendKeys(pasteboard: name, field: field), field: field, clipboard: watcher)
        await subject.copyToClipboard("copied for you")
        #expect(pasteboard.string(forType: .string) == "copied for you")
        #expect(Set(pasteboard.types ?? []).isDisjoint(with: ClipboardMarkers.notYours))
        // Mindora's own copy isn't "something you copied" for context.
        #expect(await subject.recentClipboard(within: 3) == nil)

        pasteboard.clearContents()
        pasteboard.setString("you copied this", forType: .string)
        watcher.poll()
        #expect(await subject.recentClipboard(within: 3) == "you copied this")
    }
}

// MARK: - Reading the field

@Suite struct FieldReadingTests {
    @Test func changesAreToldFromReadings() {
        let before = FieldState(role: "AXTextArea", value: "Hello", length: 5, selection: .init(location: 5, length: 0))
        var typed = before
        typed.value = "Hello there"
        typed.length = 11
        #expect(FieldState.changed(from: before, to: typed) == true)
        #expect(FieldState.changed(from: before, to: before) == false)

        // Long fields share only their length and caret: a moved caret is a change (a selection
        // replaced by text as long as itself), an unmoved one with the same length isn't.
        let long = FieldState(role: "AXTextArea", length: 50_000, selection: .init(location: 10, length: 4))
        var replaced = long
        replaced.selection = .init(location: 14, length: 0)
        #expect(FieldState.changed(from: long, to: replaced) == true)
        #expect(FieldState.changed(from: long, to: long) == false)

        // Nothing to compare, focus moved elsewhere, or nothing read: can't tell.
        let blank = FieldState(role: "AXGroup")
        #expect(FieldState.changed(from: blank, to: blank) == nil)
        #expect(FieldState.changed(from: before, to: FieldState(role: "AXButton", value: "OK", length: 2)) == nil)
        #expect(FieldState.changed(from: nil, to: before) == nil)
    }

    @Test func passwordFieldsAreKnownByRoleOrSecureInput() {
        #expect(FieldState(role: "AXTextField", subrole: "AXSecureTextField").isSecure)
        #expect(FieldState(role: "AXSecureTextField").isSecure)
        #expect(FieldState(role: "AXTextArea", secureInput: true).isSecure)
        #expect(!FieldState(role: "AXTextField", subrole: "AXSearchField").isSecure)
    }

    @Test func longFieldsAreReadAroundTheCaret() {
        #expect(AccessibilityFocus.window(caret: 10_000, length: 20_000, limit: 4_000) == 7_000)
        #expect(AccessibilityFocus.window(caret: nil, length: 20_000, limit: 4_000) == 16_000)
        #expect(AccessibilityFocus.window(caret: 100, length: 20_000, limit: 4_000) == 0)
        #expect(AccessibilityFocus.window(caret: 19_900, length: 20_000, limit: 4_000) == 16_000)
        #expect(AccessibilityFocus.trimmedEnds("\u{FFFD}abc\u{FFFD}") == "abc")
    }

    @Test func onlyWebAddressesCountAsAPage() {
        #expect(AccessibilityFocus.webURL(URL(string: "https://mail.google.com/mail/u/0/#inbox") as AnyObject?) == "https://mail.google.com/mail/u/0/#inbox")
        #expect(AccessibilityFocus.webURL("http://example.com" as AnyObject?) == "http://example.com")
        #expect(AccessibilityFocus.webURL(URL(string: "file:///Applications/Slack.app/index.html") as AnyObject?) == nil)
        #expect(AccessibilityFocus.webURL("vscode-file://vscode-app/workbench.html" as AnyObject?) == nil)
        #expect(AccessibilityFocus.webURL(nil) == nil)
        #expect(AccessibilityFocus.isBrowser("com.google.Chrome"))
        #expect(AccessibilityFocus.isBrowser("company.thebrowser.dia"))
        #expect(!AccessibilityFocus.isBrowser("com.tinyspeck.slackmacgap"))
    }
}
