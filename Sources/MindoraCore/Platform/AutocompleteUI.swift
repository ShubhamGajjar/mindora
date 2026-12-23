import Foundation

// Autocomplete's on-screen and keyboard parts (M3.3): the ghost text and mirror card, the
// consuming key tap armed while a suggestion shows, the global shortcuts and the spell checker.
// Suggestion text passes to the presenter to be drawn and to nothing else; none of it is logged.

/// What the presenter draws: a suggestion anchored to the caret or the field.
public struct SuggestionDisplay: Sendable, Equatable {
    /// What's left to show after the caret.
    public var text: String
    /// Typed or accepted characters the last reading's caret doesn't include yet: the ghost moves
    /// right by their width so it stays after the caret until the next reading.
    public var typedAhead: String
    public var caret: ScreenRect?
    public var fieldFrame: ScreenRect?
    public var placement: CaretTrust.Placement
    public var font: FieldFont?
    /// Text follows the caret on its line (complete inside text): inline would overlap it, so the
    /// presenter uses the mirror card.
    public var textAfterOnLine: Bool
    /// The accept keys' labels, for the mirror card's hint ("⇥ word · \` all").
    public var hint: String?
    /// A spelling fix instead of a completion (M3.3b): the typed word struck through, then the fix.
    /// `text` holds the fix too, for a presenter that can't draw this.
    public var spelling: SpellingDisplay?
    /// The last few words before the caret on its line, for the card when inline isn't possible: the
    /// suggestion is drawn after them, as it would be in the field. Shown on screen only, never stored.
    public var lead: String
    /// The accept keys' labels for the card's chips ("Tab", "`").
    public var wordKey: String
    public var allKey: String
    /// A numbered list under the suggestion (M3.11 labs): its alternatives, or synonyms for the
    /// selected word, picked with ⌥1, ⌥2…
    public var choices: [String]
    /// Whether each accept key would insert something (UI6 review fix): the card lists only keys
    /// that do, since an unarmed key goes to the app.
    public var wordArmed: Bool
    public var allArmed: Bool
    /// The app it shows in, for the mark's "Turn off in <app>" (nil: the choice isn't offered).
    public var bundleID: String?
    public var appName: String?

    public init(
        text: String, typedAhead: String = "", caret: ScreenRect?, fieldFrame: ScreenRect?, placement: CaretTrust.Placement,
        font: FieldFont? = nil, textAfterOnLine: Bool = false, hint: String? = nil, spelling: SpellingDisplay? = nil,
        lead: String = "", wordKey: String = "Tab", allKey: String = "`", choices: [String] = [], wordArmed: Bool = true, allArmed: Bool = true,
        bundleID: String? = nil, appName: String? = nil
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.wordArmed = wordArmed
        self.allArmed = allArmed
        self.choices = choices
        self.lead = lead
        self.wordKey = wordKey
        self.allKey = allKey
        self.text = text
        self.typedAhead = typedAhead
        self.caret = caret
        self.fieldFrame = fieldFrame
        self.placement = placement
        self.font = font
        self.textAfterOnLine = textAfterOnLine
        self.hint = hint
        self.spelling = spelling
    }
}

/// A spelling fix on screen (M3.3b): "~~recieve~~ receive".
public struct SpellingDisplay: Sendable, Equatable {
    /// The word as typed, drawn struck through.
    public var word: String
    /// The fix, drawn slightly emphasized.
    public var fix: String
    /// "Learn spelling" is offered: not for an emoji (M3.7 review fix: it saved ":)" as a word).
    public var learnable: Bool

    public init(word: String, fix: String, learnable: Bool = true) {
        self.word = word
        self.fix = fix
        self.learnable = learnable
    }
}

/// The accessory button by the focused field (M3.3, optional).
public struct AccessoryDisplay: Sendable, Equatable {
    public var fieldFrame: ScreenRect
    public var bundleID: String
    public var appName: String?
    /// Completions are paused in this app (the menu offers Resume).
    public var pausedHere: Bool
    /// Completions are paused everywhere.
    public var pausedEverywhere: Bool

    public init(fieldFrame: ScreenRect, bundleID: String, appName: String?, pausedHere: Bool, pausedEverywhere: Bool) {
        self.fieldFrame = fieldFrame
        self.bundleID = bundleID
        self.appName = appName
        self.pausedHere = pausedHere
        self.pausedEverywhere = pausedEverywhere
    }
}

/// The selection toolbar (M3.12): chips for what can be done with the selected text, and a
/// rewrite's answer once asked. Selected text and answers pass to the presenter to be drawn and to
/// nothing else; none of it is logged.
public struct SelectionToolbarDisplay: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// The chips, waiting for a click.
        case ready
        /// A rewrite is being asked for.
        case working(SelectionAction)
        /// The rewrite's answer, to accept or drop.
        case result(SelectionAction, String)
        /// Why it couldn't be done ("No model for rewriting…").
        case failed(String)
    }

    /// The selection's line: the toolbar goes under it.
    public var caret: ScreenRect?
    public var fieldFrame: ScreenRect?
    /// The selected text, without its end punctuation for a word or phrase.
    public var selected: String
    public var kind: SelectionKind
    public var actions: [SelectionAction]
    /// A word's or phrase's synonyms, as chips (⌥1… pick them).
    public var synonyms: [String]
    public var state: State
    /// The accept key's label ("Tab").
    public var acceptKey: String
    /// The app it shows in, for the mark's "Turn off in <app>" (nil: the choice isn't offered).
    public var bundleID: String?
    public var appName: String?

    public init(
        caret: ScreenRect?, fieldFrame: ScreenRect?, selected: String, kind: SelectionKind, actions: [SelectionAction],
        synonyms: [String] = [], state: State = .ready, acceptKey: String = "Tab", bundleID: String? = nil, appName: String? = nil
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.caret = caret
        self.fieldFrame = fieldFrame
        self.selected = selected
        self.kind = kind
        self.actions = actions
        self.synonyms = synonyms
        self.state = state
        self.acceptKey = acceptKey
    }
}

/// What happened on screen that the controller must know about.
public enum PresenterEvent: Sendable, Equatable {
    /// Another app came to the front: everything was hidden.
    case appChanged
    case pauseApp(String)
    case resumeApp(String)
    case pauseEverywhere
    case resumeEverywhere
    case openSettings
    /// "Never in <app>…" (UI6): autocomplete off in that app for good, your rule in Context.
    case neverInApp(String)
    /// "Learn spelling" on the mirror card or the accessory menu (M3.3b): the fix's word is
    /// correct; dismiss the fix and never flag it again.
    case learnSpelling(String)
    /// A chip on the selection toolbar (M3.12).
    case selectionAction(SelectionAction)
    /// A synonym chip: it replaces the selection.
    case selectionPick(String)
    /// Accept on the toolbar: the rewrite replaces the selection.
    case selectionAccept
    /// The toolbar was closed (Esc).
    case selectionDismiss
    /// "Turn off for 5 min" from the overlay's mark: no suggestions or toolbar anywhere for that
    /// long, then back on its own.
    case pauseFor(minutes: Int)
}

/// Draws suggestions: ghost text in a click-through, non-activating panel at the caret, or a
/// mirror card by the field; and the optional accessory button. Hidden from screen sharing.
public protocol SuggestionPresenting: Sendable {
    func show(_ display: SuggestionDisplay) async
    func hide() async
    /// nil hides it.
    func showAccessory(_ accessory: AccessoryDisplay?) async
    /// The selection toolbar (M3.12); nil hides it.
    func showSelection(_ display: SelectionToolbarDisplay?) async
    func events() -> AsyncStream<PresenterEvent>
    /// A suggestion went in: the next word, or all of it (B14: Accept all is a commit point).
    func accepted(all: Bool) async
}

/// Shows suggestions in the notch (M3.14).
@MainActor
public protocol NotchSuggesting: AnyObject, Sendable {
    /// Every suggestion is offered to the notch first; otherwise only one that can't go inline.
    var always: Bool { get }
    /// Shows it and returns true, or false when it must be drawn in the app (there's no notch here,
    /// or it's busy).
    func take(_ display: SuggestionDisplay) -> Bool
    /// Nothing to suggest: the text goes at once, the strip after a moment (`now`: at once too).
    func clear(now: Bool)
    func accepted(all: Bool)
    /// A suggestion the notch was showing and can't any more, to draw at the cursor instead.
    var onLost: ((SuggestionDisplay) -> Void)? { get set }
}

extension SuggestionPresenting {
    public func showSelection(_ display: SelectionToolbarDisplay?) async {}
    public func accepted(all: Bool) async {}
}

/// A key the consuming tap took while a suggestion showed, or a character it let through.
public enum SuggestionKey: Sendable, Equatable {
    case acceptWord
    case acceptAll
    /// Plain Esc.
    case dismiss
    /// ⌥Tab: the tap typed a real Tab in its place.
    case realTab
    /// A character typed into the app (passed through), for typed-ahead. Never kept.
    case typed(String)
    /// ⌥1, ⌥2…: the listed choice with that number (M3.11 labs).
    case pick(Int)
}

/// The keys the consuming tap takes while armed.
public struct AcceptKeyMap: Sendable, Equatable {
    public var acceptWord: Hotkey
    public var acceptAll: Hotkey
    /// The app the suggestion shows in: keys going elsewhere pass untouched.
    public var bundleID: String?
    /// Each accept key is taken only when it would insert something (R2): a next word that's only
    /// punctuation Mindora leaves out would make Tab do nothing, so Tab goes to the app instead.
    public var wordInserts: Bool
    public var allInserts: Bool
    /// How many listed choices ⌥1… can pick (M3.11 labs); 0 takes no number keys.
    public var picks: Int

    public init(
        acceptWord: Hotkey, acceptAll: Hotkey, bundleID: String?, wordInserts: Bool = true, allInserts: Bool = true, picks: Int = 0
    ) {
        self.acceptWord = acceptWord
        self.acceptAll = acceptAll
        self.bundleID = bundleID
        self.wordInserts = wordInserts
        self.allInserts = allInserts
        self.picks = picks
    }
}

/// The consuming key tap (PLAN.md §8): made once, armed only while a suggestion shows. Disarmed,
/// it takes nothing.
public protocol SuggestionKeyCapturing: AnyObject, Sendable {
    /// Makes the tap, disarmed. Throws without Accessibility.
    func start() throws -> AsyncStream<SuggestionKey>
    /// Arms it with `map`, or disarms it with nil.
    func arm(_ map: AcceptKeyMap?)
    func stop()
    /// Presses `key` again for the app, tagged so Mindora's own taps let it by: a key that was
    /// taken and then did nothing (R2). Only ever when no other key has come since.
    func replay(_ key: Hotkey)
}

extension SuggestionKeyCapturing {
    public func replay(_ key: Hotkey) {}
}

/// System-wide shortcuts that don't need a key tap (Carbon hot keys on macOS).
public protocol GlobalShortcutRegistering: Sendable {
    /// Registers `keys` (replacing earlier ones) and reports each press.
    func register(_ keys: [AutocompleteShortcut: Hotkey]) async -> AsyncStream<AutocompleteShortcut>
    /// Off while Settings records a new key, so pressing it there doesn't fire it.
    func suspend(_ suspended: Bool) async
}

/// The typo guard's spell checker and spelling fixes (`NSSpellChecker` on macOS).
public protocol SpellChecking: Sendable {
    /// `partial`: the word is still being typed, so it's a typo only when no word starts with it.
    func looksMisspelled(_ word: String, partial: Bool) async -> Bool
    /// The best fix for a misspelled `word` in the language of `sample` (text around it, to detect
    /// the language; the system language otherwise); nil when there's none or the word is fine
    /// (learned words included). Never logs either.
    func correction(for word: String, sample: String) async -> String?
    /// Learns `word` (the system's learned words), so it's never flagged again.
    func learn(_ word: String) async
}

extension SpellChecking {
    public func correction(for word: String, sample: String) async -> String? { nil }
    public func learn(_ word: String) async {}
}

/// Swaps one misspelled word for its fix (M3.3b). Changes nothing unless the text before the
/// caret still ends with the word and its suffix.
public protocol WordReplacing: Sendable {
    /// `.accessibility`: selects the word's range (`kAXSelectedTextRangeAttribute`), checks it
    /// still holds the word, sets the selected text to the fix and puts the caret back after the
    /// suffix. `.keystrokes`: Backspace over the word and suffix, then types the fix and suffix.
    /// True when it went in; false when nothing was changed (the next method may go).
    /// `fieldIsBehind`: the app hasn't drawn the latest keys, so its own text can't confirm the word
    /// (the controller confirmed it against what was typed); only keystrokes may go then.
    func replace(_ replacement: SpellingReplacement, using method: InsertionMethod, bundleID: String?, fieldIsBehind: Bool) async -> Bool
}

extension WordReplacing {
    public func replace(_ replacement: SpellingReplacement, using method: InsertionMethod, bundleID: String?) async -> Bool {
        await replace(replacement, using: method, bundleID: bundleID, fieldIsBehind: false)
    }
}
