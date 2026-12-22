import AppKit
import Carbon.HIToolbox
import Foundation
import MindoraCore
import NaturalLanguage
import Synchronization

/// Autocomplete's global shortcuts (M3.3) as Carbon hot keys (`RegisterEventHotKey`): system-wide
/// without a key tap, and only the registered chords themselves are consumed. The key above Tab is
/// resolved for this keyboard. Suspended while Settings records a key.
public final class CarbonShortcuts: GlobalShortcutRegistering {
    public init() {}

    public func register(_ keys: [AutocompleteShortcut: Hotkey]) async -> AsyncStream<AutocompleteShortcut> {
        let (stream, continuation) = AsyncStream.makeStream(of: AutocompleteShortcut.self, bufferingPolicy: .bufferingNewest(8))
        await MainActor.run { CarbonHotKeys.shared.register(keys, continuation: continuation) }
        return stream
    }

    public func suspend(_ suspended: Bool) async {
        await MainActor.run { CarbonHotKeys.shared.setSuspended(suspended) }
    }
}

/// Carbon's modifier bits for a hot key.
enum CarbonModifiers {
    static func from(_ modifiers: Hotkey.Modifiers) -> UInt32 {
        var bits: UInt32 = 0
        if modifiers.contains(.command) { bits |= UInt32(cmdKey) }
        if modifiers.contains(.option) { bits |= UInt32(optionKey) }
        if modifiers.contains(.control) { bits |= UInt32(controlKey) }
        if modifiers.contains(.shift) { bits |= UInt32(shiftKey) }
        return bits
    }
}

@MainActor
final class CarbonHotKeys {
    static let shared = CarbonHotKeys()
    /// "MNDA".
    nonisolated static let signature: OSType = 0x4D4E_4441

    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private var actions: [UInt32: AutocompleteShortcut] = [:]
    private var keys: [AutocompleteShortcut: Hotkey] = [:]
    private var continuation: AsyncStream<AutocompleteShortcut>.Continuation?
    private var suspended = false

    func register(_ keys: [AutocompleteShortcut: Hotkey], continuation: AsyncStream<AutocompleteShortcut>.Continuation) {
        self.continuation?.finish()
        self.continuation = continuation
        self.keys = keys
        installHandler()
        apply()
    }

    func setSuspended(_ suspended: Bool) {
        self.suspended = suspended
        apply()
    }

    private func apply() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []
        actions = [:]
        guard !suspended else { return }
        let keyAboveTab = KeyboardLayout.keyAboveTabCode
        for (index, (action, hotkey)) in keys.sorted(by: { $0.key.rawValue < $1.key.rawValue }).enumerated() where hotkey.kind == .key {
            let resolved = hotkey.resolvingKeyAboveTab(to: keyAboveTab)
            // A hand-edited config can hold any number: one that isn't a key code is skipped (Q2),
            // where the plain conversion crashed at every launch.
            guard let code = UInt32(exactly: resolved.code) else { continue }
            let id = UInt32(index + 1)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                code, CarbonModifiers.from(resolved.modifiers), EventHotKeyID(signature: Self.signature, id: id),
                GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                refs.append(ref)
                actions[id] = action
            }
        }
    }

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), carbonHotKeyPressed, 1, &spec, nil, &handler)
    }

    fileprivate func fire(_ id: UInt32) {
        guard let action = actions[id] else { return }
        continuation?.yield(action)
    }
}

private func carbonHotKeyPressed(_ next: EventHandlerCallRef?, _ event: EventRef?, _ data: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
    guard status == noErr, id.signature == CarbonHotKeys.signature else { return OSStatus(eventNotHandledErr) }
    MainActor.assumeIsolated { CarbonHotKeys.shared.fire(id.id) }
    return noErr
}

/// The typo guard (M3.3) and spelling fixes (M3.3b): `NSSpellChecker` on the main actor. A finished
/// word is a typo when the checker flags it; a word still being typed only when it's flagged and no
/// word starts with it. Learned words (yours, system-wide) are never flagged.
public struct SpellChecker: SpellChecking {
    public init() {}

    public func looksMisspelled(_ word: String, partial: Bool) async -> Bool {
        await MainActor.run {
            let checker = NSSpellChecker.shared
            if checker.hasLearnedWord(word) { return false }
            let range = checker.checkSpelling(of: word, startingAt: 0)
            guard range.location != NSNotFound, range.length > 0 else { return false }
            guard partial else { return true }
            let whole = NSRange(location: 0, length: (word as NSString).length)
            let completions = checker.completions(forPartialWordRange: whole, in: word, language: nil, inSpellDocumentWithTag: 0) ?? []
            return completions.isEmpty
        }
    }

    /// The checker's own correction in the text's language, else its first guess.
    public func correction(for word: String, sample: String) async -> String? {
        let detected = SpellingLanguage.detect(sample)
        return await MainActor.run {
            let checker = NSSpellChecker.shared
            guard !checker.hasLearnedWord(word) else { return nil }
            let language = SpellingLanguage.pick(detected, available: checker.availableLanguages, current: checker.language())
            let whole = NSRange(location: 0, length: (word as NSString).length)
            let flagged = checker.checkSpelling(
                of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
            guard flagged.location != NSNotFound, flagged.length > 0 else { return nil }
            if let fix = checker.correction(forWordRange: whole, in: word, language: language, inSpellDocumentWithTag: 0), !fix.isEmpty {
                return fix
            }
            return checker.guesses(forWordRange: whole, in: word, language: language, inSpellDocumentWithTag: 0)?.first
        }
    }

    public func learn(_ word: String) async {
        await MainActor.run { NSSpellChecker.shared.learnWord(word) }
    }
}

/// Which spelling language a field's text is in (M3.3b).
enum SpellingLanguage {
    /// The dominant language of `sample` ("en", "de"), when there's enough text to tell.
    static func detect(_ sample: String) -> String? {
        guard sample.count >= 20 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let language = recognizer.dominantLanguage, language != .undetermined,
            (recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0) >= 0.6
        else { return nil }
        return language.rawValue
    }

    /// The checker's language for `detected`: the current one when it already matches (keeps
    /// "en_GB" rather than "en"), else the first available one of that language, else the current.
    static func pick(_ detected: String?, available: [String], current: String) -> String {
        guard let detected else { return current }
        func base(_ code: String) -> String { String(code.split(whereSeparator: { $0 == "_" || $0 == "-" }).first ?? Substring(code)).lowercased() }
        if base(current) == base(detected) { return current }
        return available.first { base($0) == base(detected) } ?? current
    }
}
