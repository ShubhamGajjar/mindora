import AppKit
import MindoraCore
import SwiftUI

// The main window's shared pieces: type sizes, the screen header with its glass buttons, chips,
// cards and section headings. Every screen uses them, so the window reads as one design.

/// The window's type scale. Sizes follow text size (Dynamic Type) like the system styles do.
enum WindowText {
    /// A screen's title and a section's heading.
    case heading
    /// Transcript lines, summaries, action items.
    case body
    /// A speaker's name; a card's title.
    case label
    /// A row's title in a list.
    case rowTitle
    /// Times, captions and other secondary lines.
    case meta
    /// Chips: "English · Hinglish".
    case chip
    /// Header buttons.
    case button
    /// The header's prominent button.
    case buttonProminent
    /// Sidebar rows.
    case sidebar
    case sidebarSelected

    var size: CGFloat {
        switch self {
        case .heading: 15
        case .body, .rowTitle, .sidebar, .sidebarSelected: 14
        case .label, .button, .buttonProminent: 13
        case .meta, .chip: 12
        }
    }

    var weight: Font.Weight {
        switch self {
        case .heading, .label, .rowTitle, .buttonProminent, .sidebarSelected: .semibold
        case .chip, .button, .sidebar: .medium
        case .body, .meta: .regular
        }
    }

    /// Slightly tighter running text, so lines hold as many words as the design's.
    var tracking: CGFloat {
        switch self {
        case .body: -0.15
        case .meta: -0.1
        default: 0
        }
    }

    var relativeTo: Font.TextStyle {
        switch self {
        case .heading: .title3
        case .body, .rowTitle, .sidebar, .sidebarSelected: .body
        case .label, .button, .buttonProminent: .headline
        case .meta, .chip: .callout
        }
    }
}

private struct WindowTextModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight
    private let tracking: CGFloat

    init(_ style: WindowText) {
        _size = ScaledMetric(wrappedValue: style.size, relativeTo: style.relativeTo)
        weight = style.weight
        tracking = style.tracking
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight)).tracking(tracking)
    }
}

extension View {
    /// Sets one of the window's type styles.
    func windowText(_ style: WindowText) -> some View {
        modifier(WindowTextModifier(style))
    }

    /// A card on the content surface: the raised fill, a hairline border, rounded corners.
    func windowCard(cornerRadius: CGFloat = 12) -> some View {
        background(Palette.raised, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Palette.cardBorder))
    }
}

/// A screen's header: back (when there's somewhere to go back to), the title and a grey subtitle,
/// and glass buttons on the right; a hairline under it. It sits in the window's title bar area,
/// beside the traffic lights, as the window has no title of its own.
struct ScreenHeader<Subtitle: View, Trailing: View>: View {
    let title: String
    var back: (() -> Void)?
    @ViewBuilder var subtitle: Subtitle
    @ViewBuilder var trailing: Trailing
    /// How close the trailing glass buttons get before they blend into one shape.
    var glassSpacing: CGFloat = 8
    /// The section's tabs, between the title and the buttons (D2).
    var center: AnyView?
    /// The title alone: the section's tabs are in the window's toolbar beside it.
    var titleOnly = false
    @Environment(\.headerClearsTrafficLights) private var clearsTrafficLights
    @ScaledMetric(relativeTo: .title3) private var minHeight: CGFloat = 55

    init(
        _ title: String, back: (() -> Void)? = nil, glassSpacing: CGFloat = 8, center: AnyView? = nil, titleOnly: Bool = false,
        @ViewBuilder subtitle: () -> Subtitle, @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.back = back
        self.glassSpacing = glassSpacing
        self.center = center
        self.titleOnly = titleOnly
        self.subtitle = subtitle()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let back {
                Button(action: back) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(HeaderIconButtonStyle())
                .keyboardShortcut("[", modifiers: .command)
                .help("Back (⌘[)")
                .accessibilityLabel("Back")
            }
            VStack(alignment: .leading, spacing: 1) {
                // With tabs, the title is in the window's toolbar beside them; the header keeps its
                // height and hairline.
                Text(title)
                    .windowText(.heading)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)
                    .opacity(titleOnly ? 0 : 1)
                    .accessibilityHidden(titleOnly)
                // With tabs, the header is the title alone, as in Activity Monitor: the tabs say
                // what's here, and the title keeps its room (D2 review).
                if center == nil && !titleOnly {
                    subtitle
                        .windowText(.meta)
                        .foregroundStyle(Palette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            if let center {
                // Lowest priority: when the title and buttons leave too little room, the tabs
                // become a pop-up menu instead of squeezing them.
                center
                Spacer(minLength: 12)
            }
            GlassEffectContainer(spacing: glassSpacing) {
                HStack(spacing: 8) { trailing }
            }
        }
        .padding(.leading, (back == nil ? 24 : 16) + (clearsTrafficLights ? 64 : 0))
        .padding(.trailing, 20)
        .padding(.vertical, 8)
        .frame(minHeight: minHeight)
        .background {
            // The header stands in for the title bar: drag it to move the window, double-click to zoom.
            Palette.surface
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .onTapGesture(count: 2) { TitleBarDoubleClick.perform() }
                .allowsWindowActivationEvents(true)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.hairline).frame(height: 1)
        }
    }
}

extension EnvironmentValues {
    /// True while the sidebar is hidden, so a screen's header leaves room for the traffic lights.
    @Entry var headerClearsTrafficLights = false
}

/// Running text's extra line spacing: 14 pt lines 20.5 pt apart, as in the design.
let bodyLineSpacing: CGFloat = 3.25

/// What a double-click on a title bar does, as set in System Settings → Desktop & Dock.
enum TitleBarDoubleClick {
    static func perform() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.miniaturize(nil)
        case "None": break
        default: window.zoom(nil)
        }
    }
}

/// Makes the window's title bar transparent, so screen headers can sit in it beside the traffic
/// lights. The window has no toolbar; the headers draw the title and the buttons.
struct TransparentTitleBar: NSViewRepresentable {
    /// How much of the window's own background sits behind the sidebar's glass: 1 is the system's
    /// look, lower is more translucent.
    static let sidebarBacking = 0.55
    /// Reduce transparency: an opaque window, so nothing of the desktop shows through.
    var solid = false

    func makeNSView(context: Context) -> NSView {
        let hook = WindowHook()
        hook.solid = solid
        return hook
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let hook = nsView as? WindowHook, hook.solid != solid else { return }
        hook.solid = solid
        hook.apply()
    }

    private final class WindowHook: NSView {
        var solid = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            // A see-through window background lets more of the desktop through the sidebar's glass.
            // The screens draw their own opaque surface, so only the sidebar changes.
            window.isOpaque = solid
            window.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(solid ? 1 : TransparentTitleBar.sidebarBacking)
        }
    }
}

extension ScreenHeader where Subtitle == Text {
    init(
        _ title: String, subtitle: String, back: (() -> Void)? = nil, glassSpacing: CGFloat = 8, center: AnyView? = nil,
        titleOnly: Bool = false, @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title, back: back, glassSpacing: glassSpacing, center: center, titleOnly: titleOnly, subtitle: { Text(subtitle) },
            trailing: trailing)
    }
}

/// A header button: Share, Export and the like. Liquid Glass (the system's `.glass` style), with
/// the header's label layout and type. Headers group these in a `GlassEffectContainer`, so
/// neighbouring buttons blend as one glass layer. The system handles disabled, pressed, Reduce
/// Transparency and Increase Contrast.
struct HeaderButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AdaptiveGlassBody(configuration: configuration)
            .labelStyle(HeaderLabelStyle())
            .windowText(.button)
            .controlSize(.large)
    }
}

/// The main call to action: Record, Ask Mindora, Stop. The system's `.glassProminent` style,
/// tinted brand blue (red for Stop).
struct ProminentButtonStyle: PrimitiveButtonStyle {
    var tint: Color = Brand.blueFill

    func makeBody(configuration: Configuration) -> some View {
        TintedGlassButtonBody(configuration: configuration, tint: tint)
    }
}

/// A round glass button with just a symbol: Back, Open in Obsidian, Sort.
struct HeaderIconButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AdaptiveGlassBody(configuration: configuration)
            .buttonBorderShape(.circle)
            .controlSize(.large)
    }
}

/// Symbol and title, tight, as in the header's capsules.
struct HeaderLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .font(.system(size: 11, weight: .medium))
            configuration.title
        }
    }
}

/// A small grey capsule label.
struct Chip: View {
    let text: String
    @ScaledMetric(relativeTo: .callout) private var height: CGFloat = 27

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .windowText(.chip)
            .foregroundStyle(Palette.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, 15)
            .frame(minHeight: height)
            .background(Palette.chip, in: Capsule())
    }
}

/// A section's heading on a screen ("Transcript", "Summary").
struct SectionHeading: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .windowText(.heading)
            .foregroundStyle(Palette.text)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A screen: the header on top, the content on the window's opaque surface under it. The header
/// reaches into the title bar, beside the traffic lights.
struct ScreenLayout<Header: View, Content: View>: View {
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.surface)
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// A section's toolbar (D9): the title on the left, one control centred (tabs, a search field or a
/// picker) and the actions on the right, in the window's own toolbar as Activity Monitor has them.
/// Every section page uses it, so the toolbar (and with it the page's top edge) never changes
/// height between sections; the page under it keeps a header band of the same height.
struct SectionToolbar<Trailing: View>: ToolbarContent {
    let title: String
    /// Grey words after the title: Today's date (B3).
    var subtitle: String?
    var center: AnyView?
    /// The control in the centre draws its own glass (a search field), so the toolbar's shared
    /// glass would outline it twice.
    var centerHasOwnGlass = false
    @ViewBuilder var trailing: Trailing

    /// How far the title sits in from the start of the toolbar's leading slot.
    static var titleInset: CGFloat { 16 }

    var body: some ToolbarContent {
        ToolbarItem(id: "section-title", placement: .navigation) {
            // The title alone (the user's ask: no grey line under it), set in from the sidebar's
            // edge so it lines up with the page's lists rather than hugging the divider.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.secondaryText)
                }
            }
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.leading, Self.titleInset)
        }
        .sharedBackgroundVisibility(.hidden)
        if let center {
            // A fixed identity, so a change updates the control rather than rebuilding it.
            ToolbarItem(id: "section-center", placement: .principal) { center }
                .sharedBackgroundVisibility(centerHasOwnGlass ? .hidden : .automatic)
        }
        if Trailing.self != EmptyView.self {
            // With nothing centred, the toolbar packs its items from the left; the spacer keeps the
            // buttons on the right edge, where every other section has them.
            if center == nil { ToolbarSpacer(.flexible) }
            // The buttons keep their own glass and blend as one group, as they did in the header.
            // Automatic placement is the trailing edge on macOS (primaryAction is the leading one).
            ToolbarItem(id: "section-actions", placement: .automatic) {
                GlassEffectContainer(spacing: 8) {
                    // At their full width: the toolbar used to squeeze them ("Rec…"; the user's
                    // report, 2026-12-20).
                    HStack(spacing: 8) { trailing }
                        .fixedSize()
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }
}

/// The band a section's page keeps under the toolbar: the header's height and hairline, empty,
/// since the title and buttons are in the toolbar.
struct ToolbarBand: View {
    var body: some View {
        ScreenHeader("", subtitle: "", titleOnly: true) { EmptyView() }
            .accessibilityHidden(true)
    }
}

/// The one amber banner for a problem you can fix (D3): what's wrong, what still works, and the
/// single button that fixes it. A capture problem, an autocomplete conflict and a missing
/// permission all use it, so they read and look the same wherever they appear. It stays until
/// the problem is gone.
struct Banner: View {
    let title: String
    var detail: String?
    var actionTitle: String?
    var action: (() -> Void)?
    /// Edge to edge under a header (a recording), rather than a rounded card in a page.
    var strip = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Brand.needsApproval)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).windowText(.label).foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail).windowText(.meta).foregroundStyle(Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(HeaderButtonStyle())
            }
        }
        .padding(.horizontal, strip ? 24 : 14)
        .padding(.vertical, 10)
        .background {
            if strip {
                Brand.needsApproval.opacity(0.12)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Brand.needsApproval.opacity(0.12))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The page's one banner slot (B2, BShell): at most one message a page, under the toolbar, in one
/// of three kinds. Attention is amber (something to fix or a timed turn-off), info is the soft
/// accent, and recording is the live meeting's bar. Its buttons sit on the right.
struct BannerSlot<Actions: View>: View {
    enum Kind: Equatable { case info, attention, recording }

    let kind: Kind
    /// Bold, first: "Autocomplete is off for 5 minutes".
    let title: String
    /// Then plain: "(from the overlay's mark) · 3:12 left".
    var detail: String?
    @ViewBuilder var actions: Actions

    init(_ kind: Kind, title: String, detail: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 10) {
            switch kind {
            case .recording:
                Circle().fill(Brand.recording).frame(width: 8, height: 8).accessibilityHidden(true)
            case .attention:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Brand.needsApproval).accessibilityHidden(true)
            case .info:
                EmptyView()
            }
            (Text(title).fontWeight(.semibold) + Text(detail.map { " \($0)" } ?? ""))
                .font(.system(size: 12))
                .foregroundStyle(Palette.text)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) { actions }
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var tint: Color {
        switch kind {
        case .info: Brand.blue.opacity(0.10)
        case .attention: Brand.needsApproval.opacity(0.13)
        case .recording: Brand.recording.opacity(0.10)
        }
    }
}

extension BannerSlot where Actions == EmptyView {
    init(_ kind: Kind, title: String, detail: String? = nil) {
        self.init(kind, title: title, detail: detail) { EmptyView() }
    }
}

/// A link to the section that owns a setting (D3): "Change in Models", "Edit in Context". It opens
/// the section, on a tab when one is named, through the app's own `mindora://section/` link, so it
/// works from any section without a closure passed down.
struct ElsewhereLink: View {
    let title: String
    let section: SidebarSection
    var tab: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button(title) {
            if let tab { SectionTabRequest.request(section, tab: tab) }
            if let url = URL(string: "mindora://section/\(section.rawValue)") { openURL(url) }
        }
        .buttonStyle(.link)
        .help("Opens \(section.title)")
    }
}

/// Which model does a job, read where the job is set up and changed in Models (D3): "qwen3.5:4b
/// on Ollama" or "Automatic". Never a second picker.
struct ModelLine: View {
    let choice: ModelChoice?

    static func text(for choice: ModelChoice?) -> String {
        guard let choice else { return "Automatic: the best model on this Mac" }
        return "\(choice.model) on \(choice.provider.displayName)"
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(Self.text(for: choice)).foregroundStyle(.secondary)
            ElsewhereLink(title: "Change in Models", section: .models)
        }
        .font(.caption)
    }
}
