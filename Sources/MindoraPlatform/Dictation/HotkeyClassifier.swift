import Foundation
import MindoraCore

// The hotkey tap's decisions (M2.1), kept apart from the tap so they can be tested without one:
// an event, the hotkey and what's held in, the event to report and whether to swallow it out.

/// One keyboard or mouse event as `HotkeyTap` sees it.
struct HotkeyInput: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case keyDown, keyUp, flagsChanged
        /// Any button's down or up: left, right or another.
        case mouseDown, mouseUp
        /// A drag with a button other than left or right held.
        case mouseDragged
    }

    var kind: Kind
    /// The virtual key code, for key and modifier events.
    var keyCode: Int = 0
    /// `CGEventFlags`' raw bits, the device-dependent ones (which side) included.
    var flags: UInt64 = 0
    /// A key-down repeated by a held key.
    var isAutorepeat = false
    /// For mouse events, CGEvent's numbering: 0 left, 1 right, 2 middle, 3 and up the side buttons.
    var button: Int = 0
    /// Seconds on the clock `HotkeyEvent` uses.
    var time: Double = 0
}

/// What the tap remembers between events.
struct HotkeyTapState: Sendable, Equatable {
    enum Hold: Sendable, Equatable {
        case up
        /// Pressed was reported; nothing else has happened since.
        case down
        /// Pressed was reported, then other input (once per press).
        case interrupted
        /// A modifier hotkey that went down with other modifiers held: part of a shortcut, so
        /// nothing is reported for it, not even its release.
        case ignored
    }

    var hold = Hold.up
    /// An Esc key-down was swallowed, so its repeats and its key-up are too.
    var escapeDown = false
    /// Mouse buttons down (bit n: button n): a modifier pressed mid-drag (⌥-drag to copy) belongs
    /// to the drag, not to dictation.
    var buttonsDown: UInt32 = 0
}

/// The outcome for one event.
struct HotkeyDecision: Sendable, Equatable {
    var event: HotkeyEvent?
    /// Swallow it: the app underneath never sees it.
    var consume: Bool
    var state: HotkeyTapState
}

enum HotkeyClassifier {
    static let escapeKeyCode = 53

    // `CGEventFlags` masks (IOLLEvent.h), so this file needs no CoreGraphics.
    static let commandFlag: UInt64 = 0x0010_0000
    /// The flags a key chord is matched on: ⇧ ⌃ ⌥ ⌘ and fn. Caps Lock and the keypad bit aren't.
    static let chordFlags = Hotkey.Modifiers([.shift, .control, .option, .command, .function]).rawValue

    /// Each side's own device-dependent bit (`NX_DEVICE…KEYMASK`) and the other side's. Fn has none.
    static let deviceBits: [Int: (own: UInt64, otherSide: UInt64)] = [
        55: (0x08, 0x10), 54: (0x10, 0x08),  // Left ⌘, Right ⌘
        56: (0x02, 0x04), 60: (0x04, 0x02),  // Left ⇧, Right ⇧
        58: (0x20, 0x40), 61: (0x40, 0x20),  // Left ⌥, Right ⌥
        59: (0x01, 0x2000), 62: (0x2000, 0x01),  // Left ⌃, Right ⌃
    ]

    /// Keys whose events carry the fn flag whether or not Fn is held: F1–F20, the arrows, Home,
    /// End, Page Up and Down, Forward Delete and Help. Their chords ignore fn.
    static let keysWithFnFlag: Set<Int> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
        123, 124, 125, 126, 115, 119, 116, 121, 117, 114,
    ]

    /// Whether the modifier key `code` is down in `flags`. Its own side's bit decides; events made
    /// without device bits (some synthetic ones) fall back to the shared flag, unless the other
    /// side's bit explains it (Left ⌥ still held after Right ⌥ went up).
    static func isModifierDown(_ code: Int, flags: UInt64) -> Bool {
        guard let key = Hotkey.modifierKeys[code] else { return false }
        let shared = flags & key.flag.rawValue != 0
        guard let bits = deviceBits[code] else { return shared }
        if flags & bits.own != 0 { return true }
        return shared && flags & bits.otherSide == 0
    }

    /// ⇧ ⌃ ⌥ ⌘: the modifiers that make a modifier hotkey's press part of a shortcut. Not fn, which
    /// arrow and function keys set on their own events.
    static let shortcutFlags = Hotkey.Modifiers([.shift, .control, .option, .command]).rawValue

    /// Modifiers other than `code` held in `flags`, the other side of the same one included.
    static func otherModifiersHeld(besides code: Int, flags: UInt64) -> Bool {
        guard let key = Hotkey.modifierKeys[code] else { return false }
        if flags & (shortcutFlags & ~key.flag.rawValue) != 0 { return true }
        if let bits = deviceBits[code], flags & bits.otherSide != 0 { return true }
        return false
    }

    /// Exactly `required` held for the key `keyCode`, Caps Lock aside.
    static func modifiersMatch(_ flags: UInt64, required: Hotkey.Modifiers, keyCode: Int) -> Bool {
        var mask = chordFlags
        if keysWithFnFlag.contains(keyCode) { mask &= ~Hotkey.Modifiers.function.rawValue }
        return flags & mask == required.rawValue & mask
    }

    /// Decides one event. Pure: the tap keeps `state` between calls.
    static func classify(_ input: HotkeyInput, hotkey: Hotkey, escapeCapture: Bool, state: HotkeyTapState) -> HotkeyDecision {
        var state = state
        let escapeIsHotkey = hotkey.kind == .key && hotkey.code == escapeKeyCode

        // An Esc press that was swallowed stays swallowed: its repeats and its key-up.
        if !escapeIsHotkey, input.keyCode == escapeKeyCode, state.escapeDown {
            switch input.kind {
            case .keyUp:
                state.escapeDown = false
                return HotkeyDecision(event: nil, consume: true, state: state)
            case .keyDown where input.isAutorepeat:
                return HotkeyDecision(event: nil, consume: true, state: state)
            case .keyDown:
                state.escapeDown = false  // A new press: the last one's key-up went missing.
            default:
                break
            }
        }

        // Which buttons are down, so a modifier pressed mid-drag is known for what it is.
        if input.kind == .mouseDown || input.kind == .mouseUp, (0..<32).contains(input.button) {
            let bit = UInt32(1) << UInt32(input.button)
            if input.kind == .mouseDown { state.buttonsDown |= bit } else { state.buttonsDown &= ~bit }
        }

        switch hotkey.kind {
        case .modifier:
            if input.kind == .flagsChanged, input.keyCode == hotkey.code {
                return modifierChanged(input, hotkey: hotkey, state: state)
            }
        case .key:
            if input.keyCode == hotkey.code, input.kind == .keyDown || input.kind == .keyUp {
                return chordKey(input, hotkey: hotkey, state: state)
            }
        case .mouse:
            // Left and right clicks are never a hotkey: swallowing them would take the mouse away.
            if hotkey.code >= 2, input.button == hotkey.code, input.kind == .mouseDown || input.kind == .mouseUp || input.kind == .mouseDragged {
                return mouseButton(input, state: state)
            }
        }

        // Esc during a dictation cancels it, and the app doesn't see it; ⌘ keeps it the app's
        // (⌥⌘Esc must always reach Force Quit).
        if escapeCapture, !escapeIsHotkey, input.kind == .keyDown, input.keyCode == escapeKeyCode, input.flags & commandFlag == 0 {
            state.escapeDown = true
            if hotkey.kind == .modifier, state.hold == .down { state.hold = .interrupted }
            return HotkeyDecision(event: input.isAutorepeat ? nil : .escape(at: input.time), consume: true, state: state)
        }

        // Anything else while a modifier hotkey is down means it was a shortcut.
        if hotkey.kind == .modifier, state.hold != .up, isOtherInput(input, hotkey: hotkey) {
            // Another modifier's event carries the whole modifier state: if the hotkey isn't in it,
            // its own release went missing (the tap was off for a moment).
            if input.kind == .flagsChanged, !isModifierDown(hotkey.code, flags: input.flags) {
                let reported = state.hold != .ignored
                state.hold = .up
                return HotkeyDecision(event: reported ? .released(at: input.time) : nil, consume: false, state: state)
            }
            if state.hold == .down {
                state.hold = .interrupted
                return HotkeyDecision(event: .otherInput(at: input.time), consume: false, state: state)
            }
        }
        return HotkeyDecision(event: nil, consume: false, state: state)
    }

    /// After the tap was off (macOS disables a tap it thinks is slow), the hotkey's, Esc's and the
    /// mouse buttons' real state now: a release that went missing is reported.
    static func resync(
        hotkey: Hotkey, state: HotkeyTapState, hotkeyDown: Bool, escapeDown: Bool, buttonsDown: UInt32, time: Double
    ) -> HotkeyDecision {
        var state = state
        state.buttonsDown = buttonsDown
        var event: HotkeyEvent?
        if state.hold != .up, !hotkeyDown {
            if state.hold != .ignored { event = .released(at: time) }
            state.hold = .up
        }
        if state.escapeDown, !escapeDown { state.escapeDown = false }
        return HotkeyDecision(event: event, consume: false, state: state)
    }

    /// A modifier hotkey's own key changed: never swallowed, so ⌥-characters and shortcuts still work.
    private static func modifierChanged(_ input: HotkeyInput, hotkey: Hotkey, state: HotkeyTapState) -> HotkeyDecision {
        var state = state
        let down = isModifierDown(hotkey.code, flags: input.flags)
        var event: HotkeyEvent?
        switch (down, state.hold) {
        case (true, .up):
            // ⌘ already held and then Right ⌥: the start of ⌘⌥-something, not a dictation. Likewise
            // with a mouse button held: ⌥ pressed mid-drag.
            if otherModifiersHeld(besides: hotkey.code, flags: input.flags) || state.buttonsDown != 0 {
                state.hold = .ignored
            } else {
                state.hold = .down
                event = .pressed(at: input.time)
            }
        case (true, _), (false, .up):
            break  // No change.
        case (false, .ignored):
            state.hold = .up
        case (false, .down), (false, .interrupted):
            state.hold = .up
            event = .released(at: input.time)
        }
        return HotkeyDecision(event: event, consume: false, state: state)
    }

    /// The chord's key: swallowed from its down (with exactly its modifiers) through its repeats to
    /// its up, which ends it even when the modifiers were let go first.
    private static func chordKey(_ input: HotkeyInput, hotkey: Hotkey, state: HotkeyTapState) -> HotkeyDecision {
        var state = state
        if input.kind == .keyDown {
            if state.hold != .up { return HotkeyDecision(event: nil, consume: true, state: state) }  // A repeat.
            // A repeat of a key held before the modifiers isn't a press.
            guard !input.isAutorepeat, modifiersMatch(input.flags, required: hotkey.modifiers, keyCode: input.keyCode) else {
                return HotkeyDecision(event: nil, consume: false, state: state)
            }
            state.hold = .down
            return HotkeyDecision(event: .pressed(at: input.time), consume: true, state: state)
        }
        // A key-up the tap didn't see go down belongs to the app.
        guard state.hold != .up else { return HotkeyDecision(event: nil, consume: false, state: state) }
        state.hold = .up
        return HotkeyDecision(event: .released(at: input.time), consume: true, state: state)
    }

    /// The hotkey's mouse button: swallowed down, drags and up.
    private static func mouseButton(_ input: HotkeyInput, state: HotkeyTapState) -> HotkeyDecision {
        var state = state
        switch input.kind {
        case .mouseDown:
            if state.hold != .up { return HotkeyDecision(event: nil, consume: true, state: state) }
            state.hold = .down
            return HotkeyDecision(event: .pressed(at: input.time), consume: true, state: state)
        case .mouseUp:
            guard state.hold != .up else { return HotkeyDecision(event: nil, consume: false, state: state) }
            state.hold = .up
            return HotkeyDecision(event: .released(at: input.time), consume: true, state: state)
        default:  // A drag: the app never saw this button go down.
            return HotkeyDecision(event: nil, consume: state.hold != .up, state: state)
        }
    }

    /// A key, another modifier or a click.
    private static func isOtherInput(_ input: HotkeyInput, hotkey: Hotkey) -> Bool {
        switch input.kind {
        case .keyDown, .mouseDown: true
        case .flagsChanged: input.keyCode != hotkey.code
        case .keyUp, .mouseUp, .mouseDragged: false
        }
    }
}
