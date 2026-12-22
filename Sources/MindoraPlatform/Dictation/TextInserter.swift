import AppKit
import Foundation
import MindoraCore

/// Puts dictated text where you're typing (M2.1): through Accessibility, the clipboard and ⌘V, or
/// key events, each read back from the field where Accessibility allows. Never into a password
/// field. Needs Accessibility (which includes posting key events).
///
/// The work runs off the caller's executor: Accessibility questions block until the app answers
/// (at most 0.25 s each).
public struct TextInserter: TextInserting {
    /// How long the app gets to read the clipboard after ⌘V before yours is put back. Apps read it
    /// while they handle ⌘V and nothing says when that is, so it's a fixed wait; the text appears
    /// as soon as the app pastes, so this only delays putting the clipboard back.
    public var pasteWait: Duration
    /// The pause between typed chunks of 20 characters, so slower apps keep up.
    public var keystrokePause: Duration

    let pasteboardName: NSPasteboard.Name
    let keys: any KeySending
    let focus: any FocusedFieldAccess
    let clipboard: ClipboardWatcher?

    /// `fieldText()` returns at most this many UTF-16 units.
    static let fieldTextLimit = 4_000
    /// Reading an Accessibility write back: right away, then a little later for apps that apply it late.
    static let readBackWaits: [Duration] = [.zero, .milliseconds(20), .milliseconds(40), .milliseconds(80)]
    /// After the last key, before reading the field back.
    static let typingSettle = Duration.milliseconds(50)
    /// One more look before giving up on an Accessibility write (Q5, R4 3.1): an app that applies it
    /// later than the read-backs would otherwise get the text a second time from the next method.
    static let lateWriteCheck = Duration.milliseconds(150)
    /// The longest the clipboard waits for the paste to show in the field before it's put back
    /// (Q5, R4 3.2), checking this often.
    static let pasteLandsWithin = Duration.seconds(1)
    static let pasteCheckEvery = Duration.milliseconds(50)

    static let passwordField = "password field"
    static let noKeyAccess = "Mindora can't press keys: Accessibility isn't granted"

    /// Starts noting clipboard changes (a change count every second) for `recentClipboard`.
    public init(pasteWait: Duration = .milliseconds(250), keystrokePause: Duration = .milliseconds(5)) {
        self.init(
            pasteWait: pasteWait, keystrokePause: keystrokePause, pasteboardName: .general, keys: HIDKeySender(),
            focus: AccessibilityFocus(), clipboard: .general)
    }

    /// For tests: a private pasteboard, pretend keys and a pretend field.
    init(
        pasteWait: Duration, keystrokePause: Duration, pasteboardName: NSPasteboard.Name, keys: any KeySending,
        focus: any FocusedFieldAccess, clipboard: ClipboardWatcher?
    ) {
        self.pasteWait = pasteWait
        self.keystrokePause = keystrokePause
        self.pasteboardName = pasteboardName
        self.keys = keys
        self.focus = focus
        self.clipboard = clipboard
    }

    @concurrent public func target() async -> InsertionTarget {
        focus.target()
    }

    @concurrent public func insert(_ text: String, using method: InsertionMethod, into target: InsertionTarget) async -> InsertionOutcome {
        guard !text.isEmpty else { return .inserted(method, verified: false) }
        switch method {
        case .accessibility: return await setSelectedText(text, into: target)
        case .paste: return await paste(text, into: target)
        case .keystrokes: return await typeKeys(text, into: target)
        }
    }

    /// Plain text, not marked transient: you're meant to paste it, and clipboard managers may keep it.
    @concurrent public func copyToClipboard(_ text: String) async {
        await copyToClipboard(text, concealed: false)
    }

    /// With `concealed`, marked org.nspasteboard.ConcealedType so clipboard managers don't keep it
    /// (text dictated into a password field).
    @concurrent public func copyToClipboard(_ text: String, concealed: Bool) async {
        let pasteboard = NSPasteboard(name: pasteboardName)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if concealed { pasteboard.setData(Data(), forType: ClipboardMarkers.concealed) }
        clipboard?.noteOwn(pasteboard.changeCount)
    }

    /// The focused field's text: all of it up to 4,000 UTF-16 units; in a longer document, the
    /// 4,000 around the caret (mostly before it), where a dictation just went. Nil for a password
    /// field or when Accessibility can't read it.
    @concurrent public func fieldText() async -> String? {
        focus.fieldText(limit: Self.fieldTextLimit)
    }

    @concurrent public func recentClipboard(within seconds: Double) async -> String? {
        clipboard?.recent(within: seconds)
    }

    // MARK: Methods

    /// Sets the focused element's selected text, then reads the field back: unchanged is `.failed`
    /// (nothing was changed, so the next method can go); unreadable is unverified.
    private func setSelectedText(_ text: String, into target: InsertionTarget) async -> InsertionOutcome {
        guard focus.isTrusted else { return .failed("Accessibility isn't granted") }
        guard let before = focus.state() else { return .failed("nothing Accessibility can read has focus") }
        guard !target.isSecure, !before.isSecure else { return .failed(Self.passwordField) }
        guard focus.canSetSelectedText() else { return .failed("the field doesn't take text through Accessibility") }
        guard focus.setSelectedText(text) else { return .failed("the field refused the Accessibility write") }
        for wait in Self.readBackWaits + [Self.lateWriteCheck] {
            await uninterruptibleSleep(wait)
            switch FieldState.changed(from: before, to: focus.state()) {
            case true?: return .inserted(.accessibility, verified: true)
            case nil: return .inserted(.accessibility, verified: false)
            case false?: continue
            }
        }
        return .failed("the field didn't change after the Accessibility write")
    }

    /// Saves your clipboard, puts the text there (marked transient), presses ⌘V, waits for the app
    /// to read it, then puts your clipboard back unless you copied something meanwhile.
    private func paste(_ text: String, into target: InsertionTarget) async -> InsertionOutcome {
        guard keys.canPost else { return .failed(Self.noKeyAccess) }
        let before = focus.state()
        if target.isSecure || (before?.isSecure ?? focus.secureInputActive()) { return .failed(Self.passwordField) }
        let pasteboard = NSPasteboard(name: pasteboardName)
        // A clipboard holding an image or a document would take seconds and lots of memory to save:
        // the next method types the text instead (Q3).
        if PasteboardSnapshot.holdsHeavyData(pasteboard) {
            // Typed instead (review fix): failing here sent some apps on to an Accessibility write
            // they ignore, and a keystrokes outcome would make keys this app's first method for good.
            let typed = await typeKeys(text, into: target)
            if case .inserted(_, let verified) = typed { return .inserted(.paste, verified: verified) }
            return typed
        }
        let saved = PasteboardSnapshot(of: pasteboard)
        let ours = ClipboardMarkers.writeTransient(text, to: pasteboard)
        clipboard?.noteOwn(ours)
        keys.pressPaste()
        // Your clipboard goes back once the paste shows in the field, at most a second on (Q5, R4 3.2):
        // a fixed wait could put it back before a slow app read it, and the app pasted your old text.
        // A field that can't be read gets the old fixed wait.
        let started = ContinuousClock.now
        while true {
            await uninterruptibleSleep(Self.pasteCheckEvery)
            let changed = FieldState.changed(from: before, to: focus.state())
            let waited = ContinuousClock.now - started
            if changed == true || waited >= Self.pasteLandsWithin || (changed == nil && waited >= pasteWait) { break }
        }
        if let restored = saved.restore(to: pasteboard, ifChangeCountIs: ours) { clipboard?.noteOwn(restored) }
        // ⌘V has gone out, so the text may be in even where the field can't be read: never `.failed`
        // from here, or the next method would type it a second time.
        return .inserted(.paste, verified: FieldState.changed(from: before, to: focus.state()) == true)
    }

    /// Types the text as Unicode key events, 20 UTF-16 units at a time, line breaks as ⇧Return.
    private func typeKeys(_ text: String, into target: InsertionTarget) async -> InsertionOutcome {
        guard keys.canPost else { return .failed(Self.noKeyAccess) }
        let before = focus.state()
        if target.isSecure || (before?.isSecure ?? focus.secureInputActive()) { return .failed(Self.passwordField) }
        await keys.type(KeystrokeChunker.chunks(text), pause: keystrokePause)
        await uninterruptibleSleep(Self.typingSettle)
        // Keys have gone out: as with paste, never `.failed` from here.
        return .inserted(.keystrokes, verified: FieldState.changed(from: before, to: focus.state()) == true)
    }
}
