import AppKit
import PipitCore
import PipitServices
import SwiftUI

/// The words, as one paragraph per turn, with the speaker's name on the header
/// and the correction menus on the words themselves.
struct MeetingTranscriptView: View {
    let model: MeetingsWindowModel
    let detail: MeetingReviewModel

    /// Between one speaker's turn and the next, and above the first.
    static let turnSpacing: CGFloat = 22

    var body: some View {
        if detail.combinedLines.isEmpty {
            waiting
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Self.turnSpacing) {
                        if detail.isSplitRecording { continuationNotice }
                        // Lazy because a long meeting is thousands of lines and each
                        // one carries a menu.
                        LazyVStack(alignment: .leading, spacing: Self.turnSpacing) {
                            ForEach(detail.blocks) { block in
                                blockView(block).id(block.id)
                            }
                        }
                    }
                    // The same room above the first turn as between turns. With
                    // none, the first speaker's name sat on the line above it.
                    .padding(.top, Self.turnSpacing)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
                    .frame(maxWidth: MeetingDetailView.columnWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .overlay(alignment: .topTrailing) {
                    if detail.isSearching || detail.navigation != nil {
                        TranscriptNavigatorBar(detail: detail)
                            .padding(.top, 4)
                            .padding(.trailing, 20)
                    }
                }
                .overlay(alignment: .bottom) {
                    if playback.isPlaying, !playback.follows {
                        backToPlaying
                    }
                }
                .onChange(of: detail.navigation?.current) { _, target in
                    guard let target else { return }
                    // Animated, so the eye follows the page to the turn rather
                    // than finding it replaced.
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(target.blockID, anchor: .top)
                    }
                }
                .onChange(of: playback.cursor?.blockID) { _, blockID in
                    guard playback.follows, playback.isPlaying, let blockID else { return }
                    follow(blockID, with: proxy)
                }
                .onChange(of: playback.follows) { _, follows in
                    guard follows, let blockID = playback.cursor?.blockID else { return }
                    follow(blockID, with: proxy)
                }
                // Scrolling by hand while it plays means the reader wants to
                // look elsewhere, so the page stops chasing the recording
                // until they ask for it back.
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting, playback.isPlaying, playback.follows {
                        playback.follows = false
                    }
                }
            }
        }
    }

    private var playback: MeetingPlaybackModel { detail.playback }

    /// Puts the turn being played a third of the way down, where the next
    /// lines are still in view.
    private func follow(_ blockID: String, with proxy: ScrollViewProxy) {
        withAnimation(.easeInOut(duration: 0.3)) {
            proxy.scrollTo(blockID, anchor: UnitPoint(x: 0, y: 0.3))
        }
    }

    private var backToPlaying: some View {
        Button {
            playback.follows = true
        } label: {
            Label("Back to playing", systemImage: "play.fill")
                .font(.caption)
                .foregroundStyle(Color(nsColor: .textBackgroundColor))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.primary))
                .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .padding(.bottom, 16)
    }

    @ViewBuilder private var waiting: some View {
        if let steps = processingSteps {
            ScrollView {
                ProcessingStepsView(
                    steps: steps, clock: detail.processingClock, history: detail.processingTimes,
                    now: { [detail] in detail.processingNow }
                )
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 20)
                .frame(maxWidth: MeetingDetailView.columnWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        } else {
            statusLine
        }
    }

    /// The steps while the meeting is processed. The live progress line names
    /// the stage before the metadata on disk is reloaded, so it wins.
    private var processingSteps: ProcessingSteps? {
        guard let state = detail.progress?.state ?? detail.metadata?.processing.state else { return nil }
        return ProcessingSteps(
            state: state, progress: detail.progress, metadata: detail.metadata,
            reached: detail.processingClock?.reached)
    }

    /// For a meeting still recording, one that failed, or one with nothing on
    /// disk yet.
    private var statusLine: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if detail.metadata?.processing.state != .failed {
                    ProgressView().controlSize(.small)
                }
                Text(processingLabel).foregroundStyle(.secondary)
                Button("Refresh") { detail.reload() }.buttonStyle(.link)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What the pane says when there are no steps to show. A run in progress
    /// shows its steps instead, so no progress is read here.
    private var processingLabel: String {
        detail.metadata?.processing.state.displayName ?? "Waiting"
    }

    /// What the pane says when the conversation is held in more than one
    /// recording.
    private var continuationNotice: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
            // Parts come from a rejoined call or from the person merging
            // meetings, so the notice does not say which.
            Text("\(detail.recordings.count) parts")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            ForEach(detail.recordings.dropFirst(), id: \.id) { recording in
                Button("Separate Part \(index(of: recording) + 1)") {
                    model.separate(recording.id)
                }
                .buttonStyle(.link)
                .font(.caption)
                .help("Split this part into its own meeting")
            }
        }
    }

    private func index(of recording: MeetingMetadata) -> Int {
        detail.recordings.firstIndex { $0.id == recording.id } ?? 0
    }

    /// One speaker's turn: a name, the range it covers, and the words as one
    /// paragraph.
    ///
    /// The assembler caps a turn at 30 seconds and the diarizer prefers
    /// splitting a speaker over merging two, so one person talking arrives as
    /// several lines in a row. A timecode above each of them broke a
    /// three-minute answer into nineteen pieces on screen. The lines are still
    /// there underneath, and the menu on the header names the whole turn.
    private func blockView(_ block: CombinedLineBlock) -> some View {
        let paragraph = block.paragraph()
        let matches = detail.navigation?.matches(in: block.id)
        let isCurrentTurn = detail.navigation?.isSearch == false && matches?.current != nil
        let playing = playback.cursor?.blockID == block.id ? playback.cursor : nil
        let speakerTint = tint(for: block.speakerName)
        let canPlay = playback.canPlay(recordingID: block.recordingID)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                blockMenu(for: block)
                if canPlay {
                    TurnTimeButton(label: range(of: block)) {
                        playback.play(
                            recordingID: block.recordingID, seconds: block.lines[0].utterance.start
                        )
                    }
                } else {
                    Text(range(of: block))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if block.lines.contains(where: { detail.correctedLines.contains($0.id) }) {
                    Image(systemName: "pencil.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("You set the speaker here")
                }
            }
            TranscriptParagraph(
                text: paragraph.text,
                spans: paragraph.spans,
                people: detail.peopleHere,
                onAction: { action, person in
                    guard let person else { return }
                    let target = target(action, in: block)
                    detail.assignRange(target, to: person)
                    model.noteLineCorrection(
                        person.identity.resolvedName, lines: target.parts.count
                    )
                },
                onSomeoneElse: { action in
                    detail.beginNaming(.range(target(action, in: block), in: block.id))
                },
                highlights: (matches?.all ?? []).map { NSRange(location: $0.location, length: $0.length) },
                currentHighlight: matches?.current.map { NSRange(location: $0.location, length: $0.length) },
                playingWord: playing?.word.map { NSRange(location: $0.location, length: $0.length) },
                playingColor: NSColor(speakerTint).withAlphaComponent(0.28),
                onPlay: canPlay ? playFromWord(in: block) : nil
            )
            // Anchored on the block, because the menu that raised it is an
            // AppKit one and has already closed by the time this opens.
            .popover(isPresented: pickingRange(in: block), arrowEdge: .bottom) {
                if let open = detail.namingRange(inBlock: block.id) { picker(open) }
            }
        }
        // The turn being played, tinted in the speaker's colour. Drawn past
        // the block's edges rather than padded into it, so the text does not
        // move as playback walks down the page. Stronger where the line has
        // no word timings, because the tint is then the only mark.
        .background {
            if let playing {
                RoundedRectangle(cornerRadius: 8)
                    .fill(speakerTint.opacity(playing.isSpeaking && playing.word == nil ? 0.14 : 0.07))
                    .padding(.horizontal, -10)
                    .padding(.vertical, -6)
            }
        }
        // The turn the reader was taken to, marked with a band so the eye
        // lands on it after the scroll.
        .padding(.leading, isCurrentTurn ? 9 : 0)
        .padding(.vertical, isCurrentTurn ? 6 : 0)
        .background {
            if isCurrentTurn {
                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.12))
            }
        }
        .overlay(alignment: .leading) {
            if isCurrentTurn {
                RoundedRectangle(cornerRadius: 1.5).fill(Color.accentColor).frame(width: 3)
            }
        }
        .padding(.leading, isCurrentTurn ? -12 : 0)
    }

    /// Plays from a double-clicked word, in the recording the turn came from.
    private func playFromWord(in block: CombinedLineBlock) -> (TranscriptWordSpan) -> Void {
        { span in playback.play(recordingID: block.recordingID, seconds: span.startSeconds) }
    }

    private func pickingRange(in block: CombinedLineBlock) -> Binding<Bool> {
        Binding(
            get: { detail.namingRange(inBlock: block.id) != nil },
            set: { open in
                if !open, detail.namingRange(inBlock: block.id) != nil { detail.cancelNaming() }
            }
        )
    }

    /// The colour this speaker has everywhere else.
    ///
    /// A line carries a resolved name rather than an identifier, so the
    /// identifier comes back through the speaker rows. Without that step the
    /// transcript hashed the name and the chip above it hashed the identity,
    /// and the same person was two colours in one window.
    private func tint(for name: String) -> Color {
        let identity = detail.speakerRows.first { $0.displayName == name }?.identity?.id
        return PersonTint.color(identity: identity, name: name)
    }

    private func range(of block: CombinedLineBlock) -> String {
        let renderer = TranscriptRenderer()
        let start = renderer.timecode(block.timelineStart)
        let end = renderer.timecode(block.timelineEnd)
        return start == end ? start : "\(start) – \(end)"
    }

    /// Where a right-click lands, in the recording's own seconds, one window
    /// per line it covers.
    ///
    /// A split runs to the end of the turn as the reader sees it: the rest of
    /// the line the boundary fell in, and the whole of every line printed after
    /// it. Not the rest of the turn by the clock, because a line printed later
    /// can have started earlier.
    private func target(
        _ action: TranscriptParagraphAction, in block: CombinedLineBlock
    ) -> SpeakerRangeTarget {
        switch action {
        case .split(let atSeconds, let utteranceID):
            let following = block.lines.drop { $0.utterance.id != utteranceID }
            let parts = following.enumerated().map { offset, line in
                SpeakerRangePart(
                    utteranceID: line.utterance.id,
                    startSeconds: offset == 0 ? atSeconds : line.utterance.start,
                    endSeconds: line.utterance.end
                )
            }
            return SpeakerRangeTarget(
                recordingID: block.recordingID, track: block.track, parts: parts
            )
        case .assign(let parts):
            return SpeakerRangeTarget(
                recordingID: block.recordingID, track: block.track,
                parts: parts.map {
                    SpeakerRangePart(
                        utteranceID: $0.utteranceID, startSeconds: $0.startSeconds,
                        endSeconds: $0.endSeconds
                    )
                }
            )
        }
    }

    /// Names the whole turn. Every line under the header moves together,
    /// because the header is the only menu the lines have.
    private func blockMenu(for block: CombinedLineBlock) -> some View {
        let target = SpeakerNamingTarget.block(block)
        return Button(block.speakerName) { detail.beginNaming(target) }
            .buttonStyle(.plain)
            .font(.callout.weight(.semibold))
            .foregroundStyle(tint(for: block.speakerName))
            .popover(isPresented: picking(target.id), arrowEdge: .bottom) { picker(target) }
    }

    /// The picker, wherever the transcript raises it. The turn header opens it
    /// on the whole block. A right-click on a selection opens it on that
    /// stretch alone.
    private func picker(_ target: SpeakerNamingTarget) -> some View {
        PeoplePickerView(
            // The whole directory, unlike the AppKit submenu behind it: this
            // one has a search field, so the long tail is reachable.
            people: detail.knownPeople,
            context: detail.pickerContext,
            model: detail.picker,
            leaveUnnamedTitle: leaveUnnamedTitle(for: target),
            onPick: { person in
                detail.cancelNaming()
                apply(target, name: person.identity.resolvedName) {
                    switch target.subject {
                    case .block(let block): detail.assignBlock(block, to: person)
                    case .range(let range): detail.assignRange(range, to: person)
                    case .cluster: break
                    }
                }
            },
            onNewPerson: { name in
                detail.cancelNaming()
                apply(target, name: name) {
                    switch target.subject {
                    case .block(let block): detail.assignBlock(block, toNewPerson: name)
                    case .range(let range): detail.assignRange(range, toNewPerson: name)
                    case .cluster: break
                    }
                }
            },
            onLeaveUnnamed: {
                detail.cancelNaming()
                if case .block(let block) = target.subject { detail.clearBlock(block) }
            }
        )
    }

    /// Only a whole turn can be handed back to its cluster. A stretch inside
    /// one was carved out by hand and has nothing to fall back to.
    private func leaveUnnamedTitle(for target: SpeakerNamingTarget) -> String? {
        if case .block = target.subject { return "Use this speaker's name" }
        return nil
    }

    /// Applies the change and reports how many lines it moved, which is what
    /// the receipt above the transcript counts.
    private func apply(_ target: SpeakerNamingTarget, name: String, _ change: () -> Void) {
        change()
        let lines: Int
        switch target.subject {
        case .block(let block): lines = block.lines.count
        case .range(let range): lines = range.parts.count
        case .cluster: lines = 0
        }
        guard !name.isEmpty, lines > 0 else { return }
        model.noteLineCorrection(name, lines: lines)
    }

    private func picking(_ id: String) -> Binding<Bool> {
        Binding(
            get: { detail.isNaming(id) },
            set: { open in if !open, detail.isNaming(id) { detail.cancelNaming() } }
        )
    }
}

/// A turn's time range, which plays the turn from its start.
///
/// Reads as the caption it always was until the pointer is on it, so a
/// transcript with audio does not look like a page of buttons.
private struct TurnTimeButton: View {
    let label: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "play.fill")
                    .font(.system(size: 7))
                    .opacity(hovered ? 1 : 0)
                Text(label)
            }
            .font(.caption2)
            .foregroundStyle(hovered ? .primary : .secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(hovered ? 0.07 : 0))
            )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Play from here")
    }
}

/// The strip at the top of the transcript while it is being walked.
///
/// One strip for both walks: a speaker's turns show the name and "1 of 2";
/// a search shows the field and its count. Return and Shift-Return step, the
/// arrows do the same, Escape closes it.
struct TranscriptNavigatorBar: View {
    let detail: MeetingReviewModel
    @State private var query = ""

    var body: some View {
        HStack(spacing: 6) {
            if detail.isSearching {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TranscriptFindField(
                        placeholder: "Find in transcript", text: $query,
                        focusRequest: detail.findFieldFocusRequests,
                        onSubmit: { backward in detail.stepNavigation(forward: !backward) }
                    )
                    .frame(width: 170)
                    .onChange(of: query) { _, text in detail.search(text) }
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            } else if let walk = detail.navigation {
                HStack(spacing: 6) {
                    Circle().fill(Color.orange.opacity(0.8)).frame(width: 7, height: 7)
                    Text(walk.label).font(.callout)
                }
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            }
            Text(detail.navigation?.counter ?? "0 of 0")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(minWidth: 40)
            Button {
                detail.stepNavigation(forward: false)
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("Previous")
            Button {
                detail.stepNavigation(forward: true)
            } label: {
                Image(systemName: "chevron.down")
            }
            .help("Next")
            Button {
                detail.endNavigation()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close")
            .keyboardShortcut(.cancelAction)
        }
        .controlSize(.small)
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
    }
}

/// The find strip's text field, an AppKit field so it can take the keys itself.
///
/// The SwiftUI field asked for focus through `@FocusState`, and the request
/// was dropped: Command-F opened the strip while typing went on into the
/// sidebar's search field. Each new `focusRequest` makes this field the
/// window's first responder directly, once it is in the window.
struct TranscriptFindField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    /// Changes on every Command-F, including one pressed while the strip is
    /// already up and the keys are somewhere else.
    let focusRequest: Int
    /// Called on Return, with whether Shift was held to step backward.
    let onSubmit: (_ backward: Bool) -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = placeholder
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .preferredFont(forTextStyle: .callout)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        guard context.coordinator.focusedRequest != focusRequest else { return }
        context.coordinator.focusedRequest = focusRequest
        // After this update, so SwiftUI is not mid-change when the first
        // responder moves.
        DispatchQueue.main.async { [weak field] in field?.takeFocus() }
    }

    /// The text field itself.
    final class Field: NSTextField {
        private var wantsFocus = false

        /// Makes this field the window's first responder, with its text
        /// selected so typing replaces the last search. Asked before it is in
        /// a window, as it is when the strip first opens, it waits for one.
        func takeFocus() {
            wantsFocus = true
            takeFocusIfInWindow()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            takeFocusIfInWindow()
        }

        private func takeFocusIfInWindow() {
            guard wantsFocus, let window else { return }
            wantsFocus = false
            window.makeFirstResponder(self)
            currentEditor()?.selectAll(nil)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TranscriptFindField
        var focusedRequest: Int?

        init(parent: TranscriptFindField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.onSubmit(NSEvent.modifierFlags.contains(.shift))
            return true
        }
    }
}
