import Foundation

// The settings M3.3 adds to `autocomplete`: how long suggestions run, the accept keys, Escape,
// and the global shortcuts. Read leniently, like the rest of the section.

/// How long a suggestion runs (M3.3): mapped to a token limit, stop rules and a cap in words.
public enum CompletionLength: String, Codable, Sendable, CaseIterable {
    /// Only the rest of the word at the caret (or the next word after a space).
    case word
    /// One or two words.
    case short
    /// Two to four words: the default.
    case medium
    /// Up to the end of the sentence.
    case long

    public var label: String {
        switch self {
        case .word: "Current word only"
        case .short: "Short (1–2 words)"
        case .medium: "Medium (2–4 words)"
        case .long: "Long (a sentence)"
        }
    }

    /// A step shorter (M3.8, on battery): long → medium → short → word.
    public var shorter: CompletionLength {
        switch self {
        case .long: .medium
        case .medium: .short
        case .short, .word: .word
        }
    }

    /// Tokens the engine may generate.
    public var maxTokens: Int {
        switch self {
        case .word: 4
        case .short: 6
        case .medium: 10
        case .long: 24
        }
    }

    /// A phrase of this length, silent when the model is unsure (R5a's confidence gate).
    public var stopRules: CompletionStopRules {
        var rules = CompletionStopRules.confidentPhrase
        rules.maxCharacters = self == .long ? 140 : 80
        return rules
    }

    /// The most words shown; nil for no cap. At mid-word, the rest of the word at the caret is free.
    public var wordLimit: Int? {
        switch self {
        case .word: 1
        case .short: 2
        case .medium: 4
        case .long: nil
        }
    }

    /// `suggestion` cut to `wordLimit` words. `midWord`: the text before the caret ends inside a
    /// word, so a suggestion that starts without a space first finishes that word, which doesn't
    /// count (for `word`, it's all there is).
    public func trim(_ suggestion: String, midWord: Bool) -> String {
        guard var limit = wordLimit else { return suggestion }
        let finishesWord = midWord && !(suggestion.first?.isWhitespace ?? true)
        if finishesWord {
            if self == .word {
                return String(suggestion.prefix { !$0.isWhitespace })
            }
            limit += 1
        }
        var words = 0
        var inWord = false
        var end = suggestion.endIndex
        for index in suggestion.indices {
            let character = suggestion[index]
            if character.isWhitespace {
                if inWord, words == limit {
                    end = index
                    break
                }
                inWord = false
            } else if !inWord {
                inWord = true
                words += 1
            }
        }
        return String(suggestion[..<end])
    }
}

/// When trailing punctuation goes in with an accepted word (M3.3). Punctuation left out stays in
/// the suggestion, to be taken with the next key.
public enum TrailingPunctuation: String, Codable, Sendable, CaseIterable {
    case never
    /// Only when the whole suggestion is taken: the default.
    case withFull
    case always

    public var label: String {
        switch self {
        case .never: "Never"
        case .withFull: "Only with a full completion"
        case .always: "Always"
        }
    }
}

/// What Escape does while a suggestion shows (M3.3). A second Escape goes to the app.
public enum EscapeAction: String, Codable, Sendable, CaseIterable {
    /// Hide it and pause completions for `pauseSeconds`.
    case pause
    /// Hide only this suggestion.
    case hide

    public var label: String {
        switch self {
        case .pause: "Pause completions for a few seconds"
        case .hide: "Hide this suggestion only"
        }
    }
}

/// The global shortcuts (M3.3).
public enum AutocompleteShortcut: String, Codable, Sendable, CaseIterable, Hashable {
    /// Complete now, even where Mindora didn't see typing.
    case force
    /// Completions off (or on) in the frontmost app for a few minutes.
    case appToggle
    /// Completions off or on everywhere (`autocomplete.enabled`).
    case globalToggle
}

extension Hotkey {
    /// Code -1: the key above Tab, \` on ANSI keyboards (code 50) and § on ISO ones (code 10). The
    /// platform resolves it when it arms a tap or registers a shortcut.
    public static let keyAboveTabCode = -1

    public static let tab = Hotkey(kind: .key, code: 48)
    public static let keyAboveTab = Hotkey(kind: .key, code: keyAboveTabCode)

    /// This key with the key above Tab resolved to `code`.
    public func resolvingKeyAboveTab(to code: Int) -> Hotkey {
        guard self.code == Self.keyAboveTabCode, kind == .key else { return self }
        return Hotkey(kind: kind, code: code, modifiers: modifiers)
    }

    /// `label`, with the key above Tab shown as `symbol` (\` or §).
    public func label(keyAboveTab symbol: String) -> String {
        guard code == Self.keyAboveTabCode, kind == .key else { return label }
        return modifiers.symbols + symbol
    }
}

/// Accept keys, Escape and the global shortcuts (`autocomplete.shortcuts`, M3.3).
///
/// `force`, `appToggle` and `globalToggle` read `null` as turned off and a missing key as the
/// default, so a shortcut you turned off stays off.
public struct AutocompleteShortcuts: Codable, Sendable, Equatable {
    /// Takes the next word: Tab.
    public var acceptWord = Hotkey.tab
    /// The next word also takes the space after it.
    public var wordAddsSpace = false
    /// Takes the whole suggestion: the key above Tab.
    public var acceptAll = Hotkey.keyAboveTab
    public var punctuation = TrailingPunctuation.withFull
    public var escape = EscapeAction.pause
    /// How long Escape pauses completions.
    public var pauseSeconds = 5
    /// ⌃ and the key above Tab.
    public var force: Hotkey? = Self.defaultForce
    /// ⌃⌥⌘ and the key above Tab.
    public var appToggle: Hotkey? = Self.defaultAppToggle
    /// How long the app toggle lasts.
    public var appToggleMinutes = 10
    /// Unset until you record one.
    public var globalToggle: Hotkey?

    public static let defaultForce = Hotkey(kind: .key, code: Hotkey.keyAboveTabCode, modifiers: [.control])
    public static let defaultAppToggle = Hotkey(kind: .key, code: Hotkey.keyAboveTabCode, modifiers: [.control, .option, .command])
    public static let pauseRange = 1...120
    public static let minutesRange = 1...240

    public init() {}

    /// The global shortcuts that are set.
    public var global: [AutocompleteShortcut: Hotkey] {
        var keys: [AutocompleteShortcut: Hotkey] = [:]
        keys[.force] = force
        keys[.appToggle] = appToggle
        keys[.globalToggle] = globalToggle
        return keys
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AutocompleteShortcuts()
        func key(_ name: CodingKeys) -> Hotkey? { (try? c.decodeIfPresent(Hotkey.self, forKey: name)).flatMap { $0 } }
        // A shortcut that's present but null (or unreadable) is off; a missing one keeps its default.
        func optional(_ name: CodingKeys, _ fallback: Hotkey?) -> Hotkey? {
            guard c.contains(name) else { return fallback }
            if (try? c.decodeNil(forKey: name)) == true { return nil }
            return key(name) ?? fallback
        }
        acceptWord = key(.acceptWord).flatMap { $0.kind == .key ? $0 : nil } ?? defaults.acceptWord
        wordAddsSpace = (try? c.decodeIfPresent(Bool.self, forKey: .wordAddsSpace)) ?? defaults.wordAddsSpace
        acceptAll = key(.acceptAll).flatMap { $0.kind == .key ? $0 : nil } ?? defaults.acceptAll
        punctuation = (try? c.decodeIfPresent(TrailingPunctuation.self, forKey: .punctuation)) ?? defaults.punctuation
        escape = (try? c.decodeIfPresent(EscapeAction.self, forKey: .escape)) ?? defaults.escape
        let pause = (try? c.decodeIfPresent(Int.self, forKey: .pauseSeconds)) ?? defaults.pauseSeconds
        pauseSeconds = min(max(pause, Self.pauseRange.lowerBound), Self.pauseRange.upperBound)
        force = optional(.force, defaults.force)
        appToggle = optional(.appToggle, defaults.appToggle)
        let minutes = (try? c.decodeIfPresent(Int.self, forKey: .appToggleMinutes)) ?? defaults.appToggleMinutes
        appToggleMinutes = min(max(minutes, Self.minutesRange.lowerBound), Self.minutesRange.upperBound)
        globalToggle = optional(.globalToggle, defaults.globalToggle)
    }

    /// Optional shortcuts are written as `null` when off, so they stay off.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(acceptWord, forKey: .acceptWord)
        try c.encode(wordAddsSpace, forKey: .wordAddsSpace)
        try c.encode(acceptAll, forKey: .acceptAll)
        try c.encode(punctuation, forKey: .punctuation)
        try c.encode(escape, forKey: .escape)
        try c.encode(pauseSeconds, forKey: .pauseSeconds)
        try c.encode(force, forKey: .force)
        try c.encode(appToggle, forKey: .appToggle)
        try c.encode(appToggleMinutes, forKey: .appToggleMinutes)
        try c.encode(globalToggle, forKey: .globalToggle)
    }

    enum CodingKeys: String, CodingKey {
        case acceptWord, wordAddsSpace, acceptAll, punctuation, escape, pauseSeconds, force, appToggle, appToggleMinutes, globalToggle
    }
}
