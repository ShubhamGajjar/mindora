import AppKit
import MindoraCore
import SwiftUI

/// The Mindora mark at the left of autocomplete's overlays (the suggestion card and the selection
/// toolbar), as a button: a click opens two choices in place of what the overlay shows, "Turn off
/// for 5 min" and "Turn off in <app>", and a second click closes them (the user's ask, 2026-12-20).
struct OverlayMark: View {
    @Binding var open: Bool
    var state: MindoraMarkState = .idle
    let scheme: ColorScheme
    @Environment(\.motionTier) private var motion

    var body: some View {
        Button {
            // Opening the choices isn't a decision; choosing Turn off is (B1, rule 4).
            withAnimation(motion.snap) { open.toggle() }
        } label: {
            MindoraMark(state: state)
                .frame(width: 18, height: 18)
                .frame(width: 28, height: 28)
                // The M sits straight on the pill, no chip behind it (the user's ask, 2026-12-21);
                // a soft fill only while its choices are open, so it reads as pressed.
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(open ? OverlayStyle.openFill(scheme) : .clear))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(open ? "Close" : "Turn off suggestions…")
        .accessibilityLabel(open ? "Close the turn off choices" : "Turn off Mindora suggestions")
    }
}

/// What the mark opens: a pause everywhere for a few minutes, and autocomplete off in this app
/// for good (the app's rule in Context → Apps, the only place it's turned back on).
struct OverlayOffChoices: View {
    /// How long "Turn off for 5 min" lasts.
    static let minutes = 5

    let bundleID: String?
    let appName: String?
    let scheme: ColorScheme
    let send: (PresenterEvent) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ToolbarChip(title: "Turn off for \(Self.minutes) min", systemImage: "moon.zzz", scheme: scheme) {
                Feedback.commit(.decided)
                send(.pauseFor(minutes: Self.minutes))
            }
            .help("No suggestions anywhere for \(Self.minutes) minutes, then they come back on their own")
            if let bundleID {
                let name = appName ?? "this app"
                ToolbarChip(title: "Turn off in \(name)", systemImage: "nosign", scheme: scheme) {
                    Feedback.commit(.decided)
                    send(.neverInApp(bundleID))
                }
                .help("Mindora won't suggest in \(name) again. Turn it back on in Mindora → Context → Apps.")
            }
        }
    }
}

/// Mindora glass for the writing overlays (B14, BOverlays): a frosted middle that's drawn active even
/// though their panel is never the key window, a clear rim, light over light apps and dark over dark.
struct MindoraGlass<S: InsettableShape>: View {
    let shape: S
    let scheme: ColorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if reduceTransparency {
                shape.fill(OverlayStyle.surface(scheme))
            } else {
                ActiveBlur(dark: scheme == .dark).clipShape(shape)
                shape.fill(OverlayStyle.surface(scheme).opacity(0.55))
            }
            shape.strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(scheme == .dark ? 0.28 : 0.9), .white.opacity(scheme == .dark ? 0.06 : 0.25)], startPoint: .top,
                    endPoint: .bottom),
                lineWidth: 1)
            shape.strokeBorder(OverlayStyle.border(scheme), lineWidth: 0.5)
        }
    }
}

/// A behind-window blur that stays vibrant in a panel that isn't key (`state = .active`).
struct ActiveBlur: NSViewRepresentable {
    let dark: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .active
        update(view)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) { update(view) }

    private func update(_ view: NSVisualEffectView) {
        view.material = dark ? .hudWindow : .popover
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
}

/// The overlays' shared colours: a plain surface readable over any app, in light and dark.
enum OverlayStyle {
    static func surface(_ scheme: ColorScheme) -> Color { scheme == .dark ? Color(white: 0.17) : .white }
    static func border(_ scheme: ColorScheme) -> Color { scheme == .dark ? .white.opacity(0.12) : .black.opacity(0.08) }
    static func chipFill(_ scheme: ColorScheme) -> Color { scheme == .dark ? .white.opacity(0.09) : Color(red: 0.94, green: 0.95, blue: 0.97) }
    static func openFill(_ scheme: ColorScheme) -> Color { Color.accentColor.opacity(scheme == .dark ? 0.28 : 0.14) }
}
