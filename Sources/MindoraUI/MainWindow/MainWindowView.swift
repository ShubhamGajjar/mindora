import MindoraCore
import SwiftUI

/// Mindora's main window: a sidebar of sections and the selected section's screen.
public struct MainWindowView: View {
    /// The `Window` scene's ID, for `openWindow(id:)`.
    public static let windowID = "main"

    @Bindable private var model: MainWindowModel
    private let services: MainWindowServices?
    @State private var columns = NavigationSplitViewVisibility.all

    /// `services` backs the sections other than Meetings; without them those sections say so.
    public init(model: MainWindowModel, services: MainWindowServices? = nil) {
        self.model = model
        self.services = services
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView(
                selection: $model.section, status: mindoraStatus, models: model.status, memory: memoryActions, badges: badges,
                recording: model.meetings.recordingSince.map { SidebarRecording(since: $0, paused: model.meetings.recordingPaused) })
                .toolbar(removing: .sidebarToggle)
                // BShell: a 212 pt panel floating 10 pt inside the window's edge.
                .navigationSplitViewColumnWidth(min: 232, ideal: 236, max: 300)
        } detail: {
            detail
                // A new detail per section: with a meeting pushed on the Meetings stack, SwiftUI kept
                // that stack and ignored the sidebar until the meeting was closed. The open meeting
                // lives in the model (`meetings.path`), so it's still there on coming back.
                .id(model.section)
                // B2: the content cross-fades in 120 ms as the sidebar's highlight snaps; instant
                // when saving power or with Reduce Motion.
                .transition(.opacity)
                .animation(MotionTierModel.shared.tier.fade, value: model.section)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.surface)
                // With the sidebar hidden, headers start after the traffic lights.
                .environment(\.headerClearsTrafficLights, columns == .detailOnly)
        }
        // Each screen draws its own header in the title bar area, as in the design: no title, and
        // a transparent title bar (there's no toolbar, so the header's buttons get the clicks).
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background(TransparentTitleBar(solid: services?.shell.reduceTransparency ?? false))
        .transparencyRoot(services?.shell.reduceTransparency ?? false)
        .frame(minWidth: 860, minHeight: 540)
        // B16: every question in the window leads with the still mark; errors use the amber one
        // (`problemAlert`), set nearer to them.
        .dialogIcon(MarkIcon.image(.idle))
        .task { await model.meetings.run() }
        .task { await services?.monitorStatus(into: model) }
        .activatesAppWhileOpen()
    }

    /// Mindora's one status, for the sidebar's well (B2).
    private var mindoraStatus: MindoraStatus {
        let problem: String? =
            if case .failed = model.status.engine { "The engine isn't answering" } else { nil }
        return MindoraStatus.derive(
            activities: services?.shell.stack.activities ?? [], dictation: services?.dictationHUD?.phase ?? .idle,
            voice: services?.dictationHUD?.assistant ?? .idle, assistantRunning: services?.assistant?.isRunning ?? false,
            routing: model.status.routing, listeningForCalls: model.listeningForCalls, problem: problem)
    }

    /// A count beside a section when something there waits on you: approvals on Assistant.
    private var badges: [SidebarSection: Int] {
        let approvals = services?.shell.stack.activities.filter { $0.kind == .approval && !$0.id.hasPrefix("call.") }.count ?? 0
        return approvals > 0 ? [.assistant: approvals] : [:]
    }

    /// The sidebar card's model list: the servers' loaded models and Mindora's autocomplete model.
    private var memoryActions: ModelMemoryActions {
        let autocomplete = services?.autocomplete?.controller
        let window = model
        return ModelMemoryActions(
            list: {
                let status = await MainActor.run { window.status }
                var items = await LoadedModels.fetch().map { loaded in
                    MemoryItem(
                        id: loaded.id, name: loaded.name, place: loaded.provider == .ollama ? "Ollama" : loaded.provider == .lmStudio ? "LM Studio" : loaded.provider.rawValue,
                        bytes: loaded.bytes, source: .server(loaded), job: status.jobs(for: loaded.name))
                }
                if let path = await autocomplete?.loadedModelPath {
                    let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
                    items.append(MemoryItem(
                        id: "mindora/autocomplete", name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
                        place: "Mindora engine", bytes: bytes, source: .autocomplete, job: "autocomplete"))
                }
                return items
            },
            unload: { item in
                let freed: Bool
                switch item.source {
                case .server(let loaded): freed = await LoadedModels.unload(loaded)
                case .autocomplete:
                    await autocomplete?.unloadModel()
                    freed = true
                }
                // The card's number follows at once rather than at the next 15-second check.
                window.status.loaded = await LoadedModels.fetch()
                return freed
            },
            config: services?.config)
    }

    @ViewBuilder private var detail: some View {
        switch (model.section, services) {
        case (.home, _):
            HomeScreen(window: model, services: services, memory: memoryActions)
        case (.statistics, _):
            StatisticsScreen(window: model, services: services)
        case (.meetings, _):
            MeetingsScreen(model: model.meetings, services: services)
        case (let section, _) where !section.isBuilt:
            SectionPlaceholderView(section: section)
        case (.dictation, let services?) where services.dictation != nil:
            DictationSettingsView(settings: services.dictation!)
        case (.autocomplete, let services?) where services.autocomplete != nil:
            AutocompleteSectionView(settings: services.autocomplete!)
        case (.assistant, let services?) where services.assistant != nil:
            AssistantScreen(chat: services.assistant!, config: services.config, openDictation: { model.section = .dictation })
        case (.context, let services?):
            ContextSectionView(services: services)
        case (.notch, let services?):
            NotchSectionView(services: services)
        case (.models, let services?):
            ModelsSectionView(services: services, status: model.status, memory: memoryActions, openAutocomplete: { model.section = .autocomplete })
        case (.agents, let services?):
            AgentsSectionView(services: services)
        case (.settings, let services?):
            SettingsSectionView(services: services, openSection: { model.section = $0 })
        case (let section, _):
            SectionPlaceholderView(section: section, unavailable: true)
        }
    }
}

/// The section list, with the status card pinned to the bottom. The system sidebar keeps its
/// Liquid Glass; the rows are buttons that draw their own selection (a soft brand-blue fill, blue
/// icon and title), since the system highlight can't take the design's colours. Click a row, or
/// use ⌘1–⌘9 (Tab and Space with Full Keyboard Access).
/// A recording in progress, for the Meetings row's red dot and timer (UI1).
struct SidebarRecording: Equatable {
    var since: Date
    var paused: Bool
}

struct SidebarView: View {
    @Binding var selection: SidebarSection
    /// Mindora's one status (B2); the well that showed it was taken out (2026-12-20).
    let status: MindoraStatus
    /// Routing, the engine and the memory loaded models take: the card at the panel's foot (the
    /// user's ask, 2026-12-20: "that VRAM thing, it's needed there").
    var models: AssistantStatus?
    /// What's loaded and Unload, in the card's popover (the user's ask, 2026-12-21: as before).
    var memory: ModelMemoryActions?
    @State private var showsMemory = false
    /// A count beside a section when something there waits on you.
    var badges: [SidebarSection: Int] = [:]
    /// While a meeting records: a steady red dot and its time on the Meetings row.
    var recording: SidebarRecording?
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 30
    /// The status well's distance below the panel's top edge, under the traffic lights.
    static let wellTop: CGFloat = 36
    /// How far the floating panel sits inside the window's edges (BShell).
    static let inset: CGFloat = 10
    static let panelRadius: CGFloat = 14
    /// The first row's distance below the well.
    static let rowsTop: CGFloat = 8

    var body: some View {
        // The rows scroll; the models card stays at the panel's foot, outside the list. The panel is
        // laid out from the column's real safe area: 10 pt in from every window edge, its top up
        // under the traffic lights (extending the safe area made it run past the window's foot).
        GeometryReader { proxy in
            VStack(spacing: 0) {
                rows
                if let models {
                    // A click opens the models in memory, each with Unload, as before the redesign.
                    Button { showsMemory.toggle() } label: { SidebarStatusCard(status: models) }
                        .buttonStyle(.plain)
                        .disabled(memory == nil)
                        .help("Models in memory: unload one to free its memory")
                        .accessibilityHint("Shows the models in memory, each with Unload")
                        .popover(isPresented: $showsMemory, arrowEdge: .trailing) {
                            if let memory {
                                LoadedModelsPanel(actions: memory, engine: models.engine) {
                                    showsMemory = false
                                    selection = .models
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                }
            }
            .background { SidebarPanel(radius: Self.panelRadius) }
            .clipShape(RoundedRectangle(cornerRadius: Self.panelRadius, style: .continuous))
            .frame(
                width: max(0, proxy.size.width - 2 * Self.inset),
                height: max(0, proxy.size.height + proxy.safeAreaInsets.top - 2 * Self.inset))
            .offset(x: Self.inset, y: Self.inset - proxy.safeAreaInsets.top)
        }
        .background(Palette.surface.ignoresSafeArea())
        .overlay(alignment: .top) {
            // The title bar strip above the rows still moves the window (the traffic lights sit on top).
            Color.clear
                .frame(height: 40)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .onTapGesture(count: 2) { TitleBarDoubleClick.perform() }
                .allowsWindowActivationEvents(true)
                .ignoresSafeArea(.container, edges: .top)
                .accessibilityHidden(true)
        }
        .accessibilityLabel("Sections")
    }

    private var rows: some View {
        List {
            ForEach(SidebarSection.primary) { row($0) }
            ForEach(SidebarSection.secondary) { section in
                // The divider rides on the first row below it: a row of its own would get the
                // list's minimum row height.
                row(section, dividerAbove: section == SidebarSection.secondary.first)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        // The well and the rows start at a fixed height from the window's top edge, so nothing
        // jumps between sections with toolbar tabs and without (D9).
        // The rows start under the traffic lights. No status well at the top: the user took it out
        // (2026-12-20); Today's Now card shows what's running.
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: Self.wellTop + Self.rowsTop)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private func row(_ section: SidebarSection, dividerAbove: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if dividerAbove {
                // The group below is named, as in System Settings (UI1): Models, Agents, Notch and
                // Settings set Mindora up; the rows above are what it does.
                // BShell: a small uppercase caption.
                Text("Setup")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.22)
                    .textCase(.uppercase)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.leading, 10)
                    .padding(.top, 14)
                    .padding(.bottom, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            button(section)
        }
        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
        .listRowSeparator(.hidden)
    }

    private func button(_ section: SidebarSection) -> some View {
        let selected = section == selection
        let badge = badges[section] ?? 0
        return Button {
            selection = section
        } label: {
            // BShell: the icon in Mindora blue and the name; the selected row gets a grey fill, not a
            // colour. The key (⌘0–⌘9) shows only in the tooltip after a moment's hover (the user's
            // ask, 2026-12-20).
            HStack(spacing: 9) {
                SidebarGlyph(icon: section.icon)
                    .foregroundStyle(Brand.blue)
                    .frame(width: 16)
                Text(section.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if section == .meetings, let recording {
                    RecordingBadge(recording: recording)
                } else if badge > 0 {
                    CountBadge(count: badge, attention: true)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(SidebarRowStyle(selected: selected))
        .help(section.number.map { "\(section.title) (⌘\($0))" } ?? section.title)
        .accessibilityLabel(accessibilityTitle(section, badge: badge))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func accessibilityTitle(_ section: SidebarSection, badge: Int) -> String {
        if section == .meetings, recording != nil { return "\(section.title), recording" }
        if badge > 0 { return "\(section.title), \(badge) waiting for you" }
        return section.title
    }
}

/// The status well (B2, BShell): Mindora's one status at the top of the sidebar: the mark in its
/// state, the state's word and one line. A click opens Today. When something waits on you, the word
/// is amber and an amber ring sits around the still mark.
struct StatusWell: View {
    let status: MindoraStatus
    var open: () -> Void
    @Environment(\.motionTier) private var motion

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ZStack {
                    if status.tone == .attention {
                        Circle().strokeBorder(Brand.needsApproval, lineWidth: 1.5)
                    }
                    MindoraMark(state: status.mark)
                        .frame(width: MarkSize.statusWell, height: MarkSize.statusWell)
                }
                .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(status.word)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(status.tone == .attention ? Brand.needsApproval : Palette.text)
                        .lineLimit(1)
                    // The time ticks only while something runs: nothing redraws at rest.
                    if status.since != nil {
                        TimelineView(.periodic(from: status.since ?? .now, by: 1)) { context in
                            lineText(status.line(at: context.date))
                        }
                    } else {
                        lineText(status.line)
                    }
                }
                .contentTransition(.opacity)
                .animation(motion.fade, value: status.word + status.line)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 10)
            // BShell: a soft fill, no border.
            .background(SidebarFill.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(SidebarCardStyle())
        .help("Open Today (⌘0)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.accessibilityLabel(at: .now))
        .accessibilityHint("Opens Today")
        .accessibilityAddTraits(.isButton)
    }

    private func lineText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(Palette.secondaryText)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// A small count beside a sidebar row or a card's title: amber when it waits on you.
struct CountBadge: View {
    let count: Int
    var attention = false

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 10, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(attention ? Brand.needsApproval : Palette.secondaryText)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(attention ? Brand.needsApproval.opacity(0.14) : Palette.chip, in: Capsule())
            .accessibilityHidden(true)
    }
}

/// The routing mode and how much of this Mac's memory the loaded models take, at the bottom of
/// the sidebar: a frosted card, so it reads at any glass tint.
struct SidebarStatusCard: View {
    let status: AssistantStatus
    @ScaledMetric(relativeTo: .callout) private var barHeight: CGFloat = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                Text(status.routing.displayName)
                    .windowText(.label)
                    .foregroundStyle(Palette.text)
            }
            // Engine health and how many models are loaded (UI1), then their memory.
            // Wrapped, never clipped (the user's report, 2026-12-20).
            Text(status.engineLine)
                .windowText(.meta)
                .foregroundStyle(engineFailed ? Brand.needsApproval : Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
            Text(memoryLine)
                .windowText(.meta)
                .foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            Capsule()
                .fill(Palette.track)
                .frame(height: barHeight)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule()
                            .fill(Brand.blue)
                            .frame(width: max(status.memoryFraction > 0 ? barHeight : 0, proxy.size.width * status.memoryFraction))
                    }
                }
                .padding(.top, 6)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12.5)
        .padding(.top, 14)
        .padding(.bottom, 12.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.sidebarCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.sidebarCardBorder))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Routing: \(status.routing.displayName). \(status.engineLine). Model: \(status.activeModel ?? "none running"). Model memory: \(status.memoryText).")
    }

    /// "21 of 48 GB", or why there's no number.
    private var memoryLine: String {
        guard status.checked, status.anyLoaded else { return status.memoryText }
        return status.memoryText
    }

    private var engineFailed: Bool {
        if case .failed = status.engine { return true }
        return false
    }

    private var dotColor: Color {
        switch status.routing {
        case .localOnly: Brand.success
        case .auto: Brand.blue
        case .manual: Palette.secondaryText
        }
    }
}

/// A section's page: its title, centred control and buttons in the toolbar, the page's one banner
/// slot (B2), then its content on the window's solid surface.
struct SectionPage<Trailing: View, Content: View>: View {
    let section: SidebarSection
    /// Grey words after the title ("Sunday 20 December").
    var subtitle: String?
    /// The control centred in the toolbar: the section's tabs (D2), a search field or a picker (D9).
    var tabs: AnyView?
    /// The centred control draws its own glass (a search field).
    var centerHasOwnGlass = false
    /// The page's one message, under the toolbar (B2): at most one per page.
    var banner: AnyView?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    init(
        _ section: SidebarSection, subtitle: String? = nil, tabs: AnyView? = nil, centerHasOwnGlass: Bool = false, banner: AnyView? = nil,
        @ViewBuilder trailing: () -> Trailing, @ViewBuilder content: () -> Content
    ) {
        self.section = section
        self.subtitle = subtitle
        self.tabs = tabs
        self.centerHasOwnGlass = centerHasOwnGlass
        self.banner = banner
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        ScreenLayout {
            ToolbarBand()
        } content: {
            VStack(spacing: 0) {
                if let banner {
                    banner
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                        .transition(.opacity)
                }
                content
                    .scrollContentBackground(.hidden)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Palette.surface)
        }
        .navigationTitle(section.title)
        // The title, the centred control and the buttons in the window's own toolbar, as Activity
        // Monitor has them (D2, D9): there macOS gives the system's controls their Liquid Glass, a
        // press never drags the window, and every section's toolbar is the same height.
        .toolbar {
            SectionToolbar(title: section.title, subtitle: subtitle, center: tabs, centerHasOwnGlass: centerHasOwnGlass) { trailing }
        }
    }
}

extension SectionPage where Trailing == EmptyView {
    init(
        _ section: SidebarSection, subtitle: String? = nil, tabs: AnyView? = nil, centerHasOwnGlass: Bool = false, banner: AnyView? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            section, subtitle: subtitle, tabs: tabs, centerHasOwnGlass: centerHasOwnGlass, banner: banner, trailing: { EmptyView() },
            content: content)
    }
}

/// A section that isn't built yet: what it will do and what's coming. `unavailable`: a built
/// section shown without the app's services (a preview).
struct SectionPlaceholderView: View {
    let section: SidebarSection
    var unavailable = false
    @ScaledMetric(relativeTo: .largeTitle) private var iconSize: CGFloat = 30
    @ScaledMetric(relativeTo: .largeTitle) private var badgeSize: CGFloat = 64

    var body: some View {
        SectionPage(section) {
            Chip(unavailable ? "Needs the running app" : "Coming soon")
        } content: {
            ScrollView {
                VStack(spacing: 20) {
                    SidebarGlyph(icon: section.icon)
                        .scaleEffect(iconSize / 16)
                        .frame(width: badgeSize, height: badgeSize)
                        .foregroundStyle(Brand.blue)
                        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.cardBorder))
                        .accessibilityHidden(true)
                    VStack(spacing: 8) {
                        Text(section.title)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(Palette.text)
                            .accessibilityAddTraits(.isHeader)
                        Text(section.promise)
                            .windowText(.body)
                            .foregroundStyle(Palette.secondaryText)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 440)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("What's coming")
                            .windowText(.label)
                            .foregroundStyle(Palette.text)
                        ForEach(section.upcoming, id: \.self) { item in
                            Label(item, systemImage: "circle.dashed")
                                .labelStyle(UpcomingLabelStyle())
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: 440, alignment: .leading)
                    .windowCard()
                    if section == .assistant {
                        AssistantTodayNote()
                    }
                }
                .padding(.horizontal, 40)
                .padding(.vertical, 36)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct UpcomingLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            configuration.icon.foregroundStyle(Palette.secondaryText)
            configuration.title
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .windowText(.body)
    }
}

// MARK: - Previews

#Preview("Main window") {
    MainWindowView(model: PreviewModels.window())
        .frame(width: 1200, height: 760)
}

#Preview("Main window, dark") {
    MainWindowView(model: PreviewModels.window(recording: true))
        .frame(width: 1200, height: 760)
        .preferredColorScheme(.dark)
}

#Preview("Main window, large text") {
    MainWindowView(model: PreviewModels.window(recording: true))
        .frame(width: 1280, height: 800)
        .dynamicTypeSize(.accessibility2)
}

private struct PlaceholderPreview: View {
    var body: some View {
        SectionPlaceholderView(section: .dictation).frame(width: 760, height: 560)
    }
}

#Preview("Placeholder") { PlaceholderPreview() }
#Preview("Placeholder, dark") { PlaceholderPreview().preferredColorScheme(.dark) }
#Preview("Placeholder, large text") { PlaceholderPreview().dynamicTypeSize(.accessibility2) }

private struct SidebarPreview: View {
    @State private var selection = SidebarSection.meetings

    var body: some View {
        SidebarView(
            selection: $selection,
            status: MindoraStatus.derive(activities: [], routing: .localOnly, listeningForCalls: true)
        ).frame(width: 240, height: 560)
    }
}

#Preview("Sidebar") { SidebarPreview() }
#Preview("Sidebar, dark") { SidebarPreview().preferredColorScheme(.dark) }
#Preview("Sidebar, large text") { SidebarPreview().dynamicTypeSize(.accessibility2) }

/// The sidebar's floating panel (BShell): Liquid Glass with a light grey (dark grey in dark mode)
/// frost, a hairline rim and a soft shadow; solid grey with Reduce Transparency on.
private struct SidebarPanel: View {
    let radius: CGFloat
    @Environment(\.reduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    private var grey: Color {
        scheme == .dark ? Color(red: 44 / 255, green: 44 / 255, blue: 48 / 255) : Color(red: 242 / 255, green: 243 / 255, blue: 246 / 255)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if reduceTransparency {
                shape.fill(grey)
            } else {
                shape.fill(grey.opacity(0.55))
                    .glassEffect(.regular, in: shape)
            }
            shape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.16 : 0.12), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.08), radius: 12, y: 4)
        .ignoresSafeArea()
    }
}

/// BShell's neutral fills: the well's, the selected row's, and a hovered or pressed row's.
enum SidebarFill {
    static let well = Color.primary.opacity(0.05)
    static let selected = Color.primary.opacity(0.09)
    static let hover = Color.primary.opacity(0.05)
    static let pressed = Color.primary.opacity(0.12)
}

/// A sidebar row: the selected one has the soft blue fill; any other shows a faint wash while the
/// pointer is over it, a little stronger while pressed, so it's clear what a click will pick.
private struct SidebarRowStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowBody(configuration: configuration, selected: selected)
    }
}

private struct SidebarRowBody: View {
    let configuration: ButtonStyle.Configuration
    let selected: Bool
    @State private var hovering = false
    @Environment(\.motionTier) private var motion

    var body: some View {
        configuration.label
            // The highlight reaches a little past the list's row margins, as in the design.
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill))
            .onHover { hovering = $0 }
            .animation(motion.fade, value: hovering)
            .animation(motion.snap, value: configuration.isPressed)
    }

    private var fill: Color {
        if selected { return SidebarFill.selected }
        if configuration.isPressed { return SidebarFill.pressed }
        return hovering ? SidebarFill.hover : .clear
    }
}

/// The status card: the same faint wash as a row while the pointer is over it, so it reads as a button.
private struct SidebarCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SidebarCardBody(configuration: configuration)
    }
}

private struct SidebarCardBody: View {
    let configuration: ButtonStyle.Configuration
    @State private var hovering = false
    @Environment(\.motionTier) private var motion

    var body: some View {
        configuration.label
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(configuration.isPressed ? Palette.sidebarPressed : hovering ? Palette.sidebarHover : .clear)
                    .allowsHitTesting(false))
            .onHover { hovering = $0 }
            .animation(motion.fade, value: hovering)
    }
}

/// The Meetings row's recording mark: a steady red dot (grey while paused) and the time so far,
/// once a second. Nothing pulses (the canvas's restraint rule).
struct RecordingBadge: View {
    let recording: SidebarRecording

    var body: some View {
        TimelineView(.periodic(from: recording.since, by: 1)) { context in
            HStack(spacing: 5) {
                Circle()
                    .fill(recording.paused ? Palette.secondaryText : Brand.recording)
                    .frame(width: 7, height: 7)
                Text(Self.elapsed(from: recording.since, to: context.date))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.secondaryText)
            }
        }
        .accessibilityHidden(true)
    }

    /// "12:41", "1:02:05".
    static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let (hours, minutes, rest) = (seconds / 3_600, seconds / 60 % 60, seconds % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}
