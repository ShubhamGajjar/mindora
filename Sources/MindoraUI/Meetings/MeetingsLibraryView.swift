import AppKit
import Foundation
import MindoraCore
import SwiftUI

/// The Meetings section: the library, and the detail and live screens pushed on top of it.
struct MeetingsScreen: View {
    @Bindable var model: MeetingLibraryModel
    /// For Import… (B5); nil in previews.
    var services: MainWindowServices?

    /// The screen for the path's last route, drawn directly: no NavigationStack. Nested in the
    /// window's split view, a pushed meeting stayed on top of every other section, so the sidebar
    /// did nothing until the meeting was closed. The path still lives in the model, so an open
    /// meeting is there again on coming back to Meetings.
    var body: some View {
        switch model.path.last {
        case .meeting(let id):
            // Keyed by meeting (Q6): a link opening another meeting gets its own view, player and load.
            MeetingDetailView(model: model.detail(for: id), back: back, library: model).id(id)
        case .live:
            LiveRecordingView(model: model, back: back)
        case nil:
            MeetingsLibraryView(model: model, services: services)
        }
    }

    private func back() {
        if !model.path.isEmpty { model.path.removeLast() }
    }
}

/// The library (B5, BMeetingsHome, BMeetingsManage): three views behind the toolbar's switch.
/// Meetings opens on the latest meeting's outcome beside a narrow list with search ready to type;
/// Folders files them; Trash holds what you deleted for 30 days. Import… and Record on the right.
struct MeetingsLibraryView: View {
    @Bindable var model: MeetingLibraryModel
    var services: MainWindowServices?
    /// The folder waiting for Delete to be confirmed.
    @State private var folderToDelete: MeetingFolder?
    @State private var importing = false
    @State private var confirmingEmpty = false
    @Environment(\.motionTier) private var motion

    var body: some View {
        ScreenLayout {
            ToolbarBand()
        } content: {
            switch model.view {
            // The Trash shows beside the list now, from the Trash button under it (2026-12-21).
            case .meetings, .trash: meetingsView
            }
        }
        .navigationTitle("Meetings")
        // The section's toolbar (D9, B5): the view switch centred; Import… and Record on the right.
        .toolbar {
            // Search centred in the toolbar (the user's ask, 2026-12-21), in place of the view switch.
            SectionToolbar(
                title: "Meetings",
                // Ready to type as Meetings opens, to find a meeting fast, in a folder or not.
                center: AnyView(SearchField(
                    text: $model.query.text, prompt: "Search meetings", focusRequest: model.searchFocusRequest, autofocus: true, fixedWidth: 300,
                    label: "Search titles, people and transcripts")),
                centerHasOwnGlass: true
            ) {
                if model.view == .trash {
                    Button("Empty Trash…") { confirmingEmpty = true }
                        .buttonStyle(HeaderButtonStyle())
                        .disabled(model.trashed.isEmpty)
                }
                Button("Import…") { importing = true }
                    .buttonStyle(HeaderButtonStyle())
                    .help("Meetings from Yogurt, Granola, Markdown or text files, and captions")
                Button {
                    Task { await model.toggleRecording() }
                } label: {
                    Label(model.isRecording ? "Stop" : "Record", systemImage: model.isRecording ? "stop.fill" : "record.circle")
                }
                .buttonStyle(ProminentButtonStyle(tint: model.isRecording ? Brand.recordingFill : Brand.blueFill))
                .help(model.isRecording ? "Stop recording (⌘R)" : "Start recording (⌘R)")
                .accessibilityLabel(model.isRecording ? "Stop recording" : "Start recording")
            }
        }
        .sheet(isPresented: $importing) { MeetingsImportSheet(services: services) }
        .confirmationDialog("Empty the Trash?", isPresented: $confirmingEmpty, titleVisibility: .visible) {
            Button("Empty Trash", role: .destructive) { Task { await model.emptyTrash() } }
        } message: {
            Text("\(model.trashed.count) \(model.trashed.count == 1 ? "meeting is" : "meetings are") deleted for good, with recordings and slides. This can't be undone.")
        }
        .problemAlert(
            "Meetings didn't load",
            // A real binding (Q2): a constant one couldn't be dismissed while the error lasted, and
            // OK reloading straight into the same error opened it again and again.
            isPresented: Binding(
                get: { model.errorMessage != nil && !model.meetings.isEmpty },
                set: { if !$0 { model.dismissError() } }),
            message: (model.errorMessage ?? "") + "\n\nYour recordings and notes are safe on this Mac. Try again; if it keeps happening, quit and reopen Mindora."
        ) {
            Button("OK") { model.dismissError() }
            Button("Try Again") { Task { await model.reload() } }
        }
        .recordingErrorAlert(model)
        .problemAlert(
            "That didn't change",
            isPresented: Binding(get: { model.folderError != nil }, set: { if !$0 { model.folderError = nil } }),
            message: (model.folderError ?? "") + "\n\nNo meeting was deleted; everything is where it was. Try again."
        ) {
            Button("OK") { model.folderError = nil }
        }
        .confirmationDialog(
            "Delete the folder “\(folderToDelete?.name ?? "")”?", isPresented: .constant(folderToDelete != nil),
            titleVisibility: .visible, presenting: folderToDelete
        ) { folder in
            Button("Delete Folder", role: .destructive) {
                folderToDelete = nil
                Task { await model.deleteFolder(folder.id) }
            }
            Button("Cancel", role: .cancel) { folderToDelete = nil }
        } message: { folder in
            Text(folder.meetingCount == 0
                ? "The folder is empty."
                : "Its \(folder.meetingCount == 1 ? "meeting goes" : "\(folder.meetingCount) meetings go") back to Unfiled; no meeting is deleted.")
        }
    }

    /// The narrow list and, beside it, the outcome of the meeting picked (the newest at first).
    @ViewBuilder private var meetingsView: some View {
        // With no meetings and no folders, the welcome; the Trash, still one click away, keeps the list.
        if model.isLibraryEmpty, !model.isRecording, model.folders.isEmpty, model.view != .trash {
            emptyState
        } else {
            HStack(spacing: 0) {
                MeetingsListColumn(model: model, folderToDelete: $folderToDelete)
                    .frame(width: 300)
                Divider()
                Group {
                    if model.view == .trash {
                        MeetingsTrashView(model: model)
                            .transition(.opacity)
                    } else if let id = model.shownID {
                        MeetingOutcomePage(model: model.detail(for: id)) { model.path.append(.meeting(id)) }
                            .id(id)
                            .transition(.opacity)
                    } else if model.showsNothing {
                        // Nothing picked (a click on empty space or a folder): nothing shown.
                        Color.clear
                    } else {
                        emptyState
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(motion.fade, value: model.shownID)
                .animation(motion.fade, value: model.view)
            }
        }
    }

    private var meetingList: some View {
        List {
            // The count is in the header's subtitle; a search or filter says what it found here.
            if !model.meetings.isEmpty, isFiltered {
                Text(header)
                    .windowText(.label)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.top, 6)
                    .listRowInsets(EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 24))
                    .listRowSeparator(.hidden)
            }
            // Grouped by day when sorted by date (UI3): "what happened this week" at a glance.
            ForEach(MeetingDayGroups.groups(model.meetings, sort: model.query.sort)) { group in
                Section {
                    ForEach(group.meetings) { meeting in
                        Button { model.path.append(.meeting(meeting.id)) } label: {
                            MeetingRow(meeting: meeting).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .draggable(meeting.id)
                        .contextMenu { MoveToFolderMenu(model: model, meeting: meeting) }
                        .listRowInsets(EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 24))
                        .listRowSeparatorTint(Palette.hairline)
                        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + MeetingRow.textInset }
                    }
                } header: {
                    if let title = group.title {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.secondaryText)
                            .padding(.top, 12)
                            .padding(.leading, 24 - 10)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.surface)
        .overlay { emptyState }
    }

    private var isFiltered: Bool {
        !model.query.text.isEmpty || model.query.app != nil || model.query.folderID != nil || (model.query.unfiledOnly && !model.folders.isEmpty)
    }

    private var header: String {
        let count = model.meetings.count
        return model.query.text.isEmpty && model.query.app == nil
            ? "\(count) \(count == 1 ? "meeting" : "meetings")"
            : "\(count) \(count == 1 ? "result" : "results")"
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.isLoading {
            ProgressView("Loading meetings…")
        } else if let message = model.errorMessage, model.meetings.isEmpty {
            ContentUnavailableView {
                Label("Couldn't load meetings", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await model.reload() } }
            }
        } else if model.isLibraryEmpty, !model.isRecording {
            ContentUnavailableView {
                // The still, grey mark: Mindora is here and waiting (D6).
                Label {
                    Text("No meetings yet")
                } icon: {
                    MindoraMark(state: .muted).frame(width: 56, height: 56)
                }
            } description: {
                Text("When a Teams, Meet or Zoom call starts, Mindora offers to record it. Notes, slides and action items show up here.")
            } actions: {
                Button("Start Recording") { Task { await model.toggleRecording() } }
                    .buttonStyle(ProminentButtonStyle())
            }
        } else if model.meetings.isEmpty, !model.isRecording || !model.query.text.isEmpty {
            if model.query.text.isEmpty, model.query.app == nil, let folder = model.selectedFolder {
                ContentUnavailableView(
                    "No meetings in “\(folder.name)”", systemImage: "folder",
                    description: Text("Drag meetings onto the folder, or right-click a meeting and choose Move to Folder."))
            } else if model.query.text.isEmpty, model.query.app == nil, model.scope == .unfiled {
                ContentUnavailableView(
                    "Every meeting is in a folder", systemImage: "tray",
                    description: Text("New meetings land here. All Meetings shows everything."))
            } else if model.query.text.isEmpty {
                ContentUnavailableView(
                    "No \(model.query.app?.displayName ?? "") meetings", systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("Try another app filter."))
            } else {
                ContentUnavailableView.search(text: model.query.text)
            }
        }
    }

    private var sortAndFilterMenu: some View {
        Menu {
            Picker("Sort By", selection: $model.query.sort) {
                ForEach(MeetingQuery.Sort.allCases) { Text($0.displayName).tag($0) }
            }
            Picker("App", selection: $model.query.app) {
                Text("All Apps").tag(MeetingApp?.none)
                ForEach(MeetingApp.allCases, id: \.self) { Text($0.displayName).tag(MeetingApp?.some($0)) }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 13, weight: .medium))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        // A menu ignores custom button styles: the system glass style, as the other header buttons.
        .adaptiveGlassButton()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .fixedSize()
        .help("Sort and filter meetings")
        .accessibilityLabel("Sort and filter")
    }
}

/// The library's folders as a source list (UI3): Unfiled and All Meetings, then each folder with
/// its count. Clicking one filters the list; meetings dropped on a row are filed in it. + makes a
/// folder; − deletes the selected one (after asking).
struct FolderSourceList: View {
    @Bindable var model: MeetingLibraryModel
    @Binding var folderToDelete: MeetingFolder?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    // Meetings in no folder: the default, so filing a meeting tidies it out of this list.
                    FolderChip(
                        title: "Unfiled", count: nil, systemImage: "tray", isSelected: model.scope == .unfiled,
                        select: { model.scope = .unfiled },
                        drop: { ids in Task { await model.move(ids, toFolder: nil) } }, style: .row
                    )
                    FolderChip(
                        title: "All Meetings", count: nil, systemImage: "tray.full", isSelected: model.scope == .all,
                        select: { model.scope = .all }, drop: { _ in }, style: .row
                    )
                    Text("Folders")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.secondaryText)
                        .padding(.leading, 8)
                        .padding(.top, 12)
                        .padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                    if model.folders.isEmpty {
                        Text("Drag meetings onto a folder to file them.")
                            .windowText(.meta)
                            .foregroundStyle(Palette.secondaryText)
                            .padding(.horizontal, 8)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(model.folders) { folder in
                        FolderChip(
                            title: folder.name, count: folder.meetingCount, systemImage: "folder",
                            isSelected: model.selectedFolderID == folder.id, isRenaming: model.renamingFolderID == folder.id,
                            select: { model.selectedFolderID = folder.id },
                            drop: { ids in Task { await model.move(ids, toFolder: folder.id) } },
                            rename: { name in await model.renameFolder(folder.id, to: name) },
                            cancelRename: { if model.renamingFolderID == folder.id { model.renamingFolderID = nil } }, style: .row
                        )
                        .contextMenu {
                            Button("Rename") { model.renamingFolderID = folder.id }
                            Button("Delete…", role: .destructive) { folderToDelete = folder }
                            Divider()
                            newFolderButton
                        }
                    }
                }
                .padding(10)
            }
            .contextMenu { newFolderButton }
            Divider()
            HStack(spacing: 4) {
                Button {
                    Task { await model.createFolder() }
                } label: {
                    Image(systemName: "plus").frame(width: 22, height: 22)
                }
                .help("New folder")
                .accessibilityLabel("New folder")
                Button {
                    folderToDelete = model.selectedFolder
                } label: {
                    Image(systemName: "minus").frame(width: 22, height: 22)
                }
                .disabled(model.selectedFolder == nil)
                .help("Delete the selected folder (its meetings go back to Unfiled)")
                .accessibilityLabel("Delete folder")
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private var newFolderButton: some View {
        Button("New Folder") { Task { await model.createFolder() } }
    }
}

/// The library's meetings grouped by day (UI3): Today, Yesterday, a weekday this week, then dates.
/// Only when sorted by date; other orders are one list.
enum MeetingDayGroups {
    struct Group: Identifiable {
        var id: String
        /// "TODAY", "YESTERDAY", "MONDAY", "12 DEC"; nil for one ungrouped list.
        var title: String?
        var meetings: [MeetingOverview]
    }

    static func groups(_ meetings: [MeetingOverview], sort: MeetingQuery.Sort, now: Date = .now, calendar: Calendar = .current) -> [Group] {
        guard sort == .newest || sort == .oldest else { return meetings.isEmpty ? [] : [Group(id: "all", title: nil, meetings: meetings)] }
        var groups: [Group] = []
        for meeting in meetings {
            let day = calendar.startOfDay(for: meeting.start)
            let id = "\(day.timeIntervalSince1970)"
            if groups.last?.id == id {
                groups[groups.count - 1].meetings.append(meeting)
            } else {
                groups.append(Group(id: id, title: title(for: day, now: now, calendar: calendar), meetings: [meeting]))
            }
        }
        return groups
    }

    static func title(for day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "TODAY" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) { return "YESTERDAY" }
        let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day ?? 99
        // In the calendar's own time zone, as the grouping is.
        let style = Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
        if (2..<7).contains(days) { return day.formatted(style.weekday(.wide)).uppercased() }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        return (sameYear ? day.formatted(style.day().month(.abbreviated)) : day.formatted(style.day().month(.abbreviated).year())).uppercased()
    }
}

/// One folder chip. While renaming it holds a text field: Return saves (a blank name is refused),
/// Esc cancels, clicking away saves.
struct FolderChip: View {
    let title: String
    let count: Int?
    let systemImage: String
    let isSelected: Bool
    var isRenaming = false
    let select: () -> Void
    let drop: ([String]) -> Void
    var rename: (String) async -> Bool = { _ in false }
    var cancelRename: () -> Void = {}
    /// A capsule chip, or a full-width source-list row (UI3).
    var style = Style.chip

    enum Style { case chip, row }

    @State private var draft = ""
    @State private var isTargeted = false
    @FocusState private var fieldFocused: Bool
    @ScaledMetric(relativeTo: .callout) private var height: CGFloat = 27
    @ScaledMetric(relativeTo: .callout) private var fieldWidth: CGFloat = 140

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .accessibilityHidden(true)
            if isRenaming {
                TextField("Folder name", text: $draft)
                    .textFieldStyle(.plain)
                    .windowText(.chip)
                    .foregroundStyle(Palette.text)
                    .frame(width: fieldWidth)
                    .focused($fieldFocused)
                    .onSubmit { commit(keepOpenIfRefused: true) }
                    .onExitCommand { cancelRename() }
                    .onAppear {
                        draft = title
                        Task { fieldFocused = true }
                    }
                    .onChange(of: fieldFocused) { _, focused in
                        // Clicking elsewhere saves; a blank name just puts the old one back.
                        if !focused, isRenaming { commit(keepOpenIfRefused: false) }
                    }
            } else {
                Text(title)
                    .lineLimit(1)
                if style == .row { Spacer(minLength: 4) }
                if let count {
                    Text("\(count)")
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Palette.selectionText.opacity(0.75) : Palette.secondaryText.opacity(0.8))
                }
            }
        }
        .windowText(style == .row ? .body : .chip)
        .foregroundStyle(textColor)
        .padding(.horizontal, style == .row ? 8 : 13)
        .frame(maxWidth: style == .row ? .infinity : nil, minHeight: style == .row ? 30 : height, alignment: .leading)
        .background(fill, in: shape)
        .overlay(shape.stroke(edge, lineWidth: isTargeted ? 2 : 1))
        .contentShape(shape)
        .onTapGesture { if !isRenaming { select() } }
        .dropDestination(for: String.self) { items, _ in
            // A dragged selection comes as one item, its meetings' IDs a line each.
            let ids = items.flatMap { $0.split(separator: "\n").map(String.init) }
            drop(ids)
            return !ids.isEmpty
        } isTargeted: { isTargeted = $0 }
        .accessibilityElement(children: isRenaming ? .contain : .ignore)
        .accessibilityLabel(count.map { "\(title), \($0) \($0 == 1 ? "meeting" : "meetings")" } ?? title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select() }
        .help(isRenaming ? "Return saves, Esc cancels" : "Show \(title.lowercased() == "all meetings" ? "every meeting" : "the meetings in \(title)")")
    }

    private var textColor: Color {
        if isSelected { return Palette.selectionText }
        return style == .row ? Palette.text : Palette.secondaryText
    }

    /// Lit while a meeting is dragged over it: a big, clear drop target.
    private var fill: Color {
        if isTargeted { return Brand.blue.opacity(0.14) }
        if isSelected { return Palette.selectionFill }
        return style == .row ? .clear : Palette.chip
    }

    private var edge: Color {
        if isTargeted { return Brand.blue }
        return isRenaming ? Brand.blue.opacity(0.6) : .clear
    }

    private var shape: AnyShape {
        style == .row ? AnyShape(RoundedRectangle(cornerRadius: 7, style: .continuous)) : AnyShape(Capsule())
    }

    private func commit(keepOpenIfRefused: Bool) {
        let name = draft
        guard StoredMeetingFolder.cleanName(name) != nil else {
            if keepOpenIfRefused {
                NSSound.beep()
                fieldFocused = true
            } else {
                cancelRename()
            }
            return
        }
        guard name.trimmingCharacters(in: .whitespacesAndNewlines) != title else {
            cancelRename()
            return
        }
        Task { _ = await rename(name) }
    }
}

/// A meeting row's context menu: Move to Folder (each folder, New Folder…, Remove from Folder).
struct MoveToFolderMenu: View {
    let model: MeetingLibraryModel
    let meeting: MeetingOverview

    var body: some View {
        Menu("Move to Folder") {
            ForEach(model.folders) { folder in
                Button {
                    Task { await model.move([meeting.id], toFolder: folder.id) }
                } label: {
                    if meeting.folderID == folder.id {
                        Label(folder.name, systemImage: "checkmark")
                    } else {
                        Text(folder.name)
                    }
                }
                .disabled(meeting.folderID == folder.id)
            }
            if !model.folders.isEmpty { Divider() }
            Button("New Folder…") { Task { await model.createFolder(moving: [meeting.id]) } }
            Button("Remove from Folder") { Task { await model.move([meeting.id], toFolder: nil) } }
                .disabled(meeting.folderID == nil)
        }
        Button("New Folder") { Task { await model.createFolder() } }
    }
}

/// The header's search field: a capsule with a magnifying glass, ⌘F to get here.
struct SearchField: View {
    @Binding var text: String
    let prompt: String
    /// Each change puts the cursor in the field (⌘F). The field keeps its own focus: in the
    /// window's toolbar it's hosted apart from the page, where a page's focus binding doesn't reach
    /// it (the user's report: Meetings' search wasn't ready to type in).
    var focusRequest = 0
    /// Takes the cursor when it appears.
    var autofocus = false
    /// A set width (the toolbar's centred field); otherwise 220 pt, scaled with text size.
    var fixedWidth: CGFloat?
    /// What it searches, for VoiceOver and the tooltip.
    var label = "Search titles, people and transcripts"
    /// The tooltip's shortcut, when the screen has one.
    var shortcut: String? = "⌘F"
    @Environment(\.reduceTransparency) private var reduceTransparency
    @FocusState private var isFocused: Bool
    /// Bumped to put the cursor in the field through AppKit.
    @State private var focusTrigger = 0
    @ScaledMetric(relativeTo: .headline) private var height: CGFloat = 31
    @ScaledMetric(relativeTo: .headline) private var width: CGFloat = 220

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.secondaryText)
                .accessibilityHidden(true)
            TextField(text: $text, prompt: Text(prompt).foregroundStyle(Palette.secondaryText)) { Text(label) }
                .textFieldStyle(.plain)
                .windowText(.button)
                .foregroundStyle(Palette.text)
                .focused($isFocused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Palette.secondaryText)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
                .accessibilityLabel("Clear the search")
            }
        }
        .padding(.horizontal, 12)
        .frame(width: fixedWidth ?? width, height: height)
        // Glass like the header buttons beside it; opaque with Reduce Transparency.
        .glassEffect(reduceTransparency ? .identity : .regular.interactive(), in: .capsule)
        .background(reduceTransparency ? Palette.buttonFill : .clear, in: Capsule())
        .overlay {
            if isFocused || reduceTransparency {
                Capsule().strokeBorder(isFocused ? Brand.blue.opacity(0.6) : Palette.buttonBorder)
            }
        }
        .contentShape(Capsule())
        .onTapGesture { isFocused = true }
        // SwiftUI's focus doesn't reach a field in the window's toolbar (checked through
        // accessibility), so ⌘F and opening the section focus it through AppKit.
        .background(FieldFocuser(request: focusTrigger))
        .onChange(of: focusRequest) { focusTrigger += 1 }
        .task {
            // A moment's wait: the window takes the keyboard just after the page appears.
            guard autofocus else { return }
            try? await Task.sleep(for: .milliseconds(200))
            focusTrigger += 1
        }
        .help(shortcut.map { "\(label) (\($0))" } ?? label)
    }
}

/// A library row: the app's badge, the title, when and who, and how many slides.
struct MeetingRow: View {
    let meeting: MeetingOverview
    @ScaledMetric(relativeTo: .body) private var badgeSize: CGFloat = 36
    /// Where the text starts, for the separator.
    nonisolated static let textInset: CGFloat = 36 + 14

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: meeting.source == nil ? meeting.app.systemImage : "square.and.arrow.down")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.secondaryText)
                .frame(width: badgeSize, height: badgeSize)
                .windowCard(cornerRadius: 9)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(meeting.title)
                    .windowText(.rowTitle)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                MeetingFormat.subtitle(meeting)
                    .windowText(.meta)
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
                Text(ParticipantList.text(meeting.participants))
                    .windowText(.meta)
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if meeting.summarizing {
                // Steady, not spinning: it can take minutes, and nothing loops (D6).
                Label("Summarizing", systemImage: "text.badge.star")
                    .labelStyle(HeaderLabelStyle())
                    .windowText(.chip)
                    .foregroundStyle(Palette.selectionText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Palette.selectionFill, in: Capsule())
            }
            if meeting.slideCount > 0 {
                Label("\(meeting.slideCount) \(meeting.slideCount == 1 ? "slide" : "slides")", systemImage: "rectangle.on.rectangle")
                    .labelStyle(HeaderLabelStyle())
                    .windowText(.chip)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Palette.chip, in: Capsule())
            }
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meeting.title)
        .accessibilityValue(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        var parts = [
            meeting.start.formatted(date: .complete, time: .shortened), meeting.appName,
            Timestamp.spoken(meeting.duration), "with \(ParticipantList.text(meeting.participants))",
        ]
        if let source = meeting.sourceDescription { parts.append(source) }
        if meeting.summarizing { parts.append("summary being written") }
        if meeting.slideCount > 0 { parts.append("\(meeting.slideCount) \(meeting.slideCount == 1 ? "slide" : "slides")") }
        return parts.joined(separator: ", ")
    }
}

/// The pinned card for the recording in progress: the red recording mark and a live timer. Calm:
/// no flashing.
struct RecordingNowRow: View {
    let live: LiveMeeting
    @ScaledMetric(relativeTo: .body) private var markSize: CGFloat = 36

    var body: some View {
        HStack(spacing: 14) {
            MindoraMark(state: live.isPaused ? .muted : .recording)
                .frame(width: markSize, height: markSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(live.isPaused ? Brand.needsApproval : Brand.recording)
                        .frame(width: 7, height: 7)
                    Text(live.isPaused ? "Paused" : "Recording now")
                        .windowText(.meta)
                        .fontWeight(.semibold)
                        .foregroundStyle(live.isPaused ? Brand.needsApproval : Brand.recordingText)
                }
                Text(live.title)
                    .windowText(.rowTitle)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Text("\(live.appName) · \(ParticipantList.text(live.participants))")
                    .windowText(.meta)
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(timerInterval: live.startedAt...Date.distantFuture, countsDown: false)
                .font(.system(size: 17, weight: .medium, design: .rounded).monospacedDigit())
                .foregroundStyle(Palette.secondaryText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Brand.recording.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Brand.recording.opacity(0.25)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(live.isPaused ? "Recording paused" : "Recording now"): \(live.title), \(live.appName)")
        .accessibilityHint("Opens the live transcript")
    }
}

// MARK: - Previews

#Preview("Library") {
    PreviewModels.LibraryHost()
        .frame(width: 720, height: 560)
}

#Preview("Library, dark") {
    PreviewModels.LibraryHost(recording: true)
        .frame(width: 720, height: 560)
        .preferredColorScheme(.dark)
}

#Preview("Library, large text") {
    PreviewModels.LibraryHost(recording: true)
        .frame(width: 720, height: 640)
        .dynamicTypeSize(.accessibility2)
}

#Preview("Library, empty") {
    PreviewModels.LibraryHost(empty: true)
        .frame(width: 720, height: 480)
}

#Preview("Library, empty, dark") {
    PreviewModels.LibraryHost(empty: true)
        .frame(width: 720, height: 480)
        .preferredColorScheme(.dark)
}

#Preview("Library, empty, large text") {
    PreviewModels.LibraryHost(empty: true)
        .frame(width: 720, height: 480)
        .dynamicTypeSize(.accessibility2)
}

private struct RowsPreview: View {
    var body: some View {
        List {
            RecordingNowRow(live: PreviewModels.liveMeeting)
            ForEach(SampleMeetings.records().prefix(3).map(\.overview)) { MeetingRow(meeting: $0) }
        }
        .frame(width: 620, height: 420)
    }
}

#Preview("Rows") { RowsPreview() }
#Preview("Rows, dark") { RowsPreview().preferredColorScheme(.dark) }
#Preview("Rows, large text") { RowsPreview().dynamicTypeSize(.accessibility2) }

/// The recording in progress, pinned above the list. It alone reads `live`, so a caption redraws
/// this row and not the whole library (Q3).
struct PinnedRecordingRow: View {
    let model: MeetingLibraryModel

    var body: some View {
        if let live = model.live {
            Button { model.path.append(.live) } label: {
                RecordingNowRow(live: live).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

/// Puts the cursor in the text field beside it, through AppKit: each change of `request` finds the
/// nearest editable NSTextField around this view and makes it the window's first responder.
private struct FieldFocuser: NSViewRepresentable {
    let request: Int

    final class Coordinator {
        var last = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard context.coordinator.last != request else { return }
        context.coordinator.last = request
        DispatchQueue.main.async { Self.focus(from: view) }
    }

    /// The first ancestor holding an editable text field: that field is this search field's.
    static func focus(from view: NSView) {
        var ancestor = view.superview
        while let current = ancestor {
            if let field = field(in: current) {
                view.window?.makeFirstResponder(field)
                return
            }
            ancestor = current.superview
        }
    }

    private static func field(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews {
            if let field = field(in: subview) { return field }
        }
        return nil
    }
}
