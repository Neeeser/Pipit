import AppKit
import PipitCore
import PipitServices
import SwiftUI

/// The window that shows the live transcript during a call.
///
/// A standard window: title bar, close and minimize buttons, resizable, and
/// placed wherever the person puts it. Borderless panels pinned to a screen
/// edge or the notch needed pointer tracking, click-through regions and a
/// global hot key, each of which fought whatever else lived on that edge and
/// broke across macOS updates. The one thing a plain window lacks during a
/// call is staying above the meeting, which the pin in its toolbar gives.
@MainActor
enum LiveTranscriptWindow {
    static let autosaveName = "LiveTranscriptWindow"
    static let defaultSize = NSSize(width: 380, height: 560)

    /// The window for the runtime's live transcript, its pin saved in the
    /// runtime's settings.
    static func make(runtime: PipitRuntime, openMeeting: @escaping (String) -> Void) -> NSWindow {
        let keepsOnTop = Binding(
            get: { runtime.settings.live.keepsWindowOnTop },
            set: { keeps in
                var settings = runtime.settings
                settings.live.keepsWindowOnTop = keeps
                runtime.update(settings: settings)
            })
        let window = make(model: runtime.live, keepsOnTop: keepsOnTop, openMeeting: openMeeting)
        followSettings(of: runtime, in: window)
        return window
    }

    /// Applies the pin and the screen-sharing choice now and whenever they
    /// change, so either takes effect on an open window, during a share
    /// already running.
    private static func followSettings(of runtime: PipitRuntime, in window: NSWindow) {
        withObservationTracking {
            apply(
                keepsOnTop: runtime.settings.live.keepsWindowOnTop,
                hiddenFromSharing: runtime.settings.live.hiddenFromScreenSharing,
                to: window
            )
        } onChange: { [weak window, weak runtime] in
            Task { @MainActor in
                guard let window, let runtime else { return }
                followSettings(of: runtime, in: window)
            }
        }
    }

    static func make(
        model: LiveTranscriptModel, keepsOnTop: Binding<Bool>, openMeeting: @escaping (String) -> Void
    ) -> NSWindow {
        let view = LiveTranscriptView(model: model, keepsOnTop: keepsOnTop, openMeeting: openMeeting)
        let controller = NSHostingController(rootView: view)
        controller.sceneBridgingOptions = [.toolbars]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        // Clear, so the blur the view draws shows what is behind the window.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.setContentSize(defaultSize)
        window.contentMinSize = NSSize(width: 280, height: 220)
        window.setFrameAutosaveName(autosaveName)
        if !window.setFrameUsingName(autosaveName) { placeTopRight(window) }
        keepTitle(of: window, from: model)
        return window
    }

    /// The meeting's title over its status, kept current.
    ///
    /// Set on the window rather than through SwiftUI's navigation title,
    /// which left a window built by AppKit titled "Untitled".
    static func keepTitle(of window: NSWindow, from model: LiveTranscriptModel) {
        withObservationTracking {
            window.title = model.meetingTitle.isEmpty ? "Live Transcript" : model.meetingTitle
            window.subtitle = status(of: model)
        } onChange: { [weak window, weak model] in
            Task { @MainActor in
                guard let window, let model else { return }
                keepTitle(of: window, from: model)
            }
        }
    }

    static func status(of model: LiveTranscriptModel) -> String {
        switch model.state {
        case .idle: "No recording"
        case .starting: "Starting"
        case .live: "Recording \(Format.duration(model.elapsed))"
        case .ended: "Ended at \(Format.duration(model.elapsed))"
        case .off: "Live transcript is off"
        case .unavailable: "Live transcript unavailable"
        }
    }

    /// Puts the window above other apps' windows, and into the space of a
    /// full-screen meeting, only while it is pinned. Unpinned, it is an
    /// ordinary window the meeting can cover.
    static func apply(keepsOnTop: Bool, hiddenFromSharing: Bool, to window: NSWindow) {
        window.level = keepsOnTop ? .floating : .normal
        window.collectionBehavior = keepsOnTop ? [.canJoinAllSpaces, .fullScreenAuxiliary] : []
        window.sharingType = hiddenFromSharing ? .none : .readOnly
    }

    /// The first time, the top right of the screen under the menu bar, where
    /// meeting apps rarely put controls. After that, wherever it was left.
    private static func placeTopRight(_ window: NSWindow) {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 10))
    }
}

/// What the live window draws: the meeting so far as a chat, newest at the
/// bottom, with search in the toolbar and a note field under the lines.
struct LiveTranscriptView: View {
    @Bindable var model: LiveTranscriptModel
    @Binding var keepsOnTop: Bool
    let openMeeting: (String) -> Void

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            content
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { LiveWindowBackground().ignoresSafeArea() }
        .searchable(text: $query, placement: .toolbar, prompt: "Search")
        .searchFocused($searchFocused)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $keepsOnTop) {
                    Label("Keep on Top", systemImage: keepsOnTop ? "pin.fill" : "pin")
                }
                .toggleStyle(.button)
                .help(keepsOnTop ? "Let other windows cover this one" : "Keep this window above other windows")
            }
        }
        .background {
            // Command-F reaches the toolbar's search field, as in other apps.
            Button("Search") { searchFocused = true }
                .keyboardShortcut("f")
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .off:
            message("Live transcript is off. Turn it on in Recording settings.")
        case .unavailable(let reason):
            message(reason)
        case .idle:
            message("Transcript appears during a meeting")
        default:
            if model.transcript.lines.isEmpty {
                message(model.state == .ended ? "No speech" : "Listening")
            } else {
                LiveChat(model: model, query: $query)
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
    }

    @ViewBuilder private var footer: some View {
        if model.state == .live || model.state == .starting {
            NoteField(model: model)
        } else if model.state == .ended, let meetingID = model.meetingID {
            HStack {
                Spacer()
                Button("Open Meeting") { openMeeting(meetingID) }
            }
            .padding(12)
        }
    }
}

/// The window's own color laid thinly over a blur of what is behind it, so
/// the meeting underneath stays faintly visible without hurting the text.
private struct LiveWindowBackground: View {
    var body: some View {
        LiveBlur()
            .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.45))
    }
}

private struct LiveBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The lines as rows of a chat: a speaker's initials, name and time over the
/// first line of each turn, the rest of the turn under it. While searching it
/// shows only matching lines, and clicking one goes back to the whole meeting
/// with that line in the middle.
private struct LiveChat: View {
    let model: LiveTranscriptModel
    @Binding var query: String

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var atBottom = true
    @State private var linesWhenScrolledAway = 0
    @State private var flashed: Int?

    var body: some View {
        let rows = LiveChatRow.rows(for: model, matching: query)
        ZStack(alignment: .bottom) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !query.isEmpty {
                        Text(Self.matchSummary(rows.count))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 4)
                    }
                    ForEach(rows) { row in
                        LiveChatRowView(model: model, row: row, query: query, flashed: flashed == row.id)
                            .contentShape(Rectangle())
                            .onTapGesture { if !query.isEmpty { show(row.id) } }
                            .transition(.opacity.combined(with: .offset(y: 10)))
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 14)
                .animation(LiveMotion.spring, value: rows.map(\.id))
            }
            .scrollPosition($position)
            // The newest line stays in view as lines arrive and grow, until
            // the person scrolls up to read; then the view holds still.
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - 30
            } action: { _, isAtBottom in
                if !isAtBottom, atBottom { linesWhenScrolledAway = model.transcript.lines.count }
                atBottom = isAtBottom
            }

            if !atBottom, query.isEmpty {
                let newer = model.transcript.lines.count - linesWhenScrolledAway
                Button {
                    withAnimation(LiveMotion.spring) { position.scrollTo(edge: .bottom) }
                } label: {
                    Label(jumpLabel(newer: newer), systemImage: "arrow.down")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator))
                }
                .buttonStyle(.plain)
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .animation(LiveMotion.spring, value: atBottom)
    }

    static func matchSummary(_ count: Int) -> String {
        switch count {
        case 0: "Not said yet in this meeting."
        case 1: "1 line. Click it to see it in the meeting."
        default: "\(count) lines. Click one to see it in the meeting."
        }
    }

    /// Who said the person's name, while they read further up, else how
    /// many lines arrived since they scrolled away.
    private func jumpLabel(newer: Int) -> String {
        if let mention = model.mention {
            let name = model.speakerName(of: mention)
            let shown = name.hasPrefix("Speaker") ? name : (name.split(separator: " ").first.map(String.init) ?? name)
            if !shown.isEmpty { return "\(shown) mentioned you" }
        }
        return Self.newLinesLabel(newer)
    }

    static func newLinesLabel(_ count: Int) -> String {
        switch count {
        case ...0: "Back to live"
        case 1: "1 new line"
        default: "\(count) new lines"
        }
    }

    /// Leaves search and puts the line in the middle of the whole meeting,
    /// lit for a moment so the eye finds it.
    private func show(_ id: Int) {
        query = ""
        DispatchQueue.main.async {
            withAnimation(LiveMotion.spring) { position.scrollTo(id: id, anchor: .center) }
            withAnimation(.easeOut(duration: 0.2)) { flashed = id }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                withAnimation(.easeOut(duration: 0.8)) { if flashed == id { flashed = nil } }
            }
        }
    }
}

enum LiveMotion {
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.8)
}

/// One line of the live chat, and whether it starts a speaker's turn.
struct LiveChatRow: Identifiable, Equatable {
    let line: LiveTranscriptLine
    /// Shows the speaker's initials, name and time above the line.
    let startsTurn: Bool
    var id: Int { line.id }

    /// The rows for the transcript so far, or only the lines that contain
    /// `query`, each with its own header.
    ///
    /// A turn runs while one speaker keeps talking with gaps under eight
    /// seconds. Remote lines no speaker pass has labelled yet each start a
    /// turn of their own: they may be different people, and merging them
    /// turned the whole call audio into one paragraph.
    @MainActor
    static func rows(for model: LiveTranscriptModel, matching query: String = "") -> [LiveChatRow] {
        let lines = model.transcript.lines
        guard query.isEmpty else {
            // The same comparison the row's highlight uses, so every shown
            // line has its match lit.
            return lines.filter { $0.text.range(of: query, options: .caseInsensitive) != nil }
                .map { LiveChatRow(line: $0, startsTurn: true) }
        }
        var rows: [LiveChatRow] = []
        var previous: LiveTranscriptLine?
        for line in lines {
            let key = model.speakerKey(of: line)
            var continues = false
            if let last = previous, last.kind != .note, line.kind != .note, key != "others" {
                continues = model.speakerKey(of: last) == key && line.start - last.end < 8
            }
            rows.append(LiveChatRow(line: line, startsTurn: !continues))
            previous = line
        }
        return rows
    }

    /// Up to two letters for a speaker's circle: the initials of a name, the
    /// number of a numbered speaker, or nothing for one not yet told apart.
    static func initials(of name: String) -> String {
        let words = name.split(separator: " ")
        if words.first == "Speaker" {
            return words.count > 1 ? String(words[1].prefix(2)) : ""
        }
        return words.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
    }
}

private struct LiveChatRowView: View {
    let model: LiveTranscriptModel
    let row: LiveChatRow
    let query: String
    let flashed: Bool

    private static let avatarSize: CGFloat = 28

    var body: some View {
        let line = row.line
        let isNote = line.kind == .note
        let mentioned = line.id == model.mention?.id
        let name = model.speakerName(of: line)
        let color = LiveSpeakerColor.color(for: model.speakerKey(of: line))
        HStack(alignment: .top, spacing: 10) {
            if row.startsTurn {
                avatar(name: name, color: color, isNote: isNote)
            } else {
                Color.clear.frame(width: Self.avatarSize, height: 1)
            }
            VStack(alignment: .leading, spacing: 2) {
                if row.startsTurn {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(isNote ? LiveStyle.accent : .primary)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                            .animation(.easeInOut(duration: 0.35), value: name)
                        Text(Format.duration(line.start))
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
                ArrivingText(line: line, query: query, isNote: isNote)
            }
        }
        .padding(.top, row.startsTurn ? 12 : 3)
        .padding(.bottom, 1)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(highlight(mentioned: mentioned))
                .padding(.horizontal, -6)
                .padding(.top, row.startsTurn ? 6 : -1)
                .padding(.bottom, -3)
        )
    }

    private func highlight(mentioned: Bool) -> Color {
        if flashed { return Color.yellow.opacity(0.25) }
        return mentioned ? LiveStyle.accent.opacity(0.13) : .clear
    }

    private func avatar(name: String, color: Color, isNote: Bool) -> some View {
        let letters = LiveChatRow.initials(of: name)
        return ZStack {
            Circle().fill(color)
            if isNote {
                Image(systemName: "square.and.pencil").font(.system(size: 12, weight: .semibold))
            } else if !letters.isEmpty {
                Text(letters).font(.system(size: 11, weight: .semibold))
            } else {
                Image(systemName: "person.fill").font(.system(size: 12))
            }
        }
        .foregroundStyle(.white)
        .frame(width: Self.avatarSize, height: Self.avatarSize)
        .accessibilityHidden(true)
    }
}

/// A line's words. New words fade in as the engine writes them; words it may
/// still change stay a little lighter until the line settles.
private struct ArrivingText: View {
    let line: LiveTranscriptLine
    let query: String
    let isNote: Bool

    /// When each word was first seen, for its fade. Only for words that
    /// arrived while this row was on screen: a row scrolled back into view
    /// shows its words at once.
    @State private var arrivals: [Date] = []
    @State private var fading = false

    private static let fade: TimeInterval = 0.3

    var body: some View {
        let words = line.text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !fading)) { context in
            text(words: words, now: context.date)
        }
        .font(.system(size: 15))
        .lineSpacing(2)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeInOut(duration: 0.35), value: line.isFinal)
        .onAppear { arrivals = Array(repeating: .distantPast, count: words.count) }
        .onChange(of: words.count) { _, count in
            guard count > arrivals.count else {
                arrivals = Array(arrivals.prefix(count))
                return
            }
            arrivals += Array(repeating: Date(), count: count - arrivals.count)
            fading = true
            // A repeating timeline redraws the window every frame, so it
            // runs only while a fade is under way.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.fade + 0.05))
                if let last = arrivals.last, Date().timeIntervalSince(last) >= Self.fade { fading = false }
            }
        }
    }

    private func text(words: [String], now: Date) -> Text {
        let settled = isNote ? 0.7 : (line.isFinal ? 1 : 0.75)
        // While searching, the match highlight matters more than the fade.
        guard fading, query.isEmpty else {
            return Text(highlighted(line.text)).foregroundColor(.primary.opacity(settled))
        }
        return words.indices.reduce(Text("")) { text, index in
            let arrived = index < arrivals.count ? arrivals[index] : .distantPast
            let shown = min(1, max(0, now.timeIntervalSince(arrived) / Self.fade))
            return text
                + Text((index == 0 ? "" : " ") + words[index])
                .foregroundColor(.primary.opacity(settled * (0.25 + 0.75 * shown)))
        }
    }

    private func highlighted(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        guard !query.isEmpty else { return attributed }
        var searchStart = attributed.startIndex
        while let range = attributed[searchStart...].range(of: query, options: .caseInsensitive) {
            attributed[range].backgroundColor = Color.yellow.opacity(0.45)
            searchStart = range.upperBound
        }
        return attributed
    }
}

/// The field for typing a note during the call. Return saves it to the
/// meeting's notes and puts it in the chat.
private struct NoteField: View {
    let model: LiveTranscriptModel
    @State private var note = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Type a note", text: $note, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .lineLimit(1...4)
            .focused($focused)
            .onSubmit {
                model.addNote(note)
                note = ""
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        focused ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.15),
                        lineWidth: focused ? 2 : 0.5
                    )
            )
            .animation(.easeOut(duration: 0.15), value: focused)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 12)
    }
}

/// The accent for the person recording and their notes.
enum LiveStyle {
    static let accent = Color(red: 0.69, green: 0.48, blue: 0.23)
}

/// One colour per speaker.
enum LiveSpeakerColor {
    private static let palette: [Color] = [
        Color(red: 0.18, green: 0.44, blue: 0.69),
        Color(red: 0.54, green: 0.35, blue: 0.62),
        Color(red: 0.18, green: 0.54, blue: 0.43),
        Color(red: 0.75, green: 0.36, blue: 0.29),
        Color(red: 0.25, green: 0.47, blue: 0.55),
        Color(red: 0.55, green: 0.45, blue: 0.20),
    ]

    static func color(for key: String) -> Color {
        switch key {
        case "you", "note": return LiveStyle.accent
        case "others": return Color(nsColor: .systemGray)
        default:
            let number =
                Int(key.split(separator: "-").last ?? "") ?? key.unicodeScalars.reduce(0) { $0 + Int($1.value) }
            return palette[abs(number) % palette.count]
        }
    }
}
