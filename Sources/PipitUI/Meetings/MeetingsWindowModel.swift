import AppKit
import Foundation
import Observation
import PipitCore
import PipitServices
import SwiftUI

/// Which part of a meeting the detail pane is showing.
public enum MeetingDetailTab: String, CaseIterable, Identifiable, Sendable {
    case transcript
    case summary

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .transcript: "Transcript"
        case .summary: "Summary"
        }
    }
}

/// Which list the sidebar is showing.
///
/// Two views rather than one, because they answer different questions. The
/// timeline holds every meeting in clock order and says which folder each one
/// is in. The folder list holds folders alone, so a folder you have not met in
/// for a month is in the same place it was last month.
public enum MeetingsListMode: String, CaseIterable, Identifiable, Sendable {
    case timeline
    case folders

    public var id: String { rawValue }

    public var symbol: String {
        switch self {
        case .timeline: "list.bullet"
        case .folders: "folder"
        }
    }

    public var label: String {
        switch self {
        case .timeline: "Timeline"
        case .folders: "Folders"
        }
    }
}

/// The New Folder prompt: a name to type, and what to put in it.
public struct NewFolderRequest: Identifiable, Equatable {
    public var meetingIDs: [String]
    public var name: String = ""

    public var id: String { meetingIDs.joined(separator: ",") }

    public init(filing meetingIDs: [String], name: String = "") {
        self.meetingIDs = meetingIDs
        self.name = name
    }
}

/// The offer to make a rule out of a meeting that was just filed by hand.
public struct RecurringOffer: Identifiable, Equatable {
    public var meetingID: String
    public var folderName: String
    public var proposal: RecurringProposal
    public var ticked: Set<RecurringProposal.Clause.Kind>
    public var facts: MeetingFacts

    public var id: String { meetingID }
}

/// What the last speaker change did, in one line.
///
/// Shown because the change reaches files the user opens in the Finder, and a
/// rename that silently rewrote `transcript.md` gave no sign it had.
public struct MeetingReceipt: Sendable, Equatable {
    public var text: String
    public var meetingID: String
}

/// The meetings window: everything ever recorded on the left, one of them on the
/// right.
///
/// Replaces the post-meeting review panel, which only existed for as long as
/// somebody left it open. A meeting that scrolled out of the menu's recent list
/// could then only be reached through the Finder, where nothing can rename a
/// speaker.
@MainActor
@Observable
public final class MeetingsWindowModel {
    public var rows: [MeetingRow] = []
    public var filter = MeetingsFilter.all
    /// The source the list is held to, or nil for all of them.
    ///
    /// Apart from `filter`, which asks what a meeting needs from you. This asks
    /// where it came from, and folding the two into one control would make
    /// both harder to read.
    public var sourceFilter: MeetingSource?
    public var query = "" {
        didSet {
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                prepareTranscriptSearch()
            }
        }
    }
    /// Meetings the user has clicked. More than one puts the batch panel in the
    /// detail pane, as the People window does.
    public var selection: Set<String> = []
    public var tab = MeetingDetailTab.transcript
    /// Set to put the keys in the sidebar's search field, by Option-Command-F
    /// and when the window opens; the field clears it once it has them.
    public var searchFieldWantsFocus = false
    public var receipt: MeetingReceipt?
    /// Which of the two lists the sidebar is showing.
    public var mode = MeetingsListMode.timeline
    /// The folder the list has been opened into, in the folders view. Nil there
    /// means the folder list itself.
    public var openFolder: String?
    public var folderRows: [FolderRow] = []
    /// The offer to turn a hand-filed meeting into a rule, shown as a sheet.
    public var recurringOffer: RecurringOffer?
    /// Set when a folder cannot be made or renamed, so the reason is said out
    /// loud rather than swallowed.
    public var folderProblem: String?
    /// The New Folder prompt, and the meetings it should file once the folder
    /// exists.
    public var pendingNewFolder: NewFolderRequest?
    /// The folder whose name is being edited in the pane.
    public var pendingFolderRename: String?
    /// The focused meeting's own model, which owns reading and editing its
    /// files. One at a time: a window holding forty transcripts in memory is a
    /// window that stops scrolling.
    public var detail: MeetingReviewModel? {
        // The recording of a meeting that is no longer on screen stops with
        // it, rather than playing on under the next one.
        didSet { if oldValue !== detail { oldValue?.playback.stop() } }
    }
    public var isLoading = true
    /// Every transcript, lowercased, once the background read has finished.
    /// Until then a search matches titles, speakers and notes alone.
    public var searchesTranscripts = false
    /// Whether anyone has searched in this window. The index is every
    /// transcript in the archive held in memory, so it is read on the first
    /// search rather than on every open: most opens never search, and the read
    /// was the largest thing the window allocated.
    private var wantsTranscriptIndex = false
    /// Observed, so a search typed before the index was read shows the
    /// transcript matches once it lands rather than at the next keystroke.
    private var transcripts: [String: String] = [:]
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    /// The meetings the index covers, and how many recordings each entry was
    /// read from, so one recorded since it was built is noticed rather than
    /// silently left out of search.
    ///
    /// The count is there because an entry holds every recording of a
    /// conversation. Combining and separating change which words belong to a
    /// row without changing its identifier, and an entry left alone then
    /// answered for words the meeting no longer holds.
    @ObservationIgnored private var indexed: [String: Int] = [:]
    /// Meetings a rewrite dropped from the index while a batch read was in
    /// flight. The batch holds their words as they were before the rewrite, so
    /// it must not put them back.
    @ObservationIgnored private var droppedWhileReading: Set<String> = []
    @ObservationIgnored private var loadTask: Task<[MeetingRow], Never>?
    /// The click whose meeting is about to be opened. See `select`.
    @ObservationIgnored private var pendingOpen: Task<Void, Never>?
    /// The reread that carries the pane's last saved edits into the list.
    @ObservationIgnored private var savedEditsReachingTheList: Task<Void, Never>?
    /// Counts the changes this window has made to the archive itself, which are
    /// combining, separating, archiving and deleting. A read that started before
    /// one of them holds the archive as it was, and assigning it put the rows
    /// back that the user had just taken out.
    @ObservationIgnored private var archiveChanges = 0
    @ObservationIgnored let runtime: PipitRuntime

    /// Opens Settings, set by whoever owns the windows. The same shape the
    /// settings model already uses to reach the people window.
    @ObservationIgnored public var onOpenSettings: (() -> Void)?

    public init(runtime: PipitRuntime) {
        self.runtime = runtime
    }

    /// Puts the list the runtime last read on screen, when the window has
    /// none yet, and chooses a meeting to open a frame later.
    ///
    /// Called once the window is up, not as it is made. The empty window
    /// appears at once, the list follows on the next frame without reading the
    /// disk, and the meeting after that. Drawing all three in the window's first
    /// frame held the window back by half a second after a launch.
    ///
    /// A window kept from an earlier open already has its list, and only moves
    /// to the meeting it was asked for.
    public func showLastList(opening meetingID: String? = nil) {
        if rows.isEmpty, let last = runtime.lastMeetingRows {
            rows = last
            isLoading = false
        }
        guard !rows.isEmpty else { return }
        if let meetingID {
            let resolved = runtime.repository.logicalMeeting(id: meetingID)?.id ?? meetingID
            select(resolved, extending: false, openingLater: true)
        } else if selection.isEmpty, let first = newestVisibleRow {
            select(first.id, extending: false, openingLater: true)
        }
    }

    public func openSettings() { onOpenSettings?() }

    // MARK: - loading

    /// Reads the archive, keeping whatever is selected selected.
    ///
    /// One read at a time. The window asks for one when it appears and again
    /// whenever it is brought forward, and both arrive together on the first
    /// open, which read every meeting on disk twice.
    public func reload() async {
        if let inFlight = loadTask {
            // The read already running answers this caller too, and whoever
            // started it puts the rows on screen.
            _ = await inFlight.value
            return
        }
        // A pane opened while this read runs was read from disk just now, and
        // reading it again below doubled the work of every open.
        let paneAtStart = detail
        var loaded: [MeetingRow] = []
        while true {
            let changes = archiveChanges
            let task = Task { [runtime] in await runtime.meetingRows() }
            loadTask = task
            loaded = await task.value
            loadTask = nil
            // Read again rather than drawing an archive that has changed under
            // the read. One more read per change the user made, and only while
            // one was already running.
            if changes == archiveChanges { break }
        }
        // Only when something changed, so a reload that finds the archive as
        // the window drew it does not redraw every row.
        if rows != loaded { rows = loaded }
        isLoading = false
        // The meeting the pane is showing stays selected even when this read
        // did not see it. A recording that finished after the read began is not
        // in these rows, and dropping it moved the user off the meeting a
        // notification had just opened.
        let present = Set(loaded.map(\.id))
        // Only a pane that read its meeting. A list kept from an earlier read
        // can name a meeting deleted since, and keeping that selection left
        // the pane on "no longer on disk" with the real meetings unchosen.
        let paneHolds = detail.flatMap { $0.errorMessage == nil ? $0.meetingID : nil }
        selection = selection.filter { present.contains($0) || $0 == paneHolds }
        if selection.isEmpty, let first = newestVisibleRow {
            select(first.id, extending: false)
        } else if selection.count == 1, let focused = selection.first,
            detail?.meetingID != focused
        {
            // One at a time, and only what the pane is showing. A set has no
            // order, so taking the first of several selected rows opened a pane
            // on whichever one it happened to hand back, behind the panel that
            // covers a multiple selection.
            openDetail(focused)
        } else if let detail, detail === paneAtStart {
            // The pane survives the window being closed and opened again, and
            // the meeting it holds can have finished processing in between.
            await detail.reloadAll()
        }
        if wantsTranscriptIndex { startIndexing() }
        await reloadFolders()
    }

    /// Whether a search is waiting on the transcripts being read.
    public var isReadingTranscripts: Bool { wantsTranscriptIndex && !searchesTranscripts }

    /// Starts reading every transcript for search, once per window.
    public func prepareTranscriptSearch() {
        guard !wantsTranscriptIndex else { return }
        wantsTranscriptIndex = true
        startIndexing()
    }

    /// Reads the transcripts the index does not hold, in the background, and
    /// turns on full-text search when they land.
    ///
    /// Run again whenever the archive holds a meeting the index does not, so a
    /// recording made while the window is open is searchable by its words too,
    /// and whenever a conversation gained or lost a recording. Only the
    /// meetings it does not already cover, because a rename drops one entry and
    /// re-reading the archive for it costs a file read per meeting on disk.
    private func startIndexing() {
        // Before the list is read there is nothing to index, and saying the
        // transcripts are searched would be wrong. The read starts it again.
        guard !isLoading else { return }
        let counts = Dictionary(
            rows.map { ($0.id, $0.summary.recordingCount) }, uniquingKeysWith: { first, _ in first }
        )
        // An entry whose meeting has left the archive goes with it. Nothing
        // draws a row for that meeting any more, and a window left open for
        // weeks would otherwise still hold the words of every meeting deleted
        // under it.
        transcripts = transcripts.filter { counts[$0.key] != nil }
        indexed = indexed.filter { counts[$0.key] != nil }
        let missing = Set(counts.filter { indexed[$0.key] != $0.value }.keys)
        guard !missing.isEmpty else {
            searchesTranscripts = true
            return
        }
        indexTask?.cancel()
        droppedWhileReading = []
        indexTask = Task { [weak self] in
            guard let self else { return }
            let read = await runtime.transcriptSearchIndex(for: missing)
            guard !Task.isCancelled else { return }
            let stale = droppedWhileReading
            droppedWhileReading = []
            let admissible = MeetingsDirectoryFilter.admissible(
                read: read, droppedWhileReading: stale
            )
            transcripts.merge(admissible) { _, new in new }
            // Only the meetings that had words. A recording still being
            // transcribed has no `transcript.md` yet, and counting it as read
            // meant its words were never picked up once it had them.
            for (id, count) in counts where admissible[id] != nil { indexed[id] = count }
            searchesTranscripts = true
        }
    }

    /// Forgets the words held for one meeting, because a change now running
    /// will rewrite its `transcript.md`.
    ///
    /// One meeting rather than the whole index. Dropping everything meant a
    /// full archive read per click, and the read started before the rewrite it
    /// was waiting for had landed, so it put the same old words back.
    private func dropFromIndex(_ meetingID: String) {
        let conversation = conversationID(of: meetingID)
        transcripts.removeValue(forKey: conversation)
        indexed.removeValue(forKey: conversation)
        droppedWhileReading.insert(conversation)
    }

    /// The identifier the index answers under.
    ///
    /// An entry holds every recording of a conversation under the
    /// conversation's own identifier, while the pane opened on the half a
    /// notification named is keyed on that half. Dropping under the pane's
    /// identifier removed nothing, so a batch read in flight put the
    /// pre-rewrite words back and search answered from them for the life of
    /// the window.
    ///
    /// Answered from what is already in memory. Resolving it through the
    /// archive is a directory walk, and naming one person on thirty corrected
    /// lines would do thirty of them.
    private func conversationID(of meetingID: String) -> String {
        if rows.contains(where: { $0.id == meetingID }) { return meetingID }
        if detail?.meetingID == meetingID, let primary = detail?.recordings.first?.id {
            return primary
        }
        return meetingID
    }

    /// Whether the index holds this meeting's words. For tests, which cannot
    /// otherwise tell a read that was skipped from one that found nothing.
    public func indexHolds(_ meetingID: String) -> Bool {
        transcripts[meetingID] != nil
    }

    /// Reads one meeting's words again, once the rewrite has landed.
    ///
    /// Merged rather than assigned by the identifier that was asked for. The
    /// read answers under the conversation's identifier, and a correction made
    /// on the second half of a dropped call names the second half.
    private func refreshIndexEntry(_ meetingID: String) async {
        // Nothing to keep current before the first search builds the index.
        guard wantsTranscriptIndex else { return }
        let read = await runtime.transcriptSearchIndex(for: [meetingID])
        transcripts.merge(read) { _, new in new }
        for id in read.keys {
            // An identifier with no row of its own is left out rather than
            // recorded as covered, so the next read of the archive picks it up.
            indexed[id] = rows.first { $0.id == id }?.summary.recordingCount
        }
    }

    /// The window was closed. Saves what was typed and lets go of the search
    /// index, which holds every transcript in the archive. What is on screen
    /// stays, so the window can be shown again as it was.
    public func end() {
        indexTask?.cancel()
        indexTask = nil
        detail?.saveEdits()
        query = ""
        transcripts = [:]
        indexed = [:]
        droppedWhileReading = []
        searchesTranscripts = false
        wantsTranscriptIndex = false
    }

    // MARK: - the list

    public var sections: [MeetingsSection] {
        MeetingsDirectoryFilter.sections(
            listedRows, filter: filter, source: sourceFilter, query: query,
            transcripts: transcripts, grouping: grouping
        )
    }

    /// The meeting a window opens on: the newest one listed. Not the first
    /// row, which under meeting-name grouping heads a repeating series while
    /// a newer one-off waits under Other meetings at the end.
    var newestVisibleRow: MeetingRow? {
        sections.lazy.flatMap(\.rows).max { $0.startedAt < $1.startedAt }
    }

    /// The headings the list is grouped under. Saved with the settings, so
    /// the sidebar menu and General settings change the same choice.
    public var grouping: MeetingsGrouping {
        get { runtime.settings.meetingsGrouping }
        set {
            guard newValue != runtime.settings.meetingsGrouping else { return }
            var settings = runtime.settings
            settings.meetingsGrouping = newValue
            runtime.update(settings: settings)
        }
    }

    /// How many meetings each source holds, for the source menu.
    ///
    /// Under the filter above it and before the query and the source itself.
    /// Counting what is on screen would make every number read 1. Counted over
    /// the list being shown, so inside a folder these are the folder's.
    public var sourceCounts: [MeetingSource: Int] {
        MeetingsDirectoryFilter.sourceCounts(listedRows.filter(filter.admits))
    }

    /// The source the typed words name, offered above the list.
    public var suggestedSource: MeetingSource? {
        MeetingsDirectoryFilter.offeredSource(
            for: query, held: sourceFilter, counts: sourceCounts,
            listingFolders: showsFolderList
        )
    }

    /// Takes the offer. The words that named the source go with it: they were
    /// how the filter was asked for, not something to search the archive for.
    public func takeSuggestedSource() {
        guard let suggested = suggestedSource else { return }
        sourceFilter = suggested
        query = ""
    }

    /// The meetings the list is drawing from: every one of them on the
    /// timeline, and one folder's worth inside a folder.
    public var listedRows: [MeetingRow] {
        guard mode == .folders, let openFolder else { return rows }
        return rows.filter { $0.summary.folderName == openFolder }
    }

    /// The folder list, once the query has narrowed it. Searching inside a
    /// folder searches its meetings; searching the folder list searches names.
    public var visibleFolders: [FolderRow] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return folderRows }
        return folderRows.filter {
            $0.name.lowercased().contains(needle) || $0.folder.about.lowercased().contains(needle)
        }
    }

    /// Whether the sidebar is showing the folder list itself.
    public var showsFolderList: Bool { mode == .folders && openFolder == nil }

    public var openFolderRow: FolderRow? {
        folderRows.first { $0.name == openFolder }
    }

    /// The folder a meeting row should draw a tag for. Nothing inside a folder,
    /// where every row would draw the same one.
    public func folderTag(for row: MeetingRow) -> FolderRow? {
        guard mode == .timeline, let name = row.summary.folderName else { return nil }
        return folderRows.first { $0.name == name }
    }

    public var selectedRows: [MeetingRow] {
        rows.filter { selection.contains($0.id) }
    }

    /// The rows this filter holds, before the search query narrows them. What
    /// the footer counts against, because with anything archived the archive's
    /// own total is a number no list on screen adds up to.
    public var filteredRows: [MeetingRow] {
        listedRows.filter {
            filter.admits($0) && MeetingsDirectoryFilter.admits($0, source: sourceFilter)
        }
    }

    /// The total of the meetings this filter holds, for the footer.
    public var totalDuration: Double { PipitRuntime.totalDuration(of: filteredRows) }

    /// The row a Shift-click measures its range from: the last one clicked
    /// without Shift.
    private var selectionAnchor: String?

    /// Puts the keys in the sidebar's search field, showing the sidebar if it
    /// is hidden.
    public func focusSearchField() {
        searchFieldWantsFocus = true
    }

    /// `extending` toggles one row (Command-click). `throughRange` selects
    /// every visible row from the anchor to this one (Shift-click), and adds
    /// that range to the selection when `extending` is also set
    /// (Command-Shift-click).
    ///
    /// `openingLater` is for a click. The row is marked straight away and the
    /// meeting is read and drawn a moment after, so the click shows on the next
    /// frame instead of after the transcript has been decoded and laid out.
    /// Measured on a three-hour meeting, that was most of a second with nothing
    /// on screen changing.
    public func select(
        _ id: String, extending: Bool, throughRange: Bool = false, openingLater: Bool = false
    ) {
        // Only a Shift-click needs the order on screen, and working it out
        // groups every meeting in the archive.
        let visible = throughRange ? sections.flatMap(\.rows).map(\.id) : []
        if throughRange, let anchor = selectionAnchor,
            let from = visible.firstIndex(of: anchor), let to = visible.firstIndex(of: id)
        {
            let range = Set(visible[min(from, to)...max(from, to)])
            selection = extending ? selection.union(range) : range
        } else if extending {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            selectionAnchor = id
        } else {
            selection = [id]
            selectionAnchor = id
        }
        // The detail model writes what was typed into it before the pane shows
        // another meeting. Without this, moving the selection while a title was
        // half-edited threw the edit away.
        pendingOpen?.cancel()
        if selection.count == 1, let focused = selection.first {
            if openingLater { openDetailSoon(focused) } else { openDetail(focused) }
        } else {
            detail?.saveEdits()
            detail = nil
        }
    }

    /// Opens one meeting, whether or not it is in the list the filter is
    /// showing. A notification about a meeting that has just finished has to
    /// land on it even while the sidebar is filtered to Unnamed.
    public func show(meetingID: String) {
        let resolved = runtime.repository.logicalMeeting(id: meetingID)?.id ?? meetingID
        pendingOpen?.cancel()
        selection = [resolved]
        selectionAnchor = resolved
        openDetail(resolved)
    }

    /// Opens the meeting once the frame that shows the click has been drawn.
    /// A newer click that lands first cancels it.
    private func openDetailSoon(_ id: String) {
        pendingOpen = Task { [weak self] in
            // A sleep rather than a yield: the main actor's queue can run again
            // inside the same pass of the run loop, before the frame is drawn.
            try? await Task.sleep(for: .milliseconds(1))
            guard !Task.isCancelled, let self, selection == [id] else { return }
            openDetail(id)
        }
    }

    private func openDetail(_ id: String) {
        guard detail?.meetingID != id else { return }
        detail?.saveEdits()
        receipt = nil
        tab = .transcript
        let opened = MeetingReviewModel(runtime: runtime, meetingID: id)
        // A title or a note written from the pane changes what the list shows.
        // The write happens a moment after typing stops, so the row is read
        // again when it lands rather than when the pane is left.
        opened.onEditsSaved = { [weak self, weak opened] in
            guard let self else { return }
            savedEditsReachingTheList = Task {
                // After the folder rename a saved title starts, never across
                // it. A read that crossed the rename found the meeting in the
                // folder it was moving out of and returned nothing, so the row
                // kept the old title until the archive was read again.
                await opened?.settleSavedTitle()
                await self.refreshRow(id)
            }
        }
        detail = opened
        // The files were read as the model was made, so only the parts that
        // need the identity store are left.
        Task { [weak self] in await self?.detail?.reloadSpeakers() }
    }

    /// Returns once the pane's last saved edits are in the list.
    public func settleSavedEdits() async {
        await savedEditsReachingTheList?.value
    }

    /// Reads one meeting again, after processing moved on or somebody changed a
    /// speaker.
    ///
    /// The runtime reports at a stage boundary and after every speaker change,
    /// so a rename arrives here too. The row is read again with it, because a
    /// rename rewrites the speaker map the list draws its faces from and the
    /// stage it is in has not changed.
    ///
    /// Whether or not the pane is showing that meeting. The report names
    /// whichever meeting the change happened to, and a recording finishing while
    /// the user reads an older one is the ordinary case. Gating this on the pane
    /// left every other row in the list showing the stage its meeting was in
    /// when the window opened. One row rather than the archive, because a
    /// correction on a line reports the same way and there can be one per click.
    public func refresh(meetingID: String) async {
        await reread(meetingID)
    }

    /// Links the meeting the pane is showing to the earlier one it continues,
    /// then reads the archive again.
    ///
    /// The listing hides a folded continuation, so this takes a row out of the
    /// list rather than changing one, which is more than reading one row back
    /// can do. The selection moves to the conversation, because the identifier
    /// the pane was opened on is the half that has just been folded in.
    ///
    /// Moved before the archive read, in the same turn as the combine. The
    /// merge is already on disk when `combineWithEarlier` returns, so the
    /// folded identifier resolves to the conversation immediately. Moving it
    /// after the read left the selection dangling on the folded row for as
    /// long as the pane took to reload, which the archive read waits on.
    public func combineWithEarlier() {
        guard let detail else { return }
        let meetingID = detail.meetingID
        detail.combineWithEarlier()
        archiveChanges += 1
        show(meetingID: meetingID)
        Task { [weak self] in await self?.reload() }
    }

    /// How a right-click on these rows would merge them.
    public func mergePlan(for rows: [MeetingRow]) -> MeetingMergePlan {
        MeetingMergePlan(
            rows.map {
                .init(id: $0.id, startedAt: $0.startedAt, state: $0.summary.processingState)
            })
    }

    /// Combines the meetings into the earliest of them, then reads the archive
    /// again, the way `combineWithEarlier` does for one suggested pair.
    ///
    /// A row that is already a merged conversation goes in whole: `combine`
    /// hands its recordings to the primary. The selection moves to the primary,
    /// because every other row has just left the list.
    public func merge(_ rows: [MeetingRow]) {
        let plan = mergePlan(for: rows)
        guard let primaryID = plan.primaryID else { return }
        detail?.saveEdits()
        var linked = false
        for id in plan.combineIDs
        where runtime.combine(
            meetingID: id, into: primaryID, reason: "merged by the user", rewritingSummary: false)
        {
            linked = true
        }
        guard linked else {
            receipt = MeetingReceipt(
                text: "These meetings could not be merged.", meetingID: primaryID)
            return
        }
        runtime.refreshConversationSummary(meetingID: primaryID)
        archiveChanges += 1
        detail = nil
        show(meetingID: primaryID)
        Task { [weak self] in await self?.reload() }
    }

    /// Undoes that link, then reads the archive again. The recording that comes
    /// back is a row of its own, and nothing short of a read knows it is there.
    public func separate(_ recordingID: String) {
        detail?.detach(recordingID)
        archiveChanges += 1
        Task { [weak self] in await self?.reload() }
    }

    /// Reads one meeting's files again: the pane if it is showing that meeting,
    /// then the row and the words search holds for it.
    private func reread(_ meetingID: String) async {
        if detail?.meetingID == meetingID { await detail?.reloadAll() }
        await refreshRow(meetingID)
        await refreshIndexEntry(meetingID)
    }

    /// Reads one row again, taking the clusters from the pane that is open on
    /// it. The transcript is the largest file in the folder and the pane has
    /// just read it.
    ///
    /// Placed by the identifier the row came back with rather than the one that
    /// was asked for. A recording folded into another answers under the
    /// conversation's identifier, and keying the replacement on the identifier
    /// of the half that changed put a second row for the same conversation in
    /// the list.
    private func refreshRow(_ meetingID: String) async {
        let clusters = detail?.meetingID == meetingID ? detail?.transcript?.speakers : nil
        guard let row = await runtime.meetingRow(id: meetingID, clusters: clusters) else { return }
        if let index = rows.firstIndex(where: { $0.id == row.id }) {
            rows[index] = row
        } else {
            rows.append(row)
        }
    }

    // MARK: - speakers

    /// Names a whole cluster and says what it changed.
    public func assignCluster(_ row: MeetingSpeakerRow, to entry: SpeakerDirectoryEntry) {
        applyClusterChange(
            clusterIDs: row.allClusterIDs, recordingID: row.recordingID,
            name: entry.identity.resolvedName
        ) {
            self.detail?.assignCluster(row.allClusterIDs, in: row.recordingID, to: entry)
        }
    }

    public func assignCluster(_ row: MeetingSpeakerRow, toNewPerson name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        applyClusterChange(
            clusterIDs: row.allClusterIDs, recordingID: row.recordingID, name: trimmed
        ) {
            self.detail?.assignCluster(row.allClusterIDs, in: row.recordingID, toNewPerson: trimmed)
        }
    }

    public func clearCluster(_ row: MeetingSpeakerRow) {
        applyClusterChange(
            clusterIDs: row.allClusterIDs, recordingID: row.recordingID, name: nil
        ) {
            self.detail?.clearCluster(row.allClusterIDs, in: row.recordingID)
        }
    }

    /// Counts the lines before the change, applies it, and records what
    /// happened. Counted first because the assignment re-resolves the names the
    /// count is taken from.
    private func applyClusterChange(
        clusterIDs: [String], recordingID: String, name: String?, _ apply: () -> Void
    ) {
        guard let detail else { return }
        let meetingID = detail.meetingID
        // The lines of the recording this writes the speaker map of. A cluster
        // identifier names a speaker inside one recording, and both halves of a
        // rejoined call number their speakers from zero, so the same identifier
        // in the other half is somebody else and this change does not reach it.
        //
        // A line whose speaker a person set is left out. A correction on the
        // line beats the cluster's entry, so that line reads the same after
        // this as before it, and counting it made the receipt claim a line
        // nothing had changed.
        let keys = Set(clusterIDs)
        let lines = detail.combinedLines.count {
            $0.recordingID == recordingID && keys.contains($0.utterance.speakerKey)
                && !$0.isCorrected
        }
        apply()
        let what = name.map { "Named \($0)" } ?? "Cleared the name"
        receipt = MeetingReceipt(
            text: "\(what) on \(lines) \(lines == 1 ? "line" : "lines"). "
                + "transcript.md and the speaker map are rewritten.",
            meetingID: meetingID
        )
        dropFromIndex(meetingID)
    }

    /// Takes a proposed name, exactly as if the name had been chosen from the
    /// speaker chip's own menu.
    ///
    /// Routed through the same path deliberately. The assignment lands with a
    /// human origin, voice learning treats it as a correction like any other,
    /// and undoing it is the chip menu the user already knows. Nothing records
    /// that a model went first, because after this it is the user's answer.
    public func acceptSuggestion(_ row: MeetingSuggestionRow) {
        let name = row.suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let detail else { return }
        // An existing person where the name is already one, so accepting does
        // not create a second Bryn beside the one in the directory.
        let known = detail.knownPeople.first { $0.identity.resolvedName == name }
        applyClusterChange(
            clusterIDs: [row.clusterID], recordingID: row.recordingID, name: name
        ) {
            if let known {
                detail.assignCluster([row.clusterID], in: row.recordingID, to: known)
            } else {
                detail.assignCluster([row.clusterID], in: row.recordingID, toNewPerson: name)
            }
        }
        // The write is asynchronous, and leaving the pill up until it lands
        // showed a speaker being offered a name they already have.
        detail.speakerSuggestions.removeAll { $0.id == row.id }
    }

    public func dismissSuggestion(_ row: MeetingSuggestionRow) {
        detail?.runtime.dismissSpeakerSuggestion(
            clusterID: row.clusterID, recordingID: row.recordingID
        )
        detail?.speakerSuggestions.removeAll { $0.id == row.id }
    }

    public func dismissAllSuggestions() {
        guard let detail else { return }
        detail.runtime.dismissAllSpeakerSuggestions(inMeeting: detail.meetingID)
        detail.speakerSuggestions = []
    }

    /// Records a correction made on the words themselves.
    public func noteLineCorrection(_ name: String, lines: Int) {
        guard let meetingID = detail?.meetingID else { return }
        receipt = MeetingReceipt(
            text: "Gave \(lines) \(lines == 1 ? "line" : "lines") to \(name). "
                + "transcript.md and the speaker map are rewritten.",
            meetingID: meetingID
        )
        dropFromIndex(meetingID)
    }

    public func dismissReceipt() { receipt = nil }

    // MARK: - archiving and trashing

    /// A move to the Trash, held until the person who asked for it confirms.
    ///
    /// Carries the meetings it will move rather than reading the selection back
    /// when the button is pressed. The alert clears its own state as it
    /// dismisses, and a handler that reads it there finds nothing to do.
    public struct MeetingsTrash: Identifiable, Equatable {
        public let id = UUID()
        public var targets: [String]
        public var names: [String]
        /// The folder of each meeting, from the meetings root down, so the
        /// confirmation names what leaves the archive.
        public var folders: [String]
        /// How many folders go. A call that dropped and was rejoined is one row
        /// over two of them, and naming one while moving both understated what
        /// the button does.
        public var folderCount: Int

        public var title: String {
            targets.count == 1
                ? "Move \(names.first ?? "this meeting") to the Trash?"
                : "Move \(targets.count) meetings to the Trash?"
        }

        public var message: String {
            if folderCount == 1 { return "Moves the meeting's folder and its audio to the Trash." }
            if targets.count == 1 { return "Moves the meeting's \(folderCount) folders and their audio to the Trash." }
            return "Moves \(folderCount) meeting folders and their audio to the Trash."
        }
    }

    public var pendingTrash: MeetingsTrash?

    /// What a right-click acts on. The whole selection when the row is part of
    /// it, and that row alone otherwise. Right-clicking a row outside the
    /// selection acting on some other row is the way this goes wrong.
    public func contextTargets(for row: MeetingRow) -> [MeetingRow] {
        selection.contains(row.id) ? selectedRows : [row]
    }

    public func confirmTrash(_ rows: [MeetingRow]) {
        guard !rows.isEmpty else { return }
        pendingTrash = MeetingsTrash(
            targets: rows.map(\.id),
            names: rows.map(\.title),
            folders: rows.map { Self.archivePath(of: $0.summary.directory) },
            folderCount: rows.reduce(0) { $0 + $1.summary.recordingCount }
        )
    }

    /// The folder from the meetings root down. The absolute path is long enough
    /// to push an alert wide, and the part a person recognises is the end.
    static func archivePath(of directory: URL) -> String {
        directory.pathComponents.suffix(3).joined(separator: "/")
    }

    /// What the move could not do. The window says it in an alert, because the
    /// row simply coming back says nothing at all.
    public var trashProblem: String?

    /// Runs a confirmed move. Takes it as an argument rather than reading
    /// `pendingTrash`, which the alert's dismissal has already cleared.
    public func performTrash(_ trash: MeetingsTrash) async {
        pendingTrash = nil
        // Counted before the first await. A read of the archive that finishes
        // inside the move below holds meetings this is taking out, and
        // assigning it put them back and opened the pane on one of them.
        archiveChanges += 1
        // The pane is holding a read of files that are about to go. What was
        // typed into it is written first anyway, because the move can be
        // refused and the meeting is then still there to hold it.
        if let focused = detail?.meetingID, trash.targets.contains(focused) {
            detail?.saveEdits()
            detail = nil
        }
        for id in trash.targets { dropFromIndex(id) }
        let outcomes = await runtime.trashMeetings(trash.targets)
        var recording: String?
        var failed: [String] = []
        var gone: Set<String> = []
        var noTrash: [String] = []
        for (index, id) in trash.targets.enumerated() {
            let name = trash.names.indices.contains(index) ? trash.names[index] : id
            switch outcomes[id] ?? .notFound {
            // Out of the archive either way. A meeting nothing can find was
            // already gone before this row was drawn.
            case .trashed, .notFound: gone.insert(id)
            case .refusedWhileRecording: recording = name
            case .folderNotMoved: failed.append(name)
            case .volumeHasNoTrash: noTrash.append(name)
            }
        }
        // Only what actually went. A meeting that was refused keeps its row and
        // its place in the selection, and reload opens the pane on it again.
        rows.removeAll { gone.contains($0.id) }
        selection.subtract(gone)
        trashProblem = Self.problemText(recording: recording, failed: failed, noTrash: noTrash)
        await reload()
    }

    /// What is still in the archive, and why. Nil when everything went.
    ///
    /// Each cause gets its own sentence. A folder that would not move,
    /// reported as a recording in progress, sent the reader looking for a call
    /// that had already ended. `recording` is one meeting at most, because one
    /// is all this Mac records at a time.
    public nonisolated static func problemText(
        recording: String?, failed: [String], noTrash: [String] = []
    ) -> String? {
        var sentences: [String] = []
        if let recording {
            sentences.append(
                "\(recording) is being recorded, and is kept until the recording stops."
            )
        }
        if failed.count == 1 {
            sentences.append("\(failed[0]) has a folder this Mac would not move to the Trash.")
        } else if failed.count > 1 {
            sentences.append(
                "\(failed.count) meetings have folders this Mac would not move to the Trash."
            )
        }
        if !noTrash.isEmpty {
            // The meetings folder can be anywhere the user pointed it, and a
            // network share and an exFAT disk have no Trash at all. Without
            // this the alert read as a fault on one meeting and the same thing
            // happened to every one of them.
            sentences.append(
                "The meetings folder is on a volume with no Trash, so nothing was moved. "
                    + "The Finder can delete these folders."
            )
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    /// Takes meetings out of the list, or puts them back. Nothing on disk
    /// moves.
    public func setArchived(_ archived: Bool, _ rows: [MeetingRow]) {
        guard !rows.isEmpty else { return }
        let ids = rows.map(\.id)
        runtime.setArchived(archived, meetingIDs: ids)
        archiveChanges += 1
        // The rows leave whichever list is on screen, so the pane must not stay
        // open on one of them. What was typed into it is written first. The
        // files stay where they are, so a title half-typed when the row was
        // archived still belongs to a meeting.
        if let focused = detail?.meetingID, ids.contains(focused) {
            detail?.saveEdits()
            detail = nil
        }
        selection.subtract(ids)
        Task { [weak self] in await self?.reload() }
    }

    // MARK: - actions on the selection

    public func revealSelection() { revealTargets(selectedRows) }

    public func revealTargets(_ rows: [MeetingRow]) {
        for row in rows { runtime.revealInFinder(meetingID: row.id) }
    }

    public func revealArchive() { runtime.revealArchive() }

    // MARK: - folders

    /// Reads the folder list again. Cheap enough to run beside every archive
    /// read, and it has to: filing a meeting changes a count on a folder row.
    public func reloadFolders() async {
        folderRows = await runtime.folderRows()
    }

    public func show(_ mode: MeetingsListMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        openFolder = nil
        // The query means something different in each list, and carrying one
        // across left the folder list looking empty for no stated reason. The
        // source goes with it: a folder list has no source to narrow, so the
        // token sat in the field holding nothing back.
        query = ""
        sourceFilter = nil
    }

    public func open(folder: String) {
        openFolder = folder
        query = ""
        // Nothing selected, so the pane shows the folder itself: what it holds,
        // what it files on its own, and what has been suggested for it. A
        // meeting in the list is one click from there.
        selection = []
        detail?.saveEdits()
        detail = nil
    }

    public func closeFolder() {
        openFolder = nil
        query = ""
        sourceFilter = nil
    }

    /// Files meetings, from the row menu or the batch panel.
    public func file(_ rows: [MeetingRow], in folder: String?) async {
        guard !rows.isEmpty else { return }
        let failures = await runtime.file(meetingIDs: rows.map(\.id), in: folder)
        if let first = failures.values.first {
            folderProblem =
                (first as? MeetingFolderError)?.message
                ?? "The meeting could not be moved."
        }
        archiveChanges += 1
        // A receipt for a move that was refused told the user their meeting is
        // somewhere it is not. The problem line above says what happened.
        if failures.isEmpty {
            receipt = MeetingReceipt(
                text: folder.map { "Moved to \($0)" } ?? "Taken out of its folder",
                meetingID: rows[0].id
            )
        }
        // One meeting filed by hand is the moment to ask whether the rest of
        // its series should follow. A batch is not: the user has already said
        // what they meant about all of them.
        Task { await reload() }
        if let folder, rows.count == 1, failures.isEmpty {
            await offerRuleAfterFiling(rows[0].id, folder: folder)
        }
    }

    /// Makes the folder the prompt asked for and files what it was opened with.
    public func commitNewFolder() async {
        guard let request = pendingNewFolder else { return }
        pendingNewFolder = nil
        let targets = rows.filter { request.meetingIDs.contains($0.id) }
        await createFolder(named: request.name, filing: targets)
    }

    public func createFolder(named name: String, filing rows: [MeetingRow] = []) async {
        do {
            let folder = try runtime.createFolder(name: name)
            if !rows.isEmpty { await file(rows, in: folder.name) } else { Task { await reload() } }
        } catch let error as MeetingFolderError {
            folderProblem = error.message
        } catch {
            folderProblem = "The folder could not be made."
        }
    }

    public func renameFolder(_ name: String, to newName: String) async {
        do {
            let renamed = try await runtime.renameFolder(name, to: newName)
            if openFolder == name { openFolder = renamed.name }
            Task { await reload() }
        } catch let error as MeetingFolderError {
            folderProblem = error.message
        } catch {
            folderProblem = "The folder could not be renamed."
        }
    }

    public func deleteFolder(_ name: String) async {
        let failures = await runtime.deleteFolder(name)
        if let refusal = failures[name] as? MeetingFolderError,
            case .folderNotEmpty(_, let remaining) = refusal
        {
            folderProblem =
                "\(remaining.count) \(remaining.count == 1 ? "item" : "items") in the folder "
                + "\(remaining.count == 1 ? "is not a meeting" : "are not meetings") "
                + "Pipit can move, so the folder was left in place."
        } else if failures[name] != nil {
            folderProblem = "Pipit could not remove the folder."
        } else if !failures.isEmpty {
            folderProblem =
                "\(failures.count) \(failures.count == 1 ? "meeting" : "meetings") could not be "
                + "moved out, so the folder is still there."
        }
        // Back on the folder list, where a held source narrows nothing.
        if openFolder == name { closeFolder() }
        archiveChanges += 1
        Task { await reload() }
    }

    public func setFilesAutomatically(_ files: Bool, on name: String) {
        guard var folder = runtime.folderStore.folder(named: name) else { return }
        folder.filesAutomatically = files
        try? runtime.updateFolder(folder)
        Task { await reloadFolders() }
    }

    public func setAbout(_ about: String, on name: String) {
        guard var folder = runtime.folderStore.folder(named: name) else { return }
        guard folder.about != about else { return }
        folder.about = about
        try? runtime.updateFolder(folder)
        Task { await reloadFolders() }
    }

    // MARK: - the offer

    /// The folder a meeting was offered, from the row the last archive read
    /// built. A folder renamed or deleted since then is checked here, because
    /// an offer to file into somewhere that is gone is worse than no offer.
    public func folderSuggestion(for meetingID: String) -> FolderSuggestion? {
        guard let suggestion = rows.first(where: { $0.id == meetingID })?.folderSuggestion
        else { return nil }
        guard folderRows.contains(where: { $0.name == suggestion.folderName }) else { return nil }
        return suggestion
    }

    /// Takes the offered folder, and puts the recurring question on screen when
    /// there is a series behind the meeting.
    public func acceptFolderSuggestion(for meetingID: String) async {
        guard let suggestion = folderSuggestion(for: meetingID) else { return }
        let proposal: RecurringProposal?
        do {
            proposal = try await runtime.acceptFolderSuggestion(for: meetingID)
        } catch let error as MeetingFolderError {
            folderProblem = error.message
            Task { await reload() }
            return
        } catch {
            folderProblem = "The meeting could not be moved."
            Task { await reload() }
            return
        }
        archiveChanges += 1
        receipt = MeetingReceipt(
            text: "Moved to \(suggestion.folderName)", meetingID: meetingID
        )
        offerRule(proposal, for: meetingID, folder: suggestion.folderName)
        Task { await reload() }
    }

    public func dismissFolderSuggestion(for meetingID: String) {
        runtime.dismissFolderSuggestion(for: meetingID)
        Task { await refreshRow(meetingID) }
    }

    /// Offers to make a rule after a meeting was filed by hand.
    public func offerRuleAfterFiling(_ meetingID: String, folder: String) async {
        offerRule(await runtime.recurringProposal(for: meetingID), for: meetingID, folder: folder)
    }

    private func offerRule(_ proposal: RecurringProposal?, for meetingID: String, folder: String) {
        guard let proposal else { return }
        guard let found = runtime.repository.findMeeting(id: meetingID) else { return }
        recurringOffer = RecurringOffer(
            meetingID: meetingID, folderName: folder, proposal: proposal,
            ticked: proposal.defaultTicks, facts: MeetingFacts(metadata: found.metadata)
        )
    }

    public func toggleOfferClause(_ kind: RecurringProposal.Clause.Kind) {
        guard var offer = recurringOffer else { return }
        if offer.ticked.contains(kind) { offer.ticked.remove(kind) } else { offer.ticked.insert(kind) }
        recurringOffer = offer
    }

    /// How many meetings on disk the ticked clauses would catch.
    public func offerMatchCount() async -> Int {
        guard let offer = recurringOffer else { return 0 }
        return await runtime.meetingsMatching(offer.proposal.rule(ticking: offer.ticked, from: offer.facts))
    }

    public func saveOfferedRule() {
        guard let offer = recurringOffer else { return }
        let rule = offer.proposal.rule(ticking: offer.ticked, from: offer.facts)
        guard !rule.isEmpty else {
            folderProblem = "Tick at least one line, or the rule would take every new meeting."
            return
        }
        do {
            try runtime.saveRule(rule, on: offer.folderName)
            receipt = MeetingReceipt(
                text: "Matching meetings will move to \(offer.folderName) on their own",
                meetingID: offer.meetingID
            )
        } catch let error as MeetingFolderError {
            folderProblem = error.message
        } catch {
            folderProblem = "The rule could not be saved."
        }
        recurringOffer = nil
        Task { await reloadFolders() }
    }

    public func rebuildSelection() { rebuildTargets(selectedRows) }

    public func rebuildTargets(_ rows: [MeetingRow]) {
        for row in rows { rebuild(row.id) }
    }

    /// Re-assembles the meeting the pane is showing.
    public func rebuildFocusedMeeting() {
        guard let detail else { return }
        rebuild(detail.meetingID)
    }

    /// Re-assembles one transcript and reads back what it wrote.
    ///
    /// Nothing else watches a rebuild finish, and it rewrites the file search
    /// reads and the speaker map the row draws its faces from. Waiting for the
    /// next reload left the list and the index describing the transcript the
    /// meeting used to have.
    private func rebuild(_ meetingID: String) {
        dropFromIndex(meetingID)
        runtime.rebuildTranscript(meetingID: meetingID) { [weak self] in
            Task { await self?.reread(meetingID) }
        }
    }

    public func text(_ keyPath: ReferenceWritableKeyPath<MeetingsWindowModel, String>) -> Binding<String> {
        Binding(get: { self[keyPath: keyPath] }, set: { self[keyPath: keyPath] = $0 })
    }
}
