import AppKit
import MindoraCore
import SwiftUI

/// The Meetings view's narrow column (B5, BMeetingsHome): search, ready to type, two filters and
/// the meetings grouped by day; the recording in progress pinned on top. A click shows that
/// meeting's outcome beside it.
struct MeetingsListColumn: View {
    @Bindable var model: MeetingLibraryModel
    /// The folder − asks about (the screen shows the question).
    @Binding var folderToDelete: MeetingFolder?
    /// Meetings picked with Shift-click (a range) or ⌘-click (one more); a plain click picks one.
    @State private var picked: Set<MeetingOverview.ID> = []
    /// Where a Shift-click range starts.
    @State private var anchor: MeetingOverview.ID?
    /// The folders opened in the tree, kept between launches.
    @AppStorage("meetings.openFolders") private var openFoldersRaw = ""
    /// The folder last clicked: − deletes it.
    @State private var pickedFolder: MeetingFolder.ID?
    /// Date (newest first, the default) or name, kept between launches.
    @AppStorage("meetings.sortByName") private var sortByName = false
    /// A meeting from a folder is dragged over the list, outside any folder: dropping takes it out.
    @State private var unfilingTargeted = false
    @Environment(\.motionTier) private var motion

    private var openFolders: Set<String> { Set(openFoldersRaw.split(separator: ",").map(String.init)) }

    /// A folder is open when you opened it, or while a search finds meetings in it.
    private func isOpen(_ folder: MeetingFolder) -> Bool {
        openFolders.contains(folder.id) || (!model.query.text.isEmpty && !meetings(in: folder).isEmpty)
    }

    private func meetings(in folder: MeetingFolder) -> [MeetingOverview] {
        model.meetings.filter { $0.folderID == folder.id }
    }

    private var unfiled: [MeetingOverview] { model.meetings.filter { $0.folderID == nil } }

    /// Folders shown: all of them, or while searching only those with a match.
    private var shownFolders: [MeetingFolder] {
        let folders = model.query.text.isEmpty ? model.folders : model.folders.filter { !meetings(in: $0).isEmpty }
        // Folders have no date, so they're always in name order, whichever way meetings sort (the
        // user's ask, 2026-12-21).
        return folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.isRecording {
                PinnedRecordingRow(model: model)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
            }
            // A tree, as a notes app's file list (the user's picture, 2026-12-21): each folder opens
            // to its meetings, indented; the meetings in no folder follow, by day.
            // A plain scrolling column, not a List: its empty space takes clicks (they clear what's
            // picked) and drops (they take a meeting out of its folder), which a List kept for itself.
            GeometryReader { proxy in
                ScrollView {
                    // One flat run of rows, each keyed by what it is ("f:" a folder, "m:" a meeting): a
                    // meeting moved out of a folder redraws in its new place. Nested groups kept the
                    // old row, still indented under a folder (the user's report, 2026-12-21).
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(treeRows) { item in
                            switch item {
                            case .folder(let folder):
                                folderRow(folder)
                            case .meeting(let meeting, let inFolder):
                                if inFolder {
                                    row(meeting, indent: 18)
                                } else {
                                    // Dropped on a meeting in no folder, a meeting leaves its folder too.
                                    row(meeting, indent: 0)
                                        .dropDestination(for: String.self) { items, _ in unfile(items) }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                    .background {
                        // The empty space: a click clears; a drop takes meetings out of their folder.
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { clearPicks() }
                            .dropDestination(for: String.self) { items, _ in unfile(items) } isTargeted: { unfilingTargeted = $0 }
                    }
                }
            }
            .overlay {
                if unfilingTargeted {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Brand.blue.opacity(0.6), lineWidth: 2)
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if model.meetings.isEmpty, !model.isLoading, !model.query.text.isEmpty {
                    ContentUnavailableView.search(text: model.query.text)
                }
            }
            Divider()
            bottomBar
        }
        .background(Palette.surface)
        // The tree shows every meeting; folders are its branches.
        .onAppear {
            if model.scope != .all { model.scope = .all }
            applySort()
        }
        .onChange(of: sortByName) { applySort() }
        // A picked meeting that left the list (trashed, filtered out) is no longer picked.
        .onChange(of: model.meetings.map(\.id)) { _, ids in picked.formIntersection(ids) }
    }

    /// The tree as one list: each folder, its meetings while it's open, then the meetings in no
    /// folder, newest first or by name (no date headings; the user's ask, 2026-12-21).
    enum TreeRow: Identifiable {
        case folder(MeetingFolder)
        case meeting(MeetingOverview, inFolder: Bool)

        var id: String {
            switch self {
            case .folder(let folder): "f:" + folder.id
            case .meeting(let meeting, _): "m:" + meeting.id
            }
        }
    }

    private var treeRows: [TreeRow] {
        var rows: [TreeRow] = []
        for folder in shownFolders {
            rows.append(.folder(folder))
            if isOpen(folder) { rows += meetings(in: folder).map { .meeting($0, inFolder: true) } }
        }
        rows += unfiled.map { .meeting($0, inFolder: false) }
        return rows
    }

    // MARK: Folders

    private func folderRow(_ folder: MeetingFolder) -> some View {
        let open = isOpen(folder)
        return FolderChip(
            title: folder.name, count: folder.meetingCount, systemImage: open ? "chevron.down" : "chevron.right",
            isSelected: pickedFolder == folder.id, isRenaming: model.renamingFolderID == folder.id,
            select: {
                // Only what was clicked last is highlighted: the folder now, no meeting.
                pickedFolder = folder.id
                picked = []
                model.showsNothing = true
                withAnimation(motion.snap) { toggle(folder) }
            },
            drop: { ids in
                // Moved: the selection is done with.
                picked = []
                Task { await model.move(ids, toFolder: folder.id) }
            },
            rename: { name in await model.renameFolder(folder.id, to: name) },
            cancelRename: { if model.renamingFolderID == folder.id { model.renamingFolderID = nil } }, style: .row)
        .contextMenu {
            Button("Rename") { model.renamingFolderID = folder.id }
            Button("Delete…", role: .destructive) { folderToDelete = folder }
        }
        .padding(.horizontal, 8)
    }

    private func applySort() {
        let sort: MeetingQuery.Sort = sortByName ? .title : .newest
        if model.query.sort != sort { model.query.sort = sort }
    }

    private func toggle(_ folder: MeetingFolder) {
        var open = openFolders
        if open.contains(folder.id) { open.remove(folder.id) } else { open.insert(folder.id) }
        openFoldersRaw = open.sorted().joined(separator: ",")
    }

    /// + makes a folder (its name ready to type); − deletes the folder last clicked, after asking;
    /// Trash on the right shows what you deleted, beside the list.
    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                Task {
                    if let folder = await model.createFolder() { pickedFolder = folder.id }
                }
            } label: {
                Image(systemName: "plus").frame(width: 22, height: 22)
            }
            .help("New folder")
            .accessibilityLabel("New folder")
            Button {
                folderToDelete = model.folders.first { $0.id == pickedFolder }
            } label: {
                Image(systemName: "minus").frame(width: 22, height: 22)
            }
            .disabled(!model.folders.contains { $0.id == pickedFolder })
            .help(model.folders.first { $0.id == pickedFolder }.map { "Delete “\($0.name)” (its meetings stay, out of any folder)" } ?? "Click a folder to delete it")
            .accessibilityLabel("Delete folder")
            Spacer()
            // Sort: a click switches between Date (newest first) and Name, beside Trash.
            Button {
                sortByName.toggle()
            } label: {
                // The icon alone; its name shows on hover (the user's ask, 2026-12-21).
                Image(systemName: sortByName ? "textformat" : "arrow.up.arrow.down").frame(width: 22, height: 22)
            }
            .accessibilityLabel(sortByName ? "Sorted by name; switch to date" : "Sorted by date, newest first; switch to name")
            .help(sortByName ? "Sort: by name (click for newest first)" : "Sort: newest first (click for by name)")
            Button {
                withAnimation(motion.fade) { model.view = model.view == .trash ? .meetings : .trash }
            } label: {
                Image(systemName: model.view == .trash ? "trash.fill" : "trash")
                    .frame(width: 22, height: 22)
                    // Blue while the Trash shows; otherwise the bar's grey.
                    .foregroundStyle(model.view == .trash ? AnyShapeStyle(Palette.selectionText) : AnyShapeStyle(Palette.secondaryText))
            }
            .help(model.view == .trash ? "Trash (click to go back to the meeting)" : "Trash: meetings you deleted, kept 30 days")
            .accessibilityLabel("Trash")
            .accessibilityAddTraits(model.view == .trash ? [.isSelected] : [])
        }
        .buttonStyle(.borderless)
        // One grey for +, −, Date and Trash (the user's ask, 2026-12-21).
        .foregroundStyle(Palette.secondaryText)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    // MARK: Picking several

    /// The meetings in the order they're listed, for a Shift-click range.
    private var ordered: [MeetingOverview.ID] {
        let inFolders = shownFolders.filter(isOpen).flatMap { meetings(in: $0).map(\.id) }
        return inFolders + unfiled.map(\.id)
    }

    private func click(_ meeting: MeetingOverview) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.shift), let anchor, let from = ordered.firstIndex(of: anchor), let to = ordered.firstIndex(of: meeting.id) {
            picked = Set(ordered[min(from, to)...max(from, to)])
        } else if flags.contains(.command) {
            if picked.isEmpty, let shown = model.shownID { picked = [shown] }
            if picked.contains(meeting.id) { picked.remove(meeting.id) } else { picked.insert(meeting.id) }
            anchor = meeting.id
        } else {
            picked = []
            anchor = meeting.id
            if model.view == .trash { model.view = .meetings }
            withAnimation(motion.snap) {
                model.showsNothing = false
                model.selectedID = meeting.id
            }
        }
        // Only what was clicked last is highlighted: the meeting now, no folder.
        pickedFolder = nil
    }

    /// A click on the list's empty space: nothing picked, nothing shown.
    private func clearPicks() {
        picked = []
        anchor = nil
        pickedFolder = nil
        if model.view == .trash { model.view = .meetings }
        withAnimation(motion.fade) { model.showsNothing = true }
    }

    /// Meetings dropped outside any folder leave theirs. Only meetings in a folder count.
    private func unfile(_ items: [String]) -> Bool {
        let ids = items.flatMap { $0.split(separator: "\n").map(String.init) }
        let filed = ids.filter { id in model.meetings.first { $0.id == id }?.folderID != nil }
        guard !filed.isEmpty else { return false }
        picked = []
        Task { await model.move(filed, toFolder: nil) }
        return true
    }

    /// What a drag or a right-click on this row acts on: the whole selection when the row is in it.
    private func targets(_ meeting: MeetingOverview) -> [MeetingOverview.ID] {
        picked.count > 1 && picked.contains(meeting.id) ? ordered.filter(picked.contains) : [meeting.id]
    }

    private func row(_ meeting: MeetingOverview, indent: CGFloat) -> some View {
        let selected = picked.count > 1 ? picked.contains(meeting.id) : (model.view == .meetings && meeting.id == model.shownID)
        // Not a Button: a button takes the mouse-down, so a drag never started (the user's report,
        // 2026-12-21: a meeting couldn't be dragged onto a folder). Taps are read directly.
        return MeetingCompactRow(meeting: meeting, selected: selected)
            .contentShape(Rectangle())
            // A picked row drags the whole selection, one ID a line.
            .draggable(targets(meeting).joined(separator: "\n")) {
                MeetingDragPreview(title: meeting.title, count: targets(meeting).count)
            }
            .onTapGesture(count: 2) { model.path.append(.meeting(meeting.id)) }
            .simultaneousGesture(TapGesture().onEnded { click(meeting) })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { click(meeting) }
        .contextMenu {
            let ids = targets(meeting)
            if ids.count > 1 {
                Menu("Move \(ids.count) Meetings to Folder") {
                    ForEach(model.folders) { folder in
                        Button(folder.name) {
                            picked = []
                            Task { await model.move(ids, toFolder: folder.id) }
                        }
                    }
                    if !model.folders.isEmpty { Divider() }
                    Button("New Folder…") { Task { await model.createFolder(moving: ids) } }
                    Button("Remove from Folder") {
                        picked = []
                        Task { await model.move(ids, toFolder: nil) }
                    }
                }
                Divider()
                Button("Move \(ids.count) Meetings to Trash", role: .destructive) {
                    picked = []
                    Task { await model.moveToTrash(ids) }
                }
            } else {
                Button("Open") { model.path.append(.meeting(meeting.id)) }
                MoveToFolderMenu(model: model, meeting: meeting)
                Divider()
                Button("Move to Trash", role: .destructive) { Task { await model.moveToTrash(meeting.id) } }
            }
        }
        .padding(.leading, 8 + indent)
        .padding(.trailing, 8)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint("Shows its outcome; double-click opens it")
    }
}

/// A row in the narrow list: the title, when, how long and where, and who spoke as initials.
struct MeetingCompactRow: View {
    let meeting: MeetingOverview
    var selected = false

    var body: some View {
        // The title gets the row's whole width, up to two lines, never clipped to one (the user's
        // report, 2026-12-20); the time, length and app, then the speakers, below it.
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(meeting.title)
                    .windowText(.rowTitle)
                    .foregroundStyle(selected ? Palette.selectionText : Palette.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if meeting.summarizing {
                    Image(systemName: "text.badge.star").foregroundStyle(Palette.selectionText).help("Summary being written")
                }
            }
            HStack(alignment: .center, spacing: 8) {
                Text("\(MeetingFormat.clock(meeting.start)) · \(MeetingFormat.duration(meeting.duration)) · \(meeting.appName)")
                    .windowText(.meta)
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                SpeakerInitials(participants: meeting.participants)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(selected ? Palette.selectionFill : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meeting.title)
        .accessibilityValue("\(meeting.start.formatted(date: .abbreviated, time: .shortened)), \(Timestamp.spoken(meeting.duration)), \(meeting.appName)")
    }
}

/// Who spoke, as small coloured initials (at most four, then "+2").
struct SpeakerInitials: View {
    let participants: [Participant]
    var size: CGFloat = 18

    var body: some View {
        let shown = participants.prefix(4)
        HStack(spacing: -4) {
            ForEach(Array(shown)) { person in
                Text(Self.initial(person.name))
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(SpeakerPalette.color(for: person.id, in: participants), in: Circle())
                    .overlay(Circle().strokeBorder(Palette.surface, lineWidth: 1.5))
            }
            if participants.count > shown.count {
                Text("+\(participants.count - shown.count)")
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.leading, 6)
            }
        }
        .accessibilityHidden(true)
    }

    static func initial(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?")
    }
}

/// The page beside the list (B5, BMeetingsHome): the meeting's outcome first. What was decided,
/// what's to do and by whom (tick it off here), the summary with a few counts, then Ask.
struct MeetingOutcomePage: View {
    @Bindable var model: MeetingDetailModel
    var open: () -> Void

    var body: some View {
        Group {
            if let detail = model.detail {
                page(detail)
            } else if model.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Meeting unavailable", systemImage: "exclamationmark.triangle",
                    description: Text(model.errorMessage ?? "This meeting couldn't be opened."))
            }
        }
        .background(Palette.surface)
        .task { if model.detail == nil { await model.load() } else { await model.refresh() } }
    }

    private func page(_ detail: MeetingDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(detail)
                if !detail.decisions.isEmpty {
                    OutcomeBlock(title: "Decided") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(detail.decisions, id: \.self) { decision in
                                Label(decision, systemImage: "checkmark.seal")
                                    .labelStyle(DecisionLabelStyle())
                            }
                        }
                    }
                }
                if !detail.actionItems.isEmpty {
                    OutcomeBlock(title: "To do") {
                        ActionItemsList(items: detail.actionItems) { id in Task { await model.toggle(id) } }
                            .padding(.vertical, -6.25)
                    }
                }
                OutcomeBlock(title: "Summary") {
                    VStack(alignment: .leading, spacing: 10) {
                        summary(detail)
                        chips(detail)
                    }
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if let exchange = model.exchanges.last {
                    AnswerCard(
                        exchange: exchange,
                        onSource: { source in
                            model.jump(toTime: source.at)
                            open()
                        }, onDismiss: { model.dismiss(exchange.id) })
                        .transition(.opacity)
                }
                AskComposer(question: $model.question, prompt: "Ask about this meeting", onSubmit: model.ask)
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func header(_ detail: MeetingDetail) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(detail.overview.title)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 0) {
                    MeetingFormat.day(detail.overview.start)
                    Text(" ")
                    MeetingFormat.clock(detail.overview.start)
                    Text(" · ")
                    MeetingFormat.duration(detail.overview.duration)
                    Text(" · \(detail.overview.appName)")
                }
                .windowText(.meta)
                .foregroundStyle(Palette.secondaryText)
            }
            Spacer(minLength: 8)
            SpeakerInitials(participants: detail.overview.participants, size: 22)
            Button("Open", action: open)
                .buttonStyle(HeaderButtonStyle())
                .help("The whole meeting: who spoke when, the transcript, slides and speakers")
        }
    }

    @ViewBuilder private func summary(_ detail: MeetingDetail) -> some View {
        switch detail.summaryState {
        case .pending:
            Text("No summary yet. Mindora writes it as soon as a local model is ready.")
                .windowText(.body).foregroundStyle(Palette.secondaryText)
        case .markdown:
            MarkdownBlocks(text: detail.summary)
        case .ready:
            Text(detail.summary)
                .windowText(.body)
                .foregroundStyle(Palette.text)
                .lineSpacing(bodyLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func chips(_ detail: MeetingDetail) -> some View {
        let named = detail.overview.participants.filter { !$0.isMe && !$0.name.hasPrefix("Speaker") && $0.name != "Them" }.count
        return HStack(spacing: 8) {
            if !detail.slides.isEmpty {
                Chip("\(detail.slides.count) \(detail.slides.count == 1 ? "slide" : "slides")")
            }
            if named > 0 {
                Chip("\(named) \(named == 1 ? "speaker" : "speakers") named")
            }
            if !detail.notes.isEmpty {
                Chip("Your notes merged")
            }
        }
    }
}

/// A titled block on the outcome page: a small capital title, then its content.
struct OutcomeBlock<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .foregroundStyle(Palette.secondaryText)
                .accessibilityAddTraits(.isHeader)
            content
        }
    }
}

/// The Trash (B5, BMeetingsManage): what's left, how many days each has, and Restore on every row.
struct MeetingsTrashView: View {
    @Bindable var model: MeetingLibraryModel
    @Environment(\.motionTier) private var motion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Trash keeps meetings for \(TrashedMeeting.keptDays) days, recordings included. Then they're deleted for good.")
                    .windowText(.meta)
                    .foregroundStyle(Palette.secondaryText)
                if model.trashed.isEmpty {
                    ContentUnavailableView("The Trash is empty", systemImage: "trash", description: Text("Meetings you delete wait here."))
                        .frame(minHeight: 260)
                } else {
                    VStack(spacing: 0) {
                        ForEach(model.trashed) { meeting in
                            row(meeting)
                            if meeting.id != model.trashed.last?.id { Divider() }
                        }
                    }
                    .windowCard(cornerRadius: 12)
                }
                if let error = model.trashError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Brand.needsApproval)
                }
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .animation(motion.glide, value: model.trashed)
        .task { await model.loadTrash() }
    }

    private func row(_ meeting: TrashedMeeting) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title).windowText(.rowTitle).foregroundStyle(Palette.text).lineLimit(1)
                Text(detail(meeting)).windowText(.meta).foregroundStyle(Palette.secondaryText).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Restore") { Task { await model.restore(meeting.id) } }
                .controlSize(.small)
            Text("\(meeting.daysLeft()) day\(meeting.daysLeft() == 1 ? "" : "s")")
                .windowText(.meta).monospacedDigit()
                .foregroundStyle(meeting.daysLeft() <= 3 ? Brand.needsApproval : Palette.secondaryText)
                .frame(width: 56, alignment: .trailing)
                .help("Deleted for good in \(meeting.daysLeft()) days")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func detail(_ meeting: TrashedMeeting) -> String {
        var parts = ["Deleted \(meeting.trashedAt.formatted(.dateTime.day().month(.abbreviated)))"]
        if meeting.duration >= 60 { parts.append("\(Int((meeting.duration / 60).rounded())) min") }
        if meeting.keepsRecording { parts.append("recording kept") }
        return parts.joined(separator: " · ")
    }
}

/// Import… (B5): the four sources in one card, moved here from Settings.
struct MeetingsImportSheet: View {
    let services: MainWindowServices?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Import meetings").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            if let services {
                ImportSettingsView(services: services)
                    .frame(minHeight: 380)
            } else {
                Text("Importing needs the running app.").foregroundStyle(.secondary).padding(20)
            }
        }
        .frame(width: 560)
    }
}


/// Chips in rows, wrapping to the next line when the width runs out (the folder strip).
struct ChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        return arrange(subviews, width: width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placed = arrange(subviews, width: bounds.width)
        for (index, point) in placed.points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (points, CGSize(width: widest, height: y + rowHeight))
    }
}


/// What follows the pointer while meetings are dragged to a folder: the title, or how many.
struct MeetingDragPreview: View {
    let title: String
    let count: Int

    var body: some View {
        Label(count > 1 ? "\(count) meetings" : title, systemImage: count > 1 ? "doc.on.doc" : "doc.text")
            .font(.callout.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
    }
}
