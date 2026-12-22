import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MindoraCore
import Synchronization

/// The key above Tab on this keyboard (M3.3): § (code 10) on ISO keyboards, \` (code 50) elsewhere.
public enum KeyboardLayout {
    public static var isISO: Bool {
        KBGetLayoutType(Int16(LMGetKbdType())) == UInt32(kKeyboardISO)
    }

    public static var keyAboveTabCode: Int { isISO ? 10 : 50 }
    public static var keyAboveTabSymbol: String { isISO ? "§" : "`" }
}

/// What the consuming tap does with one key event (pure, so it's tested without a tap).
enum AcceptKeyDecision: Equatable {
    case pass
    /// Passed through; the characters go to the controller for typed-ahead.
    case passTyped(String)
    /// Swallowed, and reported when there's something to report (a key-up isn't).
    case swallow(SuggestionKey?)
    /// ⌥Tab: swallowed, and a real Tab typed in its place.
    case realTab
}

/// A key and its exact modifiers (⌘ ⌃ ⌥ ⇧ only).
struct KeyChord: Equatable, Sendable {
    var code: Int
    var modifiers: Hotkey.Modifiers

    static let relevant: Hotkey.Modifiers = [.command, .control, .option, .shift]

    init(code: Int, modifiers: Hotkey.Modifiers) {
        self.code = code
        self.modifiers = modifiers.intersection(Self.relevant)
    }

    /// `hotkey` with the key above Tab resolved for this keyboard.
    init(_ hotkey: Hotkey, keyAboveTab: Int) {
        let resolved = hotkey.resolvingKeyAboveTab(to: keyAboveTab)
        self.init(code: resolved.code, modifiers: resolved.modifiers)
    }
}

enum AcceptKeyMatcher {
    static let tab = 48
    static let escape = 53

    /// - Parameters:
    ///   - armed: the accept chords while a suggestion shows (nil for one that would insert nothing,
    ///     R2: it passes to the app); nil when disarmed (everything passes).
    ///   - swallowed: key codes whose key-down was swallowed, so their key-up is too.
    /// The number keys 1–5 (ANSI codes), for picking a listed choice with ⌥ (M3.11 labs).
    static let digitCodes = [18: 1, 19: 2, 20: 3, 21: 4, 23: 5]

    static func decide(
        code: Int, modifiers: Hotkey.Modifiers, down: Bool, characters: String?, armed: (word: KeyChord?, all: KeyChord?)?,
        picks: Int = 0, swallowed: inout Set<Int>
    ) -> AcceptKeyDecision {
        if !down {
            return swallowed.remove(code) != nil ? .swallow(nil) : .pass
        }
        guard let armed else { return .pass }
        let chord = KeyChord(code: code, modifiers: modifiers)
        if chord == armed.word {
            swallowed.insert(code)
            return .swallow(.acceptWord)
        }
        if chord == armed.all {
            swallowed.insert(code)
            return .swallow(.acceptAll)
        }
        if code == escape, chord.modifiers.isEmpty {
            swallowed.insert(code)
            return .swallow(.dismiss)
        }
        if code == tab, chord.modifiers == [.option] {
            swallowed.insert(code)
            return .realTab
        }
        // ⌥1… picks a listed choice, only while that many are listed; otherwise the key passes.
        if picks > 0, chord.modifiers == [.option], let number = digitCodes[code], number <= picks {
            swallowed.insert(code)
            return .swallow(.pick(number))
        }
        // Arrows, Home, End and the function keys write private-use characters (U+F700–U+F8FF):
        // they move the caret, they don't type, so they never count as typing into a suggestion.
        guard chord.modifiers.intersection([.command, .control]).isEmpty, let characters, !characters.isEmpty,
            characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) })
        else { return .pass }
        return .passTyped(characters)
    }
}

/// The consuming key tap (M3.3, PLAN.md §8): one active `CGEventTap`, made once and kept disabled
/// until a suggestion shows. Armed, it swallows only the accept keys, plain Esc and ⌥Tab (typing a
/// real Tab instead), and only for keys going to the app the suggestion is in; everything else
/// passes, and typed characters are reported for typed-ahead (never kept). Mindora's own keys pass.
///
/// `@unchecked Sendable`: `observer` is touched only under `observerLock`; the rest is a Mutex.
public final class SuggestionKeyTap: SuggestionKeyCapturing, @unchecked Sendable {
    private struct Armed {
        /// Nil when that key would insert nothing (R2).
        var word: KeyChord?
        var all: KeyChord?
        var pid: pid_t?
        var picks = 0
    }

    private struct State {
        var tap: EventTapThread?
        var continuation: AsyncStream<SuggestionKey>.Continuation?
        var armed: Armed?
        var swallowed: Set<Int> = []
        var frontmost: pid_t?
    }

    /// The state, shared with the tap's handler and the activation observer.
    private final class Shared: Sendable {
        let state = Mutex(State())
    }

    private let shared = Shared()
    private let observerLock = NSLock()
    private var observer: (any NSObjectProtocol)?

    public init() {}

    deinit { stop() }

    public func start() throws -> AsyncStream<SuggestionKey> {
        stop()
        let (stream, continuation) = AsyncStream.makeStream(of: SuggestionKey.self, bufferingPolicy: .bufferingNewest(64))
        let shared = shared
        // Ended by macOS (Accessibility changed): the stream ends, so the controller starts a new tap
        // rather than believing it still holds Tab.
        let tap = try EventTapThread.start(
            name: "dev.mindora.autocomplete.accept", mask: EventTapThread.mask([.keyDown, .keyUp]), listenOnly: false,
            onEnd: { continuation.finish() }
        ) { type, event in
            if event.getIntegerValueField(.eventSourceUserData) == SyntheticKeys.marker { return false }
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let target = pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
            let (decision, reportTo) = shared.state.withLock {
                state -> (AcceptKeyDecision, AsyncStream<SuggestionKey>.Continuation?) in
                // Keys going to another app than the suggestion's pass untouched.
                var armed = state.armed.map { (word: $0.word, all: $0.all) }
                let picks = state.armed?.picks ?? 0
                if let pid = state.armed?.pid, (target != 0 && target != pid) || (state.frontmost.map { $0 != pid } ?? false) {
                    armed = nil
                }
                let decision = AcceptKeyMatcher.decide(
                    code: code, modifiers: Hotkey.Modifiers(rawValue: event.flags.rawValue), down: type == .keyDown,
                    characters: Self.characters(of: event), armed: armed, picks: armed == nil ? 0 : picks, swallowed: &state.swallowed)
                // Disarmed and no key-up still due: off again. Under the lock, so an `arm` racing this
                // key-up can't be undone by a late disable (Tab would then go to the app).
                if state.armed == nil, state.swallowed.isEmpty { state.tap?.setEnabled(false) }
                return (decision, state.continuation)
            }
            switch decision {
            case .pass:
                return false
            case .passTyped(let characters):
                reportTo?.yield(.typed(characters))
                return false
            case .swallow(let key):
                if let key { reportTo?.yield(key) }
                return true
            case .realTab:
                TabCaptureTest.pressTab(option: false)
                reportTo?.yield(.realTab)
                return true
            }
        }
        tap.setEnabled(false)
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            shared.state.withLock { $0.frontmost = pid }
        }
        observerLock.withLock { self.observer = observer }
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        shared.state.withLock {
            $0.tap = tap
            $0.continuation = continuation
            $0.frontmost = frontmost
        }
        continuation.onTermination = { [weak self] _ in self?.stop() }
        return stream
    }

    public func arm(_ map: AcceptKeyMap?) {
        let keyAboveTab = KeyboardLayout.keyAboveTabCode
        let armed = map.map { map in
            Armed(
                word: map.wordInserts ? KeyChord(map.acceptWord, keyAboveTab: keyAboveTab) : nil,
                all: map.allInserts ? KeyChord(map.acceptAll, keyAboveTab: keyAboveTab) : nil,
                pid: map.bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.processIdentifier },
                picks: map.picks)
        }
        shared.state.withLock { state in
            state.armed = armed
            // Disarmed, it stays on only until a swallowed key's key-up has been taken too. Under
            // the lock, ordered with the handler's own disable.
            state.tap?.setEnabled(armed != nil || !state.swallowed.isEmpty)
        }
    }

    /// The key again, for the app: down and up, tagged with `SyntheticKeys.marker` so this tap and the
    /// listen-only one let it by.
    public func replay(_ key: Hotkey) {
        let resolved = key.resolvingKeyAboveTab(to: KeyboardLayout.keyAboveTabCode)
        guard let code = CGKeyCode(exactly: resolved.code) else { return }  // Not a key code (Q2).
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = SyntheticKeys.marker
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            event.flags = CGEventFlags(rawValue: resolved.modifiers.intersection(KeyChord.relevant).rawValue)
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticKeys.marker)
            event.post(tap: .cghidEventTap)
        }
    }

    public func stop() {
        let (tap, continuation) = shared.state.withLock { state -> (EventTapThread?, AsyncStream<SuggestionKey>.Continuation?) in
            defer { state = State() }
            return (state.tap, state.continuation)
        }
        tap?.stop()
        continuation?.finish()
        let observer = observerLock.withLock { () -> (any NSObjectProtocol)? in
            defer { self.observer = nil }
            return self.observer
        }
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    private static func characters(of event: CGEvent) -> String? {
        var length = 0
        var units = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
        guard length > 0 else { return nil }
        return String(utf16CodeUnits: units, count: min(length, units.count))
    }
}
