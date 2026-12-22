import AppKit
import SwiftUI

/// A segmented choice: Apple's own `NSSegmentedControl` (the user's ask, 2026-12-19: "Apple's
/// original Liquid Glass, not my own"), with its glass thumb and press behaviour. Used for the
/// choices inside pages: Appearance, routing mode, notch placement, the meeting inspector.
struct GlassSegmented<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    var accessibilityTitle = ""

    init(selection: Binding<Value>, options: [Value], accessibilityTitle: String = "", title: @escaping (Value) -> String) {
        _selection = selection
        self.options = options
        self.accessibilityTitle = accessibilityTitle
        self.title = title
    }

    /// What the control shows, at once; the choice is handed on once its glide is done, so heavy
    /// work (a new appearance for every window, the inspector's column) doesn't land mid-slide
    /// (review fix, as `ToolbarTabs`).
    @State private var shown: Value?
    @Environment(\.motionTier) private var motion

    var body: some View {
        // The control alone: in a glass view as well it drew two outlines (the user's report).
        NativeSegmented(
            titles: options.map(title), selected: options.firstIndex(of: shown ?? selection) ?? 0, label: accessibilityTitle,
            onSelect: { index in choose(options[index]) })
        .onChange(of: selection) { _, new in
            if shown != new { shown = new }
        }
    }

    private func choose(_ new: Value) {
        shown = new
        let wait = motion.isStill ? 0 : 260
        Task { @MainActor in
            if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
            guard shown == new, selection != new else { return }
            selection = new
        }
    }
}

/// `NSSegmentedControl` itself, for SwiftUI. Its selection is set only when it really differs
/// from what the control shows: writing back the value a click had just chosen restarted the
/// control's own glide, so a quick click played two animations at once (the user's diagnosis,
/// 2026-12-19). It takes its natural size, as in Activity Monitor.
///
/// `glass`: inside the page, the control sits in AppKit's own `NSGlassEffectView`, as the toolbar
/// puts its items, so an in-page choice has the same Liquid Glass capsule and droplet as the
/// section tabs (the user's ask). In the toolbar it's left bare: the toolbar gives it glass.
struct NativeSegmented: NSViewRepresentable {
    let titles: [String]
    let selected: Int
    var label = ""
    var glass = false
    let onSelect: (Int) -> Void

    /// The glass capsule's margin around the control.
    static let inset: CGFloat = 3

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    func makeNSView(context: Context) -> NSView {
        let control = NSSegmentedControl(
            labels: titles, trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.selectedSegment = selected
        control.setAccessibilityLabel(label)
        // The toolbar tabs' look everywhere (the user's ask): the Tabs role draws the grey glass
        // thumb rather than an accent-filled segment, on a capsule.
        control.role = .tabs
        control.borderShape = .capsule
        control.isEnabled = context.environment.isEnabled
        context.coordinator.control = control
        guard glass else { return control }
        let host = NSView()
        control.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: Self.inset),
            control.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -Self.inset),
            control.topAnchor.constraint(equalTo: host.topAnchor, constant: Self.inset),
            control.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -Self.inset),
        ])
        let view = NSGlassEffectView()
        view.contentView = host
        view.cornerRadius = (control.fittingSize.height + 2 * Self.inset) / 2
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.onSelect = onSelect
        guard let control = context.coordinator.control else { return }
        let shown = (0..<control.segmentCount).map { control.label(forSegment: $0) ?? "" }
        if shown != titles {
            control.segmentCount = titles.count
            for (index, title) in titles.enumerated() { control.setLabel(title, forSegment: index) }
        }
        if control.selectedSegment != selected { control.selectedSegment = selected }
        control.setAccessibilityLabel(label)
        // `.disabled` reaches an AppKit control only through here (D9 review).
        if control.isEnabled != context.environment.isEnabled { control.isEnabled = context.environment.isEnabled }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        guard let control = context.coordinator.control else { return nil }
        let size = control.fittingSize
        return glass ? CGSize(width: size.width + 2 * Self.inset, height: size.height + 2 * Self.inset) : size
    }

    final class Coordinator: NSObject {
        var onSelect: (Int) -> Void
        weak var control: NSSegmentedControl?
        init(onSelect: @escaping (Int) -> Void) { self.onSelect = onSelect }
        @objc func changed(_ sender: NSSegmentedControl) { onSelect(sender.selectedSegment) }
    }
}

/// The main call to action (Record, Ask, Stop) as tinted Liquid Glass at the tint's full strength, so
/// its white label keeps the fill colour's contrast (D1 review). A solid tint while transparency is
/// reduced.
struct TintedGlassButtonBody: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let tint: Color
    @Environment(\.reduceTransparency) private var reduce
    @Environment(\.isEnabled) private var isEnabled
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 30

    var body: some View {
        Button(action: configuration.trigger) {
            configuration.label
                .labelStyle(HeaderLabelStyle())
                .windowText(.buttonProminent)
                .foregroundStyle(.white)
                .padding(.horizontal, 15)
                .frame(minHeight: height)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background { if reduce { Capsule().fill(tint) } }
        .glassEffect(reduce ? .identity : .regular.tint(tint).interactive(), in: .capsule)
        .opacity(isEnabled ? 1 : 0.45)
    }
}

/// A section's views as tabs, as in Activity Monitor: the system's segmented control in the
/// window's toolbar, centred (`SectionPage` puts it there). In the toolbar macOS gives it Liquid
/// Glass and the glass droplet that follows a press, keeps a press from dragging the window, and
/// folds it into the toolbar's overflow menu when the window is narrow.
struct ToolbarTabs<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    /// What the control shows, its own state: the section's tab lives in scene storage, which
    /// settled a frame late and reset the control mid-slide, so skipping a tab jerked (the user's
    /// report, 2026-12-19). The two are kept in step both ways.
    @State private var shown: Value?
    @Environment(\.motionTier) private var motion

    init(_ label: String, selection: Binding<Value>, options: [Value], title: @escaping (Value) -> String) {
        self.label = label
        _selection = selection
        self.options = options
        self.title = title
    }

    var body: some View {
        NativeSegmented(
            titles: options.map(title), selected: options.firstIndex(of: shown ?? selection) ?? 0, label: label,
            onSelect: { index in choose(options[index]) })
        .onChange(of: selection) { _, new in
            if shown != new { shown = new }
        }
    }

    /// The control shows the tab at once; the page follows once the slide is done. Rebuilding a heavy
    /// page (Context's apps table) in the same frames made the glass lurch (the user's report,
    /// 2026-12-19). A plain task, not one tied to this view: from the toolbar's overflow menu the
    /// control isn't on screen, and the page must still change (review fix).
    private func choose(_ new: Value) {
        shown = new
        let wait = motion.isStill ? 0 : 260
        Task { @MainActor in
            if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
            guard shown == new, selection != new else { return }
            selection = new
        }
    }
}
