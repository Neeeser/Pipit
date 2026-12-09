import AppKit
import PipitCore
import PipitServices
import SwiftUI

/// The meetings window: the archive on the left, one meeting on the right.
///
/// The same two-pane shape as the People window, for the same reason: a list
/// that grows to hundreds of rows needs search and grouping, and the thing it
/// selects needs room to be read.
public struct MeetingsWindowView: View {
    let model: MeetingsWindowModel

    @FocusState private var searchFocused: Bool
    /// Whether the first list has taken long enough to say so. The list from
    /// the last read usually arrives a frame after the window, and a word that
    /// shows for one frame is a flicker.
    @State private var loadingIsSlow = false
    /// Bound rather than left to the split view, so the toolbar can offer the
    /// sidebar back after a drag hides it.
    @State private var sidebar: NavigationSplitViewVisibility

    public init(model: MeetingsWindowModel) {
        self.init(model: model, sidebar: .all)
    }

    init(model: MeetingsWindowModel, sidebar: NavigationSplitViewVisibility) {
        self.model = model
        _sidebar = State(initialValue: sidebar)
    }

    /// Wide enough for the window buttons, the filter button and the list
    /// and folder switch to share the sidebar's half of the toolbar.
    static let sidebarMinWidth: CGFloat = 264
    static let sidebarMargin: CGFloat = 10

    public var body: some View {
        // The system split view, so the sidebar is the standard floating panel
        // with its own material, and the detail's commands go in the window's
        // toolbar. Each pane draws its own top edge, so there is no pair of
        // hand-drawn lines to keep level across the two.
        NavigationSplitView(columnVisibility: $sidebar) {
            // The system's own glass sidebar rather than the solid grey the
            // other split-view windows use: the toolbar, the tabs and the
            // player are glass, and a flat sidebar beside them read as a
            // different material.
            sidebarColumn
                .navigationSplitViewColumnWidth(min: Self.sidebarMinWidth, ideal: 288, max: 380)
        } detail: {
            MeetingsDetailPane(model: model)
                .frame(minWidth: 460)
        }
        // The meeting's own title heads the pane, so the window's would only
        // repeat "Meetings" beside the tabs.
        .toolbar(removing: .title)
        .toolbar { ShowSidebarButton(visibility: $sidebar) }
        // The search field, not the meeting's title, takes the keys when the
        // window opens: typing should find a meeting rather than rename one.
        .defaultFocus($searchFocused, true)
        .onChange(of: model.searchFieldFocusRequests) {
            guard sidebar == .detailOnly else {
                searchFocused = true
                return
            }
            // Asked for in the same update that brings the sidebar back, focus
            // was dropped: the field was not in the window yet.
            sidebar = .all
            Task { @MainActor in searchFocused = true }
        }
        // The find field takes the keys through AppKit, which SwiftUI does not
        // see, so the search field still read as focused and the next
        // Option-Command-F set it to what it already was, moving nothing.
        // Only on a press: opening a meeting changes the count too, and must
        // leave the keys in the search field.
        .onChange(of: model.detail?.findFieldFocusRequests) { old, new in
            if (new ?? 0) > (old ?? 0) { searchFocused = false }
        }
        .frame(minWidth: 900, minHeight: 560)
        .task {
            // Set as well as defaulted: without a key window the split view
            // still handed the first key view to the title field.
            searchFocused = true
            await model.reload()
        }
        .alert(
            model.pendingTrash?.title ?? "",
            isPresented: Binding(
                get: { model.pendingTrash != nil },
                set: { if !$0 { model.pendingTrash = nil } }
            )
        ) {
            // Captured here, while the alert still has one. The button's action
            // runs after the dismissal has cleared `pendingTrash`, so reading
            // it back there finds nothing to move.
            let trash = model.pendingTrash
            Button("Cancel", role: .cancel) { model.pendingTrash = nil }
            Button("Move to Trash", role: .destructive) {
                guard let trash else { return }
                Task { await model.performTrash(trash) }
            }
        } message: {
            Text(model.pendingTrash?.message ?? "")
        }
        .alert(
            "Not everything was moved",
            isPresented: Binding(
                get: { model.trashProblem != nil },
                set: { if !$0 { model.trashProblem = nil } }
            )
        ) {
            Button("OK", role: .cancel) { model.trashProblem = nil }
        } message: {
            Text(model.trashProblem ?? "")
        }
        .folderPrompts(model: model)
        // Writes a half-typed title or note before the window goes away. The
        // model saves 1.5 seconds after typing stops, so without this a close
        // inside that window loses what was typed.
        .onDisappear { model.end() }
    }

    // MARK: - sidebar

    /// Grouped once per pass and handed to the list and the footer. Both need
    /// it, and with a query typed the grouping walks every transcript the index
    /// holds, so asking twice does that walk twice.
    private var sidebarColumn: some View {
        let sections = model.sections
        let visible = sections.reduce(0) { $0 + $1.rows.count }
        // Once per pass, for the same reason `sections` is: the menu and the
        // offer both want it, and it walks every row the filter holds.
        let counts = model.sourceCounts
        return VStack(spacing: 0) {
            VStack(spacing: 8) {
                searchField
                if model.filter != .all || model.sourceFilter != nil { filterTags }
            }
            .padding(.horizontal, Self.sidebarMargin)
            .padding(.bottom, Self.sidebarMargin)
            // From the counts already in hand. `model.suggestedSource` walks
            // the rows again for them, and this runs on every keystroke.
            if let suggested = MeetingsDirectoryFilter.offeredSource(
                for: model.query, held: model.sourceFilter, counts: counts,
                listingFolders: model.showsFolderList
            ) {
                sourceOffer(suggested, counts)
            }
            if let open = model.openFolderRow {
                breadcrumb(open)
                Divider()
            }
            if model.showsFolderList {
                folderList
            } else {
                list(sections)
            }
            Divider()
            footer(visible: visible)
        }
        // In the sidebar's half of the window's toolbar, beside the window
        // buttons, where the row was empty. Beside the search field they left
        // it too narrow to type in.
        .toolbar { sidebarToolbar(counts) }
    }

    /// At the trailing end of the sidebar's half of the toolbar, over the
    /// search field's right edge, rather than against the window buttons.
    @ToolbarContentBuilder private func sidebarToolbar(_ counts: [MeetingSource: Int]) -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible)
        }
        ToolbarItemGroup {
            filterMenu(counts)
            modeSwitch
        }
    }

    /// Which of the two lists is showing. Two icons in the toolbar rather than
    /// a row of their own.
    private var modeSwitch: some View {
        Picker(
            "",
            selection: Binding(
                get: { model.mode }, set: { model.show($0) }
            )
        ) {
            ForEach(MeetingsListMode.allCases) { mode in
                Image(systemName: mode.symbol).tag(mode)
                    .help(mode.label)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private func breadcrumb(_ folder: FolderRow) -> some View {
        HStack(spacing: 6) {
            Button {
                model.closeFolder()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                    Text("Folders")
                }
            }
            .buttonStyle(.link)
            Text("/").foregroundStyle(.tertiary)
            Image(systemName: "folder.fill")
                .font(.system(size: 10))
                .foregroundStyle(FolderTint.color(folder.folder.tintIndex))
            Text(folder.name).fontWeight(.semibold).lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var folderList: some View {
        let folders = model.visibleFolders
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if folders.isEmpty {
                    emptyFolderList
                } else {
                    Text("Folders")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                    ForEach(folders) { folder in
                        FolderRowView(model: model, row: folder)
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder private var emptyFolderList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.query.isEmpty ? "No folders" : "No match").foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(12)
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            TextField(
                model.sourceFilter.map { "Search \($0.listName)" } ?? "Search",
                text: model.text(\.query)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .focused($searchFocused)
            .onSubmit { model.takeSuggestedSource() }
            // Backspace on an empty field drops the source, which is what
            // narrows the search, the way it drops a token in a field that
            // holds one. Its tag sits directly under the field.
            // The general form rather than `onKeyPress(.delete)`, which was
            // measured not to fire for the Delete key at all while this one
            // receives it as "\u{7F}".
            .onKeyPress { press in
                guard
                    SearchFieldKey.dropsHeldSource(
                        characters: press.characters, query: model.query,
                        hasSource: model.sourceFilter != nil
                    )
                else { return .ignored }
                model.sourceFilter = nil
                return .handled
            }
        }
        .sidebarSearchField(glass: true)
        .help(model.searchesTranscripts ? "Titles, notes, people and transcripts" : "Titles, notes and people")
    }

    /// Show, Source and Group by in one menu.
    ///
    /// They were three rows of controls above the list, and most people
    /// change them rarely. The icon fills in while the list is narrowed, so
    /// a narrowed list is never mistaken for the whole archive.
    private func filterMenu(_ counts: [MeetingSource: Int]) -> some View {
        let narrowed = model.filter != .all || model.sourceFilter != nil
        return Menu {
            filterMenuItems(counts)
        } label: {
            Label {
                Text("Show, source and grouping")
            } icon: {
                Image(nsImage: Self.filterSymbol(narrowed: narrowed))
            }
        }
        .menuIndicator(.hidden)
        .help("Show, source and grouping")
    }

    /// A standard toolbar button, so it takes the same glass as the list and
    /// folder switch beside it. Narrowed, its lines turn the accent colour,
    /// the way Mail marks a filter that is on. The toolbar redraws a template
    /// symbol in one plain colour and ignores SwiftUI's styles, so the
    /// coloured one is an image that is not a template.
    private static func filterSymbol(narrowed: Bool) -> NSImage {
        let name = "line.3.horizontal.decrease"
        guard narrowed,
            let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor]))
        else {
            return NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
        }
        symbol.isTemplate = false
        return symbol
    }

    @ViewBuilder private func filterMenuItems(_ counts: [MeetingSource: Int]) -> some View {
        Section("Show") {
            ForEach(MeetingsFilter.allCases) { filter in
                Toggle(
                    filter.label,
                    isOn: Binding(
                        get: { model.filter == filter },
                        set: { if $0 { model.filter = filter } }
                    )
                )
            }
        }
        Divider()
        // Meaningless over a list of folders, where no row has a source or a
        // date of its own.
        sourceMenu(counts).disabled(model.showsFolderList)
        Menu("Group by") {
            groupingChoice(.automatic)
            Divider()
            groupingChoice(.day)
            groupingChoice(.week)
            groupingChoice(.month)
            Divider()
            groupingChoice(.meetingName)
        }
        .disabled(model.showsFolderList)
    }

    /// Every source the archive holds, with a count each.
    ///
    /// The counts are what this is for. A field answers a question you already
    /// have, and the menu answers the one nobody can type: what is in here.
    private func sourceMenu(_ counts: [MeetingSource: Int]) -> some View {
        // The source in force is always listed, whatever the count says. It
        // drops out of the counts under a filter that holds none of it, and a
        // menu with nothing ticked left no way to see what was narrowing the
        // list.
        let present = MeetingSource.allCases.filter {
            (counts[$0] ?? 0) > 0 || model.sourceFilter == $0
        }
        return Menu("Source") {
            Button("All sources") { model.sourceFilter = nil }
            if !present.isEmpty { Divider() }
            ForEach(present, id: \.self) { source in
                Button {
                    model.sourceFilter = source
                } label: {
                    Label(
                        "\(source.listName)  ·  \(counts[source] ?? 0)",
                        systemImage: model.sourceFilter == source
                            ? "checkmark" : source.symbolName
                    )
                }
            }
        }
    }

    /// A toggle rather than a button, so the menu draws its own checkmark.
    private func groupingChoice(_ grouping: MeetingsGrouping) -> some View {
        Toggle(
            grouping.label,
            isOn: Binding(
                get: { model.grouping == grouping },
                set: { if $0 { model.grouping = grouping } }
            )
        )
    }

    /// What the list is narrowed to, one tag for each thing picked, and the
    /// way back from each. Every kind of filter looks the same and sits in the
    /// same place, so the list reads as narrowed at a glance.
    private var filterTags: some View {
        // One line while they fit, one tag per line when they do not, rather
        // than cutting a name off.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                filterTagList
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 6) { filterTagList }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var filterTagList: some View {
        if let source = model.sourceFilter {
            filterTag(
                source.listName, systemImage: source.symbolName, tint: SourceTint.color(source),
                help: "Show all sources"
            ) { model.sourceFilter = nil }
        }
        if model.filter != .all {
            filterTag(
                model.filter.label, systemImage: Self.symbol(for: model.filter), tint: .accentColor,
                help: "Show all meetings"
            ) { model.filter = .all }
        }
    }

    private func filterTag(
        _ title: String, systemImage: String, tint: Color, help: String, clear: @escaping () -> Void
    ) -> some View {
        Button(action: clear) {
            HStack(spacing: 4) {
                Image(systemName: systemImage).font(.system(size: 9))
                Text(title).lineLimit(1).fixedSize()
                Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).opacity(0.6)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(tint.opacity(0.16)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.25), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private static func symbol(for filter: MeetingsFilter) -> String {
        switch filter {
        case .all: "tray.full"
        case .unnamed: "person.crop.circle.badge.questionmark"
        case .needsAttention: "exclamationmark.triangle"
        case .archived: "archivebox"
        }
    }

    /// The source the typed words name, offered above the list.
    ///
    /// In the flow rather than a popover. A popover over a 272 point sidebar
    /// covers the rows the same words have already found.
    private func sourceOffer(_ source: MeetingSource, _ counts: [MeetingSource: Int]) -> some View {
        Button {
            model.takeSuggestedSource()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: source.symbolName)
                    .font(.system(size: 11))
                    .foregroundStyle(SourceTint.color(source))
                    .frame(width: 15)
                Text(source.listName)
                Spacer(minLength: 4)
                Text("\(counts[source] ?? 0)").foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.14)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .help("Show only \(source.displayName)")
    }

    private func list(_ sections: [MeetingsSection]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if sections.isEmpty { emptyList }
                ForEach(sections) { section in
                    Text(section.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                        .padding(.bottom, 4)
                    ForEach(section.rows) { row in
                        MeetingRowView(model: model, row: row, rowDate: section.rowDate)
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder private var emptyList: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.isLoading {
                Text("Loading…")
                    .opacity(loadingIsSlow ? 1 : 0)
                    .task {
                        try? await Task.sleep(for: .milliseconds(500))
                        loadingIsSlow = true
                    }
            } else if model.rows.isEmpty {
                Text("No meetings yet")
            } else if !model.query.isEmpty {
                Text(model.isReadingTranscripts ? "Searching transcripts…" : "No match")
            } else if let source = model.sourceFilter {
                Text("No \(source.listName) meetings")
            } else if model.filter == .archived {
                Text("Nothing archived")
            } else {
                Text("No meetings")
            }
        }
        .font(.callout)
        .padding(12)
    }

    private func footer(visible: Int) -> some View {
        HStack(spacing: 8) {
            MeetingsFooterText(model: model, visible: visible)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if model.showsFolderList {
                Button {
                    model.pendingNewFolder = NewFolderRequest(filing: [])
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus").font(.caption)
                }
                .buttonStyle(.link)
            } else {
                Button {
                    model.revealArchive()
                } label: {
                    Label("Open folder", systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.link)
                .help("Show the meetings folder in Finder")
            }
        }
        .padding(.horizontal, 10)
        // Level with the player card beside it: both stand the same height
        // above the window's bottom edge, so the line over the footer and the
        // top of the card meet in one line across the window.
        .frame(height: MeetingPlayerBar.cardHeight - 1)
    }
}

/// The line under the list. Its own view because it counts the selection,
/// and the sidebar it sits in should not be rebuilt for a click.
struct MeetingsFooterText: View {
    let model: MeetingsWindowModel
    let visible: Int

    var body: some View {
        Text(footerText(visible: visible))
    }

    private func footerText(visible: Int) -> String {
        if model.showsFolderList {
            let folders = model.visibleFolders
            let filed = folders.reduce(0) { $0 + $1.meetingCount }
            let unfiled = model.rows.count { !$0.isArchived && $0.summary.folderName == nil }
            return "\(folders.count) \(folders.count == 1 ? "folder" : "folders") · "
                + "\(filed) filed · \(unfiled) unfiled"
        }
        if let open = model.openFolderRow {
            return "\(open.name) · \(open.meetingCount) "
                + "\(open.meetingCount == 1 ? "meeting" : "meetings") · "
                + Format.shortDuration(open.totalDuration)
        }
        return meetingFooterText(visible: visible)
    }

    private func meetingFooterText(visible: Int) -> String {
        // Against what the filter holds rather than the whole archive. With
        // anything archived, All never shows every row and the footer read
        // "14 of 15" with nothing typed in the search field.
        let held = model.filteredRows.count
        if model.selection.count > 1 {
            return "\(visible) of \(held) · \(model.selection.count) selected"
        }
        if visible != held {
            return "\(visible) of \(held)"
        }
        return "\(held) \(held == 1 ? "meeting" : "meetings") · "
            + Format.shortDuration(model.totalDuration)
    }
}

/// The pane beside the sidebar: one meeting, several, a folder, or nothing.
///
/// A view of its own rather than a part of the window's body, because it is
/// the part that reads the selection. Inside the window's body, every click
/// rebuilt the sidebar too, which filters and groups every meeting in the
/// archive.
struct MeetingsDetailPane: View {
    let model: MeetingsWindowModel

    var body: some View {
        let showsFolder = model.selection.isEmpty && model.openFolderRow != nil
        if model.selection.count <= 1, !showsFolder, let detail = model.detail {
            MeetingDetailView(model: model, detail: detail)
        } else if model.selection.count > 1 {
            MeetingsSelectionView(model: model)
        } else if showsFolder, let folder = model.openFolderRow {
            FolderDetailView(model: model, row: folder)
        } else if model.selection.count == 1 || model.isLoading {
            // A meeting chosen and about to be read, or a list not here yet.
            // Blank rather than "No Meeting Selected", which would flash for
            // that frame.
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text("No Meeting Selected").font(.title3).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// When a key press in the search field drops the source held there.
///
/// Backspace, and only with nothing typed after the token: with words in the
/// field, backspace edits the words. Matched on the characters the press
/// carries rather than through `onKeyPress(.delete)`, which was measured never
/// to fire for the Delete key here.
public enum SearchFieldKey {
    /// What the Delete key sends. `NSDeleteCharacter`, which is the key labelled
    /// delete on a Mac keyboard rather than forward delete.
    private static let backspace = "\u{7F}"

    public static func dropsHeldSource(
        characters: String, query: String, hasSource: Bool
    ) -> Bool {
        characters == backspace && query.isEmpty && hasSource
    }
}

/// One meeting in the sidebar: what it was, when, and who was in it.
///
/// A meeting row's second line: the date, the meeting's folder and the faces.
///
/// Its own view so the layout can be drawn and measured without a model.
struct MeetingRowDetailLine<Trailing: View>: View {
    let subtitle: String
    let folder: FolderRow?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 5) {
            Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if let folder {
                FolderTagView(row: folder)
            }
            trailing()
        }
    }
}

/// The faces are what make an unnamed voice visible from the list: a meeting
/// still holding one shows the same grey waveform circle the People window uses,
/// so the work is findable without opening anything.
struct MeetingRowView: View {
    let model: MeetingsWindowModel
    let row: MeetingRow
    /// How much of the date the heading above already gives.
    let rowDate: MeetingRowDate

    var body: some View {
        let selected = model.selection.contains(row.id)
        // The title has the whole width of its line. The faces and the folder
        // share the second line with the date, where losing a few characters
        // costs nothing; beside the title they cut it off at a dozen letters.
        return HStack(spacing: 8) {
            kindIcon
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.callout).lineLimit(1)
                MeetingRowDetailLine(subtitle: subtitle, folder: model.folderTag(for: row)) { trailing }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        // Rounder than a flat list's, to sit with the glass search field and
        // capsule tags above it.
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.18) : .clear)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            model.select(
                row.id, extending: flags.contains(.command),
                throughRange: flags.contains(.shift), openingLater: true)
        }
        .contextMenu { menu }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.title), \(row.summary.source.listName), \(subtitle)")
    }

    /// What a right-click offers. It acts on the whole selection when this row
    /// is part of it, and on this row alone otherwise, so the items say how
    /// many meetings they will reach.
    @ViewBuilder private var menu: some View {
        let targets = model.contextTargets(for: row)
        let many = targets.count > 1
        Button("Show in Finder") {
            model.revealTargets(targets)
        }
        Button(many ? "Rebuild \(targets.count) Transcripts" : "Rebuild Transcript") {
            model.rebuildTargets(targets)
        }
        if many {
            let plan = model.mergePlan(for: targets)
            Button("Merge \(plan.canMerge ? plan.combineIDs.count + 1 : targets.count) Meetings") {
                model.merge(targets)
            }
            .disabled(!plan.canMerge)
        }
        Divider()
        Menu("Move to Folder") {
            ForEach(model.folderRows) { folder in
                Button {
                    Task { await model.file(targets, in: folder.name) }
                } label: {
                    // A tick on the folder every one of them is already in, so
                    // the menu says where the selection stands as well as where
                    // it could go.
                    if targets.allSatisfy({ $0.summary.folderName == folder.name }) {
                        Label(folder.name, systemImage: "checkmark")
                    } else {
                        Text(folder.name)
                    }
                }
            }
            if !model.folderRows.isEmpty { Divider() }
            Button("New Folder…") {
                model.pendingNewFolder = NewFolderRequest(filing: targets.map(\.id))
            }
            if targets.contains(where: { $0.summary.folderName != nil }) {
                Button("Remove from Folder") { Task { await model.file(targets, in: nil) } }
            }
        }
        Divider()
        if targets.allSatisfy(\.isArchived) {
            Button("Put Back") {
                model.setArchived(false, targets)
            }
        } else {
            Button("Archive") {
                model.setArchived(true, targets)
            }
        }
        // Offered on every row, including one that says it is recording. That
        // state also belongs to a meeting a crash left behind, and refusing
        // those is how a row becomes permanent. A recording in progress is
        // refused by the runtime, and the alert says which meeting and why.
        Button(
            "Move to Trash…",
            role: .destructive
        ) {
            model.confirmTrash(targets)
        }
    }

    /// The badge every row draws: the application's own mark where this Mac has
    /// the application, and Pipit's glyph otherwise.
    ///
    /// The tinted square is the same either way, so a column of rows reads as
    /// one thing. It is a rounded square deliberately: a person is a circle
    /// everywhere in this app, and a meeting is not a person. A real mark comes
    /// in with its plate keyed off and a little of its saturation taken, so it
    /// sits on the tint rather than fighting it.
    @MainActor private var kindIcon: some View {
        let source = row.summary.source
        let tint = SourceTint.color(source)
        return RoundedRectangle(cornerRadius: 7)
            .fill(tint.opacity(0.18))
            .frame(width: 26, height: 26)
            .overlay {
                if let mark = SourceMark.icon(for: source) {
                    Image(nsImage: mark)
                        .resizable()
                        .interpolation(.high)
                        .saturation(0.85)
                        .frame(width: 19, height: 19)
                } else {
                    Image(systemName: source.symbolName)
                        .font(.system(size: 13))
                        .foregroundStyle(tint)
                }
            }
    }

    /// The source is left to the badge, which already shows it. Spelled out
    /// here as well, it was the part of the line that was always cut off.
    ///
    /// The date gives what the heading above leaves out. Under a month heading
    /// a clock time alone left no way to tell which day a meeting was without
    /// opening it, and under a day heading the full date pushed the duration
    /// off the line.
    private var subtitle: String {
        var parts = [
            Format.listDate(row.startedAt, under: rowDate),
            Format.shortDuration(row.summary.durationSeconds),
        ]
        if row.summary.processingState != .complete {
            parts.append(row.summary.processingState.displayName)
        } else if model.filter == .unnamed, row.unnamedCount > 0 {
            parts.append("\(row.unnamedCount) unnamed")
        }
        return parts.joined(separator: " · ")
    }

    /// Faces when there is something to show, and the state otherwise. A
    /// meeting that failed or is still working has no speakers yet, and a dot
    /// says more there than three empty circles.
    @ViewBuilder private var trailing: some View {
        if row.needsAttention {
            Circle().fill(.red).frame(width: 7, height: 7)
        } else if row.isProcessing {
            Circle().fill(.orange).frame(width: 7, height: 7)
        } else {
            HStack(spacing: -4) {
                ForEach(row.speakers.prefix(3)) { speaker in
                    SpeakerFace(
                        name: speaker.displayName ?? "",
                        identityID: speaker.identityID,
                        side: 15
                    )
                    .overlay(Circle().stroke(.background, lineWidth: 1.5))
                }
            }
        }
    }
}

/// All, Unnamed, Attention and Archived, across the top of the sidebar.
///
/// Small, because at the regular size it cannot shrink below 268 points and
/// the sidebar gives it 252, so the last label was cut off. At the small size it
/// shrinks to 235, which the sidebar's minimum width is set to hold.
/// What several selected meetings can be told to do: a count, the length,
/// and one row of buttons, centred in the pane the way Finder and Mail show a
/// multiple selection, so a full-screen window looks the same as a small one.
struct MeetingsSelectionView: View {
    let model: MeetingsWindowModel

    var body: some View {
        let rows = model.selectedRows
        let plan = model.mergePlan(for: rows)
        VStack(spacing: 16) {
            stack
            VStack(spacing: 4) {
                Text("\(rows.count) meetings").font(.title2.weight(.semibold))
                Text(detailLine).font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("Merge") { model.merge(rows) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!plan.canMerge)
                    .help(plan.canMerge ? "Merge into one meeting" : "These meetings can't be merged")
                Menu("Move to Folder") {
                    ForEach(model.folderRows) { folder in
                        Button(folder.name) { Task { await model.file(rows, in: folder.name) } }
                    }
                    if !model.folderRows.isEmpty { Divider() }
                    Button("New Folder…") {
                        model.pendingNewFolder = NewFolderRequest(filing: rows.map(\.id))
                    }
                    if rows.contains(where: { $0.summary.folderName != nil }) {
                        Button("Remove from Folder") { Task { await model.file(rows, in: nil) } }
                    }
                }
                .fixedSize()
                if rows.allSatisfy(\.isArchived) {
                    Button("Put Back") { model.setArchived(false, rows) }
                } else {
                    Button("Archive") { model.setArchived(true, rows) }
                }
                Button("Move to Trash…", role: .destructive) { model.confirmTrash(rows) }
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Three cards fanned behind each other, the way Finder and Mail draw a
    /// selection of several items.
    private var stack: some View {
        ZStack {
            card.rotationEffect(.degrees(8)).offset(x: 6, y: -6).opacity(0.55)
            card.rotationEffect(.degrees(-5)).offset(x: -4, y: -2).opacity(0.8)
            card.overlay {
                Image(systemName: "waveform").font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: 84, height: 76)
        .accessibilityHidden(true)
    }

    private var card: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(.quaternary))
            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            .frame(width: 54, height: 54)
    }

    /// The length, and the unnamed people when there are any, which is the
    /// work a selection usually still holds.
    private var detailLine: String {
        var parts = [Format.shortDuration(PipitRuntime.totalDuration(of: model.selectedRows))]
        let unnamed = model.selectedRows.reduce(0) { $0 + $1.unnamedCount }
        if unnamed > 0 { parts.append("\(unnamed) unnamed \(unnamed == 1 ? "person" : "people")") }
        return parts.joined(separator: " · ")
    }
}
