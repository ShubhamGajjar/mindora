import AppKit
import Foundation
import MindoraCore
import SwiftUI
import Synchronization

/// Draws autocomplete's suggestions (M3.3): grey ghost text right after a trusted caret, in the
/// field's own font, or a mirror card by the field when the caret can't be trusted, text follows
/// the caret, or the ghost would run off the field. Plus the optional accessory button.
///
/// Every panel is borderless, non-activating, hidden from screen sharing (`sharingType = .none`,
/// like the notch) and click-through, except the accessory button, which takes clicks without
/// activating Mindora. Another app coming forward hides everything at once.
public final class SuggestionOverlay: SuggestionPresenting {
    private let continuation = Mutex<AsyncStream<PresenterEvent>.Continuation?>(nil)

    /// The card for a suggestion that can't go inline (the app's design, from MindoraUI): the
    /// Mindora mark, the suggestion and its keys. Given the display and where its clicks go (its
    /// keys, Learn Spelling, the mark's Turn off choices); nil keeps the plain card.
    public typealias CardView = @MainActor @Sendable (SuggestionDisplay, @escaping @MainActor (PresenterEvent) -> Void) -> AnyView
    /// The selection toolbar (M3.12, the app's design from MindoraUI): given what to show and where
    /// its clicks go. nil shows no toolbar.
    public typealias SelectionView = @MainActor @Sendable (SelectionToolbarDisplay, @escaping @MainActor (PresenterEvent) -> Void) -> AnyView

    /// What the pill shows for a moment after Accept all (B14): the mark playing done.
    public typealias DoneView = @MainActor @Sendable () -> AnyView

    private let card: CardView?
    private let selection: SelectionView?
    /// Told of each accept (B14): the app taps a haptic for Accept all.
    private let onAccept: (@MainActor @Sendable (Bool) -> Void)?
    private let done: DoneView?
    /// The notch (M3.14): offered each suggestion first, or only those that can't go inline.
    private let notch: (any NotchSuggesting)?

    public init(
        card: CardView? = nil, selection: SelectionView? = nil, onAccept: (@MainActor @Sendable (Bool) -> Void)? = nil, done: DoneView? = nil,
        notch: (any NotchSuggesting)? = nil
    ) {
        self.notch = notch
        self.card = card
        self.selection = selection
        self.onAccept = onAccept
        self.done = done
    }

    /// The app's designs, given to the panels before anything is drawn: the plain AppKit card
    /// never shows when a design was given (it could, while a startup task hadn't run yet).
    @MainActor private func designs() {
        let panels = SuggestionPanels.shared
        if let card, panels.cardView == nil { panels.cardView = card }
        if let selection, panels.selectionView == nil { panels.selectionView = selection }
        if let notch, panels.notch == nil {
            panels.notch = notch
            notch.onLost = { SuggestionPanels.shared.show($0) }
        }
    }

    public func show(_ display: SuggestionDisplay) async {
        await MainActor.run {
            designs()
            let panels = SuggestionPanels.shared
            guard let notch, notch.always, notch.take(display) else { return panels.show(display) }
            panels.hideSuggestion()
            // Still the fix on screen, for the field button's "Learn spelling" (review fix).
            panels.spelling = display.spelling
            // Labs' other suggestions are a list by the text, wherever the main one shows.
            if !display.choices.isEmpty {
                var list = display
                list.text = ""
                list.spelling = nil
                panels.show(list)
                panels.spelling = display.spelling
            }
        }
    }

    public func hide() async {
        await MainActor.run {
            notch?.clear(now: false)
            SuggestionPanels.shared.hideSuggestion()
        }
    }

    public func showAccessory(_ accessory: AccessoryDisplay?) async {
        await MainActor.run { SuggestionPanels.shared.showAccessory(accessory) }
    }

    public func showSelection(_ display: SelectionToolbarDisplay?) async {
        await MainActor.run {
            designs()
            SuggestionPanels.shared.showSelection(display)
        }
    }

    public func accepted(all: Bool) async {
        let onAccept = onAccept, done = done
        guard onAccept != nil || notch != nil || (all && done != nil) else { return }
        await MainActor.run {
            notch?.accepted(all: all)
            onAccept?(all)
            // Where the suggestion was a pill, it plays done before it fades; inline ghost text has
            // no pill, so nothing shows.
            if all, let done { SuggestionPanels.shared.playDone(done) }
        }
    }

    public func events() -> AsyncStream<PresenterEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: PresenterEvent.self, bufferingPolicy: .bufferingNewest(16))
        self.continuation.withLock { $0 = continuation }
        let send: @Sendable (PresenterEvent) -> Void = { continuation.yield($0) }
        Task { @MainActor in SuggestionPanels.shared.send = send }
        return stream
    }
}

/// Where a suggestion goes on screen, in AppKit's coordinates (pure, so it's tested).
enum SuggestionLayout {
    /// Accessibility's y grows down from the top of the main screen; AppKit's grows up from its bottom.
    static func appKitY(top: Double, mainScreenTop: Double) -> Double { mainScreenTop - top }

    /// The ghost text goes inline: a trusted caret, nothing after it on the line, and it fits
    /// within 40 pt past the field's right edge.
    /// The width left on the line for an inline ghost: nil when inline isn't possible at all (a
    /// doubtful caret, or text after the caret on its line).
    static func inlineRoom(_ display: SuggestionDisplay, ghostStartX: Double) -> Double? {
        guard display.placement == .inline, display.caret != nil, !display.textAfterOnLine, let field = display.fieldFrame, field.width > 0
        else { return nil }
        let room = field.maxX + 40 - ghostStartX
        return room > 0 ? room : nil
    }

    /// `text` cut at the last whole word that fits `width` (the first word is kept even when only
    /// it fits); nil when not even that does.
    static func fit(_ text: String, width: Double, measure: (String) -> Double) -> String? {
        var fitted = ""
        var word = ""
        for character in text {
            if character.isWhitespace, !word.isEmpty {
                guard measure(fitted + word) <= width else { break }
                fitted += word
                word = ""
            }
            word.append(character)
        }
        if !word.isEmpty, measure(fitted + word) <= width { fitted += word }
        let trimmed = fitted.trimmingCharacters(in: .whitespaces).isEmpty ? nil : fitted
        return trimmed
    }

    static func fitsInline(_ display: SuggestionDisplay, ghostStartX: Double, textWidth: Double) -> Bool {
        guard display.placement == .inline, display.caret != nil, !display.textAfterOnLine else { return false }
        guard let field = display.fieldFrame, field.width > 0 else { return true }
        return ghostStartX + textWidth <= field.maxX + 40
    }

    /// The mirror card's top-left in Accessibility's coordinates: under the anchor (a doubtful
    /// caret, or the field's left edge), or above it when there's no room below.
    static func mirrorOrigin(anchor: ScreenRect, cardHeight: Double, screenBottom: Double) -> (x: Double, y: Double) {
        let below = anchor.maxY + 4
        if below + cardHeight <= screenBottom { return (anchor.minX, below) }
        return (anchor.minX, anchor.minY - 4 - cardHeight)
    }

    /// The same on the screen that holds the anchor, kept inside it (M3.3 review fix: the lowest
    /// edge of any screen put the card off screen beside a taller display). Screens are in
    /// Accessibility's coordinates; with none known, `mirrorOrigin(screenBottom:)` with no limit.
    static func mirrorOrigin(anchor: ScreenRect, cardWidth: Double, cardHeight: Double, screens: [ScreenRect]) -> (x: Double, y: Double) {
        guard let screen = screen(containing: anchor, among: screens) else {
            return mirrorOrigin(anchor: anchor, cardHeight: cardHeight, screenBottom: .infinity)
        }
        var origin = mirrorOrigin(anchor: anchor, cardHeight: cardHeight, screenBottom: screen.maxY)
        origin.x = min(max(origin.x, screen.minX), max(screen.minX, screen.maxX - cardWidth))
        origin.y = min(max(origin.y, screen.minY), max(screen.minY, screen.maxY - cardHeight))
        return origin
    }

    /// The screen holding the anchor's top-left point, else the nearest one.
    static func screen(containing anchor: ScreenRect, among screens: [ScreenRect]) -> ScreenRect? {
        let x = anchor.minX
        let y = anchor.minY
        if let hit = screens.first(where: { x >= $0.minX && x < $0.maxX && y >= $0.minY && y < $0.maxY }) { return hit }
        func distance(_ s: ScreenRect) -> Double {
            let dx = max(s.minX - x, 0, x - s.maxX)
            let dy = max(s.minY - y, 0, y - s.maxY)
            return dx * dx + dy * dy
        }
        return screens.min { distance($0) < distance($1) }
    }

    /// A caret's height is about 1.2 lines of its font.
    static func fontSize(_ display: SuggestionDisplay) -> Double {
        if let size = display.font?.size, size > 0 { return size }
        return min(max((display.caret?.height ?? 16) / 1.2, 9), 48)
    }
}

@MainActor
final class SuggestionPanels {
    /// The suggestion's colours, readable over any app (the user's report, 2026-12-20: the
    /// placeholder and tertiary greys washed out). Inline ghost text stays a grey, so it never reads
    /// as typed; in a card the suggestion is the content, in the label colour.
    static let ghostColor = NSColor.secondaryLabelColor
    static let cardTextColor = NSColor.labelColor
    static let quietColor = NSColor.secondaryLabelColor

    static let shared = SuggestionPanels()

    var send: (@Sendable (PresenterEvent) -> Void)?
    var cardView: SuggestionOverlay.CardView?
    var selectionView: SuggestionOverlay.SelectionView?
    var notch: (any NotchSuggesting)?
    /// The selection toolbar's panel and view (M3.12): takes clicks, never focus.
    private var selectionPanel: NSPanel?
    private var selectionHost: FittingHost?
    private var designed: NSPanel?
    /// The designed card's view, kept while it shows and given each update (Q1: a new hosting view
    /// on every keystroke), dropped when it hides so nothing draws in a hidden panel.
    private var designedHost: FittingHost?
    private var ghost: NSPanel?
    private let ghostLabel = NSTextField(labelWithString: "")
    private var card: NSPanel?
    private let cardText = NSTextField(labelWithString: "")
    private let cardHint = NSTextField(labelWithString: "")
    private let learnButton = NSButton(title: "Learn spelling", target: nil, action: nil)
    /// The spelling fix on screen, for "Learn spelling" (M3.3b).
    var spelling: SpellingDisplay?
    private var accessoryPanel: NSPanel?
    private var accessory: AccessoryDisplay?
    private var activation: (any NSObjectProtocol)?
    /// Where the designed pill was when the suggestion last hid, and when (B14's done moment).
    private var lastPill: (frame: NSRect, hiddenAt: Date)?
    /// The done moment's panel, click-through, and which moment it shows (a newer one wins).
    private var donePanel: NSPanel?
    private var doneMoment = 0

    private init() {
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                SuggestionPanels.shared.notch?.clear(now: true)
                SuggestionPanels.shared.hideSuggestion()
                SuggestionPanels.shared.showAccessory(nil)
                SuggestionPanels.shared.showSelection(nil)
                SuggestionPanels.shared.send?(.appChanged)
            }
        }
    }

    private var mainScreenTop: Double { Double(NSScreen.screens.first?.frame.maxY ?? 0) }

    // MARK: Choices (M3.11 labs)

    private var choicesPanel: NSPanel?
    private let choicesStack = NSStackView()

    /// The numbered list under the suggestion (its alternatives, or synonyms for a selection),
    /// below the caret, or the field when the caret isn't known; hidden when there's none.
    private func showChoices(_ display: SuggestionDisplay) {
        let caret = display.caret.flatMap { $0.isZero ? nil : $0 }
        guard !display.choices.isEmpty, let anchor = caret ?? display.fieldFrame else {
            choicesPanel?.orderOut(nil)
            return
        }
        let panel = choicesPanel ?? makeChoicesPanel()
        choicesPanel = panel
        choicesStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, choice) in display.choices.enumerated() {
            let row = NSTextField(labelWithAttributedString: {
                let text = NSMutableAttributedString(
                    string: "⌥\(index + 1)  ", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: Self.quietColor])
                text.append(NSAttributedString(
                    string: String(choice.trimmingCharacters(in: .whitespaces).prefix(60)),
                    attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
                return text
            }())
            row.lineBreakMode = .byTruncatingTail
            choicesStack.addArrangedSubview(row)
        }
        // No key hint under the list (M3.13: the user knows ⌥1…, Tab and Esc).
        choicesStack.layoutSubtreeIfNeeded()
        let size = choicesStack.fittingSize
        let width = min(380, size.width + 20), height = size.height + 14
        // Under the card when one is drawn (it sits just below the caret too: they overlapped,
        // review fix), else under the caret; kept on the screen.
        let cardFrame = [designed, card].compactMap { $0 }.first { $0.isVisible }?.frame
        // The line being typed, in AppKit coordinates: the list never covers it (review fix).
        let lineTop = SuggestionLayout.appKitY(top: anchor.y, mainScreenTop: mainScreenTop)
        let lineBottom = SuggestionLayout.appKitY(top: anchor.y + anchor.height, mainScreenTop: mainScreenTop)
        // The block the list goes around: the card and the line together.
        let blockTop = max(lineTop, cardFrame.map { Double($0.maxY) } ?? lineTop)
        let blockBottom = min(lineBottom, cardFrame.map { Double($0.minY) } ?? lineBottom)
        // On the card's far side from the line: below a card under the line, above one over it.
        let cardAbove = cardFrame.map { Double($0.minY) >= lineTop - 1 } ?? false
        var frame = NSRect(x: cardFrame.map { Double($0.minX) } ?? anchor.x, y: cardAbove ? blockTop + 4 : blockBottom - height - 4, width: width, height: height)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: frame.minX, y: lineTop)) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            frame.origin.x = min(max(frame.minX, visible.minX + 4), visible.maxX - width - 4)
            // No room on that side: the other side of the whole block.
            if frame.minY < visible.minY + 4 { frame.origin.y = blockTop + 4 }
            if frame.maxY > visible.maxY - 4 { frame.origin.y = blockBottom - height - 4 }
        }
        panel.setFrame(frame, display: true)
        choicesStack.frame = NSRect(x: 10, y: 7, width: width - 20, height: height - 14)
        panel.orderFrontRegardless()
    }

    private func makeChoicesPanel() -> NSPanel {
        let panel = Self.makePanel(clickThrough: true)
        let background = OverlaySurface()
        panel.contentView = background
        choicesStack.orientation = .vertical
        choicesStack.alignment = .leading
        choicesStack.spacing = 3
        background.addSubview(choicesStack)
        return panel
    }

    func show(_ display: SuggestionDisplay) {
        // A new suggestion ends the done moment, and the pill it remembered.
        lastPill = nil
        endDone()
        // Only a list (synonyms for a selection): no empty card or ghost under it (review fix).
        if display.text.isEmpty, display.spelling == nil, !display.choices.isEmpty {
            ghost?.orderOut(nil)
            card?.orderOut(nil)
            hideDesigned()
            showChoices(display)
            return
        }
        showMain(display)
        showChoices(display)
    }

    private func showMain(_ display: SuggestionDisplay) {
        let size = SuggestionLayout.fontSize(display)
        let font = display.font?.name.flatMap { NSFont(name: $0, size: size) }
            ?? display.font?.family.flatMap { NSFontManager.shared.font(withFamily: $0, traits: [], weight: 5, size: size) }
            ?? .systemFont(ofSize: size)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        spelling = display.spelling
        let ghostText = display.spelling.map { Self.spellingText($0, font: font, color: Self.ghostColor, fixColor: .labelColor) }
            ?? NSAttributedString(string: display.text, attributes: [.font: font, .foregroundColor: Self.ghostColor])
        let typedWidth = Double((display.typedAhead as NSString).size(withAttributes: attributes).width)
        let textWidth = Double(ghostText.size().width)
        let startX = (display.caret?.maxX ?? 0) + 1 + typedWidth
        if SuggestionLayout.fitsInline(display, ghostStartX: startX, textWidth: textWidth), let caret = display.caret {
            notch?.clear(now: false)
            card?.orderOut(nil)
            hideDesigned()
            showGhost(ghostText, font: font, x: startX, caret: caret, width: textWidth)
        } else if display.spelling == nil, let caret = display.caret,
            let room = SuggestionLayout.inlineRoom(display, ghostStartX: startX),
            let fitted = SuggestionLayout.fit(display.text, width: room, measure: { Double(($0 as NSString).size(withAttributes: attributes).width) })
        {
            // Too long for the line, with a trusted caret: inline, cut at the last whole word that
            // fits, rather than a card. Tab still takes the next word; the rest shows as it fits.
            notch?.clear(now: false)
            card?.orderOut(nil)
            hideDesigned()
            let text = NSAttributedString(string: fitted, attributes: [.font: font, .foregroundColor: Self.ghostColor])
            showGhost(text, font: font, x: startX, caret: caret, width: Double(text.size().width))
        } else {
            ghost?.orderOut(nil)
            // The notch before a pill over the app (the user's ask, 2026-12-23).
            if notch?.take(display) == true {
                card?.orderOut(nil)
                hideDesigned()
                OverlayZones.set(.card, nil)
                return
            }
            showCard(display)
        }
    }

    /// "~~recieve~~ receive": the typed word struck through in the ghost's grey, the fix in the
    /// label colour and a little heavier.
    static func spellingText(_ spelling: SpellingDisplay, font: NSFont, color: NSColor, fixColor: NSColor) -> NSAttributedString {
        let text = NSMutableAttributedString(
            string: " " + spelling.word,
            attributes: [.font: font, .foregroundColor: color, .strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: color])
        text.replaceCharacters(in: NSRange(location: 0, length: 1), with: NSAttributedString(string: " ", attributes: [.font: font]))
        let emphasized = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let fixFont = NSFont(descriptor: emphasized.fontDescriptor, size: font.pointSize) ?? font
        text.append(NSAttributedString(string: " " + spelling.fix, attributes: [.font: fixFont, .foregroundColor: fixColor]))
        return text
    }

    func hideSuggestion() {
        if let designed, designed.isVisible { lastPill = (designed.frame, Date()) }
        spelling = nil
        ghost?.orderOut(nil)
        card?.orderOut(nil)
        choicesPanel?.orderOut(nil)
        OverlayZones.set(.card, nil)
        hideDesigned()
    }

    /// Accept all's moment (B14, BOverlays): a small pill with the mark playing done, where the
    /// suggestion's pill just was, then a 120 ms fade. Only right after a pill hid (or while it
    /// still shows): inline ghost text had no pill to play it in.
    func playDone(_ view: SuggestionOverlay.DoneView) {
        let frame: NSRect
        if let designed, designed.isVisible {
            frame = designed.frame
        } else if let lastPill, Date().timeIntervalSince(lastPill.hiddenAt) < 0.6 {
            frame = lastPill.frame
        } else {
            return
        }
        lastPill = nil
        doneMoment += 1
        let moment = doneMoment
        let panel = donePanel ?? Self.makePanel(clickThrough: true)
        panel.hasShadow = true
        donePanel = panel
        let host = NSHostingView(rootView: view())
        let size = host.fittingSize
        panel.contentView = host
        panel.alphaValue = 1
        panel.setFrame(NSRect(x: frame.minX, y: frame.midY - size.height / 2, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        Task { @MainActor [weak self] in
            // The mark draws on in 450 ms; a beat to read it, then the fade.
            try? await Task.sleep(for: .milliseconds(560))
            guard let self, self.doneMoment == moment, let panel = self.donePanel else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.doneMoment == moment else { return }
                    self.endDone()
                }
            }
        }
    }

    private func endDone() {
        doneMoment += 1
        donePanel?.orderOut(nil)
        donePanel?.contentView = nil
        donePanel?.alphaValue = 1
    }

    private func hideDesigned() {
        designed?.orderOut(nil)
        designed?.contentView = nil
        designedHost = nil
        OverlayZones.set(.card, nil)
    }

    /// A panel's frame less its view's shadow margin, in a click's coordinates: where a click is
    /// on Mindora's overlay, not in the app under it.
    private func zone(_ panel: NSPanel, inset: Double) -> CGRect {
        let frame = panel.frame.insetBy(dx: inset, dy: inset)
        return CGRect(x: frame.minX, y: mainScreenTop - frame.maxY, width: frame.width, height: frame.height)
    }

    /// The panel fitted to its view again when the view changed size by itself (the mark opened
    /// its choices): same top-left, kept on its screen.
    private func refit(_ panel: NSPanel, host: NSView, inset: Double, zone name: OverlayZones.Name) {
        guard panel.isVisible, panel.contentView === host else { return }
        let size = host.fittingSize
        var frame = panel.frame
        guard abs(frame.width - size.width) > 0.5 || abs(frame.height - size.height) > 0.5 else { return }
        let top = frame.maxY
        frame.size = size
        frame.origin.y = top - size.height
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: frame.minX + inset, y: top - inset)) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            frame.origin.x = min(max(frame.minX, visible.minX - inset), max(visible.minX - inset, visible.maxX - size.width + inset))
        }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
        OverlayZones.set(name, zone(panel, inset: inset))
    }

    private func showGhost(_ text: NSAttributedString, font: NSFont, x: Double, caret: ScreenRect, width: Double) {
        let panel = ghost ?? Self.makePanel(clickThrough: true)
        if ghost == nil {
            ghostLabel.textColor = Self.ghostColor
            ghostLabel.drawsBackground = false
            ghostLabel.isBezeled = false
            ghostLabel.lineBreakMode = .byClipping
            panel.contentView?.addSubview(ghostLabel)
            ghost = panel
        }
        ghostLabel.font = font
        ghostLabel.attributedStringValue = text
        let height = Double(ceil(ghostLabel.fittingSize.height))
        let frame = NSRect(
            x: x, y: SuggestionLayout.appKitY(top: caret.midY, mainScreenTop: mainScreenTop) - height / 2, width: ceil(width) + 6, height: height)
        panel.setFrame(frame, display: false)
        ghostLabel.frame = NSRect(origin: .zero, size: frame.size)
        panel.orderFrontRegardless()
    }

    private func showCard(_ display: SuggestionDisplay) {
        if let cardView {
            showDesignedCard(display, view: cardView)
            return
        }
        let panel = card ?? makeCard()
        card = panel
        let size = min(max(SuggestionLayout.fontSize(display), 11), 16)
        cardText.font = .systemFont(ofSize: size)
        if let spelling = display.spelling {
            let text = Self.spellingText(spelling, font: .systemFont(ofSize: size), color: Self.quietColor, fixColor: Self.cardTextColor)
            cardText.attributedStringValue = text.attributedSubstring(from: NSRange(location: 1, length: text.length - 1))
        } else {
            cardText.stringValue = display.text.trimmingCharacters(in: .whitespaces)
        }
        // No key hints (the user knows them, 2026-12-20): only a spelling fix's "Learn spelling".
        cardHint.stringValue = ""
        // A fix's card takes clicks, for "Learn spelling" (non-activating: the app keeps focus).
        let learnable = display.spelling?.learnable ?? false
        panel.ignoresMouseEvents = !learnable
        learnButton.isHidden = !learnable
        let textSize = cardText.fittingSize
        let hintSize = cardHint.fittingSize
        let learnWidth = learnable ? learnButton.fittingSize.width + 8 : 0
        let width = min(max(textSize.width, hintSize.width + learnWidth) + 20, 520)
        let height = ceil(textSize.height + hintSize.height + 14)
        let anchor = display.caret.flatMap { $0.isZero ? nil : $0 }.map { ScreenRect(x: $0.minX, y: $0.minY, width: 0, height: $0.height) }
            ?? display.fieldFrame.map { ScreenRect(x: $0.minX + 4, y: $0.minY, width: 0, height: $0.height) }
        guard let anchor else {
            panel.orderOut(nil)
            return
        }
        let screens = NSScreen.screens.map {
            ScreenRect(x: Double($0.frame.minX), y: mainScreenTop - Double($0.frame.maxY), width: Double($0.frame.width), height: Double($0.frame.height))
        }
        let origin = SuggestionLayout.mirrorOrigin(anchor: anchor, cardWidth: width, cardHeight: height, screens: screens)
        let frame = NSRect(x: origin.x, y: SuggestionLayout.appKitY(top: origin.y, mainScreenTop: mainScreenTop) - height, width: width, height: height)
        panel.setFrame(frame, display: false)
        let content = panel.contentView!
        content.frame = NSRect(origin: .zero, size: frame.size)
        cardText.frame = NSRect(x: 10, y: hintSize.height + 8, width: width - 20, height: textSize.height)
        cardHint.frame = NSRect(x: 10, y: 5, width: width - 20 - learnWidth, height: hintSize.height)
        if display.spelling != nil {
            let size = learnButton.fittingSize
            learnButton.frame = NSRect(x: width - 10 - size.width, y: 3, width: size.width, height: max(size.height, hintSize.height + 4))
        }
        panel.orderFrontRegardless()
    }

    /// The designed card, under the caret (or the field's top left). Its view has its own padding
    /// for shadows, so the panel sits that much up and left of where the card should start.
    /// The designed card's own margin around the pill: none, the panel is the pill and the window
    /// server draws its shadow outside it, so no invisible margin takes clicks meant for the app.
    static let cardInset = 0.0

    private func showDesignedCard(_ display: SuggestionDisplay, view: SuggestionOverlay.CardView) {
        // Takes clicks (the mark's choices, Learn Spelling), never focus: the app keeps its caret.
        let panel = designed ?? Self.makePanel(clickThrough: false)
        designed = panel
        let content = view(display) { [weak self] event in
            self?.send?(event)
            switch event {
            // Gone at once (the controller hides it too, a moment later); its view is dropped on the
            // next turn, not inside its own button's click (review fix).
            case .learnSpelling, .pauseFor, .neverInApp:
                self?.designed?.orderOut(nil)
                OverlayZones.set(.card, nil)
                Task { @MainActor [weak self] in
                    guard let self, self.designed?.isVisible != true else { return }
                    self.hideSuggestion()
                }
            default: break
            }
        }
        let host: FittingHost
        if let existing = designedHost {
            existing.rootView = content
            host = existing
        } else {
            host = FittingHost(rootView: content)
            host.onResize = { [weak self, weak host] in
                guard let self, let host, let panel = self.designed, self.designedHost === host else { return }
                self.refit(panel, host: host, inset: Self.cardInset, zone: .card)
            }
            designedHost = host
        }
        // Measured after the new content is laid out, not the previous suggestion's (review fix).
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let inset = Self.cardInset
        let anchor = display.caret.flatMap { $0.isZero ? nil : $0 }.map { ScreenRect(x: $0.minX, y: $0.minY, width: 0, height: $0.height) }
            ?? display.fieldFrame.map { ScreenRect(x: $0.minX + 4, y: $0.minY, width: 0, height: $0.height) }
        guard let anchor else {
            hideDesigned()
            return
        }
        let screens = NSScreen.screens.map {
            ScreenRect(x: Double($0.frame.minX), y: mainScreenTop - Double($0.frame.maxY), width: Double($0.frame.width), height: Double($0.frame.height))
        }
        let width = Double(size.width), height = Double(size.height)
        let shifted = ScreenRect(x: anchor.x - 16 - inset, y: anchor.y - inset + 4, width: 0, height: anchor.height)
        let origin = SuggestionLayout.mirrorOrigin(anchor: shifted, cardWidth: width, cardHeight: height, screens: screens)
        if panel.contentView !== host { panel.contentView = host }
        panel.setFrame(NSRect(x: origin.x, y: SuggestionLayout.appKitY(top: origin.y, mainScreenTop: mainScreenTop) - height, width: width, height: height), display: true)
        panel.orderFrontRegardless()
        panel.invalidateShadow()
        OverlayZones.set(.card, zone(panel, inset: inset))
    }

    private func makeCard() -> NSPanel {
        let panel = Self.makePanel(clickThrough: true)
        let background = OverlaySurface()
        panel.contentView = background
        for label in [cardText, cardHint] {
            label.drawsBackground = false
            label.isBezeled = false
            label.lineBreakMode = .byTruncatingTail
            background.addSubview(label)
        }
        cardText.textColor = Self.cardTextColor
        cardHint.textColor = Self.quietColor
        cardHint.font = .systemFont(ofSize: 10)
        learnButton.isBordered = false
        learnButton.font = .systemFont(ofSize: 10)
        learnButton.contentTintColor = .linkColor
        learnButton.target = self
        learnButton.action = #selector(learnSpelling)
        learnButton.toolTip = "Mark this word as spelled right, so it isn't flagged again"
        learnButton.isHidden = true
        background.addSubview(learnButton)
        return panel
    }

    @objc private func learnSpelling() {
        guard let word = spelling?.word else { return }
        send?(.learnSpelling(word))
        hideSuggestion()
    }

    // MARK: Selection toolbar (M3.12)

    /// The toolbar's own margin around it: none, as the card (its shadow is the window's).
    static let selectionInset = 0.0

    /// The toolbar under the selection's line (or the field's top left), kept on screen, in a
    /// non-activating panel that takes clicks: the app keeps focus and its selection.
    func showSelection(_ display: SelectionToolbarDisplay?) {
        guard let display, let selectionView else {
            selectionPanel?.orderOut(nil)
            selectionPanel?.contentView = nil
            selectionHost = nil
            OverlayZones.set(.selection, nil)
            return
        }
        let panel = selectionPanel ?? Self.makePanel(clickThrough: false)
        selectionPanel = panel
        let content = selectionView(display) { [weak self] event in
            self?.send?(event)
            switch event {
            // As the card: hidden now, its view dropped on the next turn (review fix).
            case .pauseFor, .neverInApp:
                self?.selectionPanel?.orderOut(nil)
                OverlayZones.set(.selection, nil)
                Task { @MainActor [weak self] in
                    guard let self, self.selectionPanel?.isVisible != true else { return }
                    self.showSelection(nil)
                }
            default: break
            }
        }
        let host: FittingHost
        if let existing = selectionHost {
            existing.rootView = content
            host = existing
        } else {
            host = FittingHost(rootView: content)
            host.onResize = { [weak self, weak host] in
                guard let self, let host, let panel = self.selectionPanel, self.selectionHost === host else { return }
                self.refit(panel, host: host, inset: Self.selectionInset, zone: .selection)
            }
            selectionHost = host
        }
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let anchor = display.caret.map { ScreenRect(x: $0.minX, y: $0.minY, width: 0, height: $0.height) }
            ?? display.fieldFrame.map { ScreenRect(x: $0.minX + 4, y: $0.minY, width: 0, height: min($0.height, 24)) }
        guard let anchor else {
            showSelection(nil)
            return
        }
        let screens = NSScreen.screens.map {
            ScreenRect(x: Double($0.frame.minX), y: mainScreenTop - Double($0.frame.maxY), width: Double($0.frame.width), height: Double($0.frame.height))
        }
        let inset = Self.selectionInset
        let width = Double(size.width), height = Double(size.height)
        // Clear of the line: 6 pt under it (the inset is the view's own margin).
        let shifted = ScreenRect(x: anchor.x - inset, y: anchor.y - inset + 2, width: 0, height: anchor.height)
        let origin = SuggestionLayout.mirrorOrigin(anchor: shifted, cardWidth: width, cardHeight: height, screens: screens)
        if panel.contentView !== host { panel.contentView = host }
        panel.setFrame(
            NSRect(x: origin.x, y: SuggestionLayout.appKitY(top: origin.y, mainScreenTop: mainScreenTop) - height, width: width, height: height),
            display: true)
        panel.orderFrontRegardless()
        panel.invalidateShadow()
        OverlayZones.set(.selection, zone(panel, inset: inset))
    }

    // MARK: Accessory button

    func showAccessory(_ display: AccessoryDisplay?) {
        accessory = display
        guard let display else {
            accessoryPanel?.orderOut(nil)
            OverlayZones.set(.accessory, nil)
            return
        }
        let panel = accessoryPanel ?? makeAccessory()
        accessoryPanel = panel
        let side = 18.0
        let field = display.fieldFrame
        // Just inside the field's top-right corner.
        let x = field.maxX - side - 4
        let top = field.minY + 4
        panel.setFrame(NSRect(x: x, y: SuggestionLayout.appKitY(top: top, mainScreenTop: mainScreenTop) - side, width: side, height: side), display: false)
        if let button = panel.contentView?.subviews.first as? NSButton {
            button.frame = NSRect(x: 0, y: 0, width: side, height: side)
            button.alphaValue = display.pausedHere || display.pausedEverywhere ? 0.45 : 0.8
        }
        panel.orderFrontRegardless()
        OverlayZones.set(.accessory, zone(panel, inset: 0))
    }

    private func makeAccessory() -> NSPanel {
        let panel = Self.makePanel(clickThrough: false)
        let button = NSButton(frame: .zero)
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.image = NSImage(systemSymbolName: "character.cursor.ibeam", accessibilityDescription: "Mindora autocomplete")
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = #selector(openMenu(_:))
        button.toolTip = "Mindora autocomplete"
        panel.contentView?.addSubview(button)
        return panel
    }

    @objc private func openMenu(_ sender: NSButton) {
        guard let accessory else { return }
        let menu = NSMenu()
        let app = accessory.appName ?? "this app"
        func item(_ title: String, _ event: PresenterEvent) {
            let entry = MenuAction(title: title) { [weak self] in self?.send?(event) }
            menu.addItem(entry)
        }
        item(accessory.pausedHere ? "Resume in \(app)" : "Pause in \(app)", accessory.pausedHere ? .resumeApp(accessory.bundleID) : .pauseApp(accessory.bundleID))
        item(accessory.pausedEverywhere ? "Resume everywhere" : "Pause everywhere", accessory.pausedEverywhere ? .resumeEverywhere : .pauseEverywhere)
        // For good, listed in Context → Autocomplete where it can be undone (UI6).
        item("Never in \(app)…", .neverInApp(accessory.bundleID))
        if let word = spelling?.word {
            menu.addItem(.separator())
            item("Learn spelling of “\(word)”", .learnSpelling(word))
        }
        menu.addItem(.separator())
        item("Settings…", .openSettings)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    /// Borderless, non-activating, at status-bar level on every Space, hidden from screen sharing.
    static func makePanel(clickThrough: Bool) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        // Click-through panels ignore every click; the others take clicks over their whole frame,
        // which is exactly their click zone (`OverlayZones`), so a click there is always Mindora's
        // and never half the app's. The card and the toolbar have no margin, so that frame is just
        // the pill (review fixes).
        panel.ignoresMouseEvents = clickThrough
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = !clickThrough
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }
}

/// A menu item that runs a closure.
private final class MenuAction: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { run() }
}

/// The overlay's surface for the AppKit-drawn list and the fallback card: the same as the designed
/// card's (white, or a dark grey in Dark Mode, a hairline border, 12 pt corners), redrawn when the
/// appearance changes.
private final class OverlaySurface: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (dark ? NSColor(white: 0.17, alpha: 1) : NSColor.white).cgColor
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
    }
}

/// A hosting view that says when its SwiftUI content changed size by itself (the mark opening its
/// choices), once per turn of the run loop, so its panel can be fitted again.
final class FittingHost: NSHostingView<AnyView> {
    var onResize: (@MainActor () -> Void)?
    private var resizePending = false

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        guard onResize != nil, !resizePending else { return }
        resizePending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resizePending = false
            self.onResize?()
        }
    }
}

/// Where Mindora's own overlays take clicks, in a click's coordinates (global, from the top left of
/// the main display, as `CGEvent.location`): a click there is on Mindora, not in the app, so the
/// keystroke tap doesn't report it and the suggestion under the pointer stays.
enum OverlayZones {
    enum Name: Hashable, Sendable { case card, selection, accessory }

    private static let zones = Mutex<[Name: CGRect]>([:])

    static func set(_ name: Name, _ rect: CGRect?) {
        zones.withLock { $0[name] = rect }
    }

    static func contains(_ point: CGPoint) -> Bool {
        zones.withLock { $0.values.contains { $0.contains(point) } }
    }
}
