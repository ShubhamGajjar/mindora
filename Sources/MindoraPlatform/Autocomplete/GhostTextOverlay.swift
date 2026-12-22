import AppKit
import Foundation
import MindoraCore

/// S2's overlay check: grey ghost text just after a caret for a few seconds, in a borderless,
/// non-activating, click-through panel that never takes focus. M3.3 draws the real suggestions.
public struct GhostTextOverlay: GhostOverlaying {
    public init() {}

    public func show(_ text: String, at caret: ScreenRect, font: FieldFont?, seconds: Double) async {
        await MainActor.run { GhostPanel.shared.show(text, at: caret, font: font, seconds: seconds) }
    }
}

@MainActor
final class GhostPanel {
    static let shared = GhostPanel()

    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var shown = 0

    func show(_ text: String, at caret: ScreenRect, font: FieldFont?, seconds: Double) {
        let panel = panel ?? makePanel()
        self.panel = panel
        // A caret's height is about 1.2 lines of its font.
        let size = font?.size ?? min(max(caret.height / 1.2, 9), 48)
        label.font = font?.name.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
        label.stringValue = text
        let textSize = label.fittingSize
        // Accessibility's y grows down from the top of the main screen; AppKit's grows up from its bottom.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let frame = NSRect(
            x: caret.maxX + 1, y: top - caret.midY - textSize.height / 2, width: ceil(textSize.width) + 4, height: ceil(textSize.height))
        panel.setFrame(frame, display: false)
        label.frame = NSRect(origin: .zero, size: frame.size)
        panel.orderFrontRegardless()
        shown += 1
        let current = shown
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.shown == current else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Yours only, like every Mindora overlay: left out of screenshots, recordings and sharing.
        panel.sharingType = .none
        label.textColor = .secondaryLabelColor  // Readable over any app (2026-12-20).
        label.drawsBackground = false
        label.isBezeled = false
        label.lineBreakMode = .byClipping
        panel.contentView?.addSubview(label)
        return panel
    }
}
