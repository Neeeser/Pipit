import AppKit
import PipitCore
import PipitIntegrations
import PipitServices
import SwiftUI

/// Owns the app's windows. Pipit has no main window: everything is opened from
/// the menu bar and closes without affecting recording or processing.
@MainActor
public final class WindowManager {
    private let runtime: PipitRuntime
    private var settingsWindow: NSWindow?
    private var settingsModel: SettingsModel?
    private var peopleWindow: NSWindow?
    private var aboutWindow: NSWindow?
    private(set) var peopleModel: PeopleDirectoryModel?
    private var setupWindow: NSWindow?
    private var setupModel: SetupModel?
    private var setupPlacementToken: NSObjectProtocol?
    private var meetingsWindow: NSWindow?
    private var meetingsModel: MeetingsWindowModel?
    /// Lets the kept Meetings window go when the system runs short of memory.
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var provisionalWindow: NSWindow?
    private var findMonitor: Any?
    private var permissionWindow: NSWindow?
    private var permissionNoticeModel: PermissionNoticeModel?
    private var permissionNoticeID: String?
    private var provisionalPromptID: String?
    private var updateWindow: NSWindow?
    private var updateCloseToken: NSObjectProtocol?
    private var reportProblemWindow: NSWindow?
    private var reportProblemModel: ReportProblemModel?
    private var reportProblemCloseToken: NSObjectProtocol?
    private var livePanel: LiveTranscriptPanel?
    /// The windows currently on screen that Pipit has to stay reachable behind.
    private var openWindows: Set<ObjectIdentifier> = []
    /// One per open window, so a window closed by any route is noticed.
    private var closeTokens: [ObjectIdentifier: NSObjectProtocol] = [:]
    /// Puts the activation policy into force. Injected so a test can read the
    /// decision without turning the test process into a Dock application.
    private let applyPolicy: @MainActor (NSApplication.ActivationPolicy) -> Void
    /// Asks the updater to check now. Set by the application delegate, which
    /// owns the updater; the General page's button is disabled while nil.
    public var checkForUpdates: (() -> Void)?
    /// What Report a Problem's Send hands the report to, and where its ID
    /// and deletion secret come from. Sends nothing until the application
    /// sets one: `PipitRuntime.reports`.
    public var reportSender: any DiagnosticReportSending = UnavailableDiagnosticReportSender()

    public init(
        runtime: PipitRuntime,
        applyPolicy: @escaping @MainActor (NSApplication.ActivationPolicy) -> Void = DockPresence.apply
    ) {
        self.runtime = runtime
        self.applyPolicy = applyPolicy
        // An open meetings window tracks processing on its own. When a
        // transcript lands, the row and the pane show it without a manual
        // refresh.
        runtime.onPermissionRequired = { [weak self] notice in
            self?.showPermissionNotice(notice)
        }
        runtime.live.onOpenRequest = { [weak self] in self?.showLiveTranscript() }
        trackLiveSharing()
        runtime.onProcessingUpdate = { [weak self] meetingID in
            guard let self, let model = self.meetingsModel else { return }
            // Resolved through the conversation the identifier belongs to. A
            // pane opened on the first half of a dropped call is keyed by that
            // recording, while the second half finishes processing under its
            // own: keying the lookup on the raw identifier meant the pane never
            // picked up the half it was showing.
            let logicalID = runtime.repository.logicalMeeting(id: meetingID)?.id ?? meetingID
            // The speaker rows come from the identity store, not the files, so
            // reloading only the files left the strip empty for a pane opened
            // before the transcript existed.
            Task { @MainActor in
                await model.refresh(meetingID: logicalID)
                // Only when the two differ. Each refresh reads the meeting's
                // files, and for a meeting recorded in one half the two
                // identifiers are the same, so asking twice did that work
                // twice.
                if logicalID != meetingID {
                    await model.refresh(meetingID: meetingID)
                }
            }
        }
    }

    /// Shows the live transcript window without taking focus from the call.
    public func showLiveTranscript() {
        let panel =
            livePanel
            ?? LiveTranscriptPanel(model: runtime.live) { [weak self] meetingID in
                self?.showMeetings(select: meetingID)
            }
        livePanel = panel
        panel.applySharing(hidden: runtime.settings.live.hiddenFromScreenSharing)
        panel.present()
    }

    /// Re-applies the screen-sharing choice whenever it changes, so turning
    /// it off in Settings shows the window in a share that is already running.
    private func trackLiveSharing() {
        withObservationTracking {
            _ = runtime.settings.live.hiddenFromScreenSharing
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.livePanel?.applySharing(hidden: self.runtime.settings.live.hiddenFromScreenSharing)
                self.trackLiveSharing()
            }
        }
    }

    /// Opens Settings on one page, for a menu item that is about that page.
    func showSettings(pane: SettingsPane) {
        showSettings()
        settingsModel?.pane = pane
    }

    public func showSettings() {
        if let window = settingsWindow {
            present(window)
            return
        }
        let model = SettingsModel(runtime: runtime)
        model.onOpenPeople = { [weak self] in self?.showPeople() }
        model.onCheckForUpdates = checkForUpdates
        settingsModel = model
        let window = Self.makeSplitWindow(
            title: "Pipit Settings",
            size: NSSize(width: 720, height: 560),
            content: SettingsView(model: model),
            autosaveName: "PipitSettings"
        )
        settingsWindow = window
        present(window)
    }

    /// The update window, for every stage of an update.
    ///
    /// One window for the life of the process, shown and hidden as the update
    /// moves. Closing it with the close box answers whatever Sparkle is
    /// waiting on the way a dismissed dialog would, through the model.
    public func showUpdate(
        _ model: UpdateFlowModel, installAddOn: @escaping () -> Void, activating: Bool
    ) {
        if let window = updateWindow {
            if !window.isVisible { present(window, activating: activating) }
            return
        }
        let window = makeWindow(
            title: "Software Update",
            size: NSSize(width: 500, height: 360),
            content: UpdateWindowView(model: model, installAddOn: installAddOn)
        )
        window.styleMask.remove(.resizable)
        window.styleMask.remove(.miniaturizable)
        updateCloseToken = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated { model.windowClosed() }
        }
        updateWindow = window
        present(window, activating: activating)
    }

    public func closeUpdate() {
        guard let window = updateWindow, window.isVisible else { return }
        // Ordering out rather than closing: the close box is what answers
        // Sparkle, and this is Sparkle finishing on its own.
        window.orderOut(nil)
        release(ObjectIdentifier(window))
    }

    /// What Pipit is and where it puts things.
    ///
    /// Opened from the status menu, and from the About item in the menu bar
    /// menu while a window keeps Pipit in the Dock.
    public func showAbout() {
        if let window = aboutWindow {
            present(window)
            return
        }
        let window = makeWindow(
            title: "About Pipit", size: AboutView.size, content: AboutView()
        )
        // The scene runs up under the title bar, and the window keeps the size
        // the scene is drawn for.
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        if let host = window.contentViewController as? NSHostingController<AnyView> {
            host.sizingOptions = []
        }
        window.setContentSize(AboutView.size)
        window.center()
        aboutWindow = window
        present(window)
    }

    /// Report a Problem: a preview of the diagnostic report, a note, and
    /// Export and Send.
    ///
    /// The report is read when the window opens. A window still on screen is
    /// brought forward as it is, note and all; one opened after it closed
    /// reads the report again, so it holds what happened since. Opening it
    /// answers the crash prompt, so the menu stops highlighting it.
    public func showReportProblem() {
        runtime.dismissCrashReportOffer()
        showReportProblem(kind: .user, since: nil)
    }

    /// Report a Problem on the crash the previous launch ended in, from the
    /// crash prompt: a `crash` report of the events and crash summaries from
    /// the crashed launch's start. With no crash on offer any more, the
    /// ordinary report.
    public func showCrashReport() {
        guard let offer = runtime.crashReportOffer else {
            showReportProblem()
            return
        }
        runtime.dismissCrashReportOffer()
        showReportProblem(kind: .crash, since: offer.crashedLaunchStartedAt)
    }

    private func showReportProblem(kind: DiagnosticReport.Kind, since: Date?) {
        if let window = reportProblemWindow, window.isVisible {
            guard reportProblemModel?.kind != kind else {
                present(window)
                return
            }
            // Another kind of report: the open one closes, and gives back its
            // identity, before the new one opens. Told directly as well as by
            // its close notification; the second time does nothing.
            reportProblemModel?.windowClosed()
            window.close()
        }
        let model = ReportProblemModel(runtime: runtime, sender: reportSender, kind: kind, since: since)
        let window = makeWindow(
            title: "Report a Problem",
            size: NSSize(width: 600, height: 640),
            content: ReportProblemView(model: model)
        )
        model.onSent = { [weak window] in window?.close() }
        if let token = reportProblemCloseToken { NotificationCenter.default.removeObserver(token) }
        reportProblemCloseToken = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated { model.windowClosed() }
        }
        reportProblemWindow = window
        reportProblemModel = model
        present(window)
    }

    /// The people directory.
    ///
    /// Its own window rather than a settings tab: the two-pane layout needs more
    /// width than the settings window has, and a directory that grows to
    /// hundreds of voices is not a setting.
    public func showPeople() {
        if let window = peopleWindow {
            // Reloaded on every open, because meetings recorded since the last
            // one have named new voices.
            if let peopleModel { Task { @MainActor in await peopleModel.reload() } }
            present(window)
            return
        }
        let model = PeopleDirectoryModel(runtime: runtime)
        model.onOpenMeeting = { [weak self] meetingID in
            self?.showMeetings(select: meetingID)
        }
        peopleModel = model
        let window = Self.makeSplitWindow(
            title: "People",
            size: NSSize(width: 900, height: 600),
            content: PeopleDirectoryView(model: model),
            autosaveName: "PipitPeople"
        )
        peopleWindow = window
        present(window)
    }

    /// Opens setup at launch when it has never been finished, or when a
    /// permission Pipit cannot record without has gone away since.
    ///
    /// The permission read is asynchronous, so this cannot be answered before
    /// the application finishes launching.
    public func showSetupIfNeeded() async {
        var snapshot = SetupSnapshot(settings: runtime.settings)
        snapshot.permissions = Dictionary(
            uniqueKeysWithValues: await runtime.permissions.allStatuses().map { ($0.kind, $0.state) }
        )
        guard SetupFlow.shouldOpenAtLaunch(snapshot) else { return }
        Log.ui.info(
            "opening setup at launch: completed=\(snapshot.settings.hasCompletedOnboarding, privacy: .public) requiredGranted=\(SetupFlow.requiredPermissionsGranted(snapshot), privacy: .public)"
        )
        showSetup()
    }

    /// - Parameter kind: the grant Setup is being opened for, if one. The
    ///   wizard lands on its step instead of the flow's own choice.
    public func showSetup(landingOn kind: PermissionKind? = nil) {
        let landing = kind.flatMap { kind in SetupStepID.allCases.first { $0.permission == kind } }
        if let window = setupWindow, let model = setupModel {
            if let landing { model.jump(to: landing) }
            Self.place(window)
            present(window)
            window.orderFrontRegardless()
            return
        }
        let model = SetupModel(runtime: runtime)
        model.landing = landing
        setupModel = model
        let window = Self.makeSplitWindow(
            title: "Pipit Setup",
            size: NSSize(width: 760, height: 580),
            content: SetupWizardView(
                model: model,
                onFinish: { [weak self] in
                    self?.closeSetup()
                })
        )
        // An ordinary window level, deliberately.
        //
        // Floating was tried, to stop the wizard sinking behind other
        // applications after a permission prompt. It also put the wizard above
        // macOS's own permission prompt, which is the one window that must never
        // be covered: the user cannot answer a dialog they cannot see. Staying
        // out of the way of the system beats staying in front of it.
        //
        // What is left of the problem is handled without a window level: the
        // wizard asks for focus back when a prompt closes, and steps aside when
        // System Settings comes forward, so it is beside the pane rather than
        // lost behind it. The Dock icon a window brings with it is what makes
        // that focus request land.
        //
        // Follows the user rather than making them find it: ordered front, the
        // window comes to whichever space they are on, including alongside a
        // full-screen application. Neither of these raises the window level, so
        // system prompts still sit above it.
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        Self.place(window)
        model.onNeedsFocus = { [weak self] in self?.raiseSetup() }
        setupWindow = window
        setupPlacementToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else { return }
                if app?.bundleIdentifier == SetupWindowPlacement.systemSettingsBundleID {
                    self.moveSetupAsideFromSystemSettings()
                }
            }
        }
        present(window)
    }

    /// Brings the setup window back after a permission prompt closes.
    ///
    /// The prompt belongs to another process. macOS hands activation back to
    /// the previous application, which is Pipit while a window keeps it in the
    /// Dock, so this asks for the front rather than fighting for it.
    private func raiseSetup() {
        guard let window = setupWindow else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// Centres a window on the screen the pointer is on.
    ///
    /// `center()` uses the screen with keyboard focus, which on a Mac with a
    /// second display is wherever the last window was. The person who pressed
    /// a menu bar item, or is looking at a call, is where the pointer is:
    /// both Setup and the permission panel were measured opening on a Sidecar
    /// display while the person looked at the built-in one.
    static func place(_ window: NSWindow) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else {
            window.center()
            return
        }
        if window.screen === screen, window.isVisible { return }
        let size = window.frame.size
        window.setFrameOrigin(
            NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2 + frame.height * 0.06)
        )
    }

    /// Moves the setup window off System Settings when it comes forward.
    ///
    /// Deferred, because the window is not on screen yet when the activation
    /// notification arrives, and a settings window restored from a previous
    /// session moves again after it appears.
    private func moveSetupAsideFromSystemSettings() {
        // System Settings takes a variable time to put a window on screen, and
        // measured just over a second here on a warm launch. Each attempt is a
        // window-list read and a frame comparison, and stops at the first one
        // that finds nothing to do.
        for delay in [0.3, 0.8, 1.5, 2.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let window = self.setupWindow else { return }
                // Nothing is logged when there is nothing to do: this runs four
                // times per activation and the quiet case is the common one.
                guard let obstacle = SetupWindowPlacement.systemSettingsFrame(),
                    window.frame.intersects(obstacle)
                else { return }
                let target = SetupWindowPlacement.frame(
                    for: window.frame.size,
                    avoiding: obstacle,
                    within: SetupWindowPlacement.screen(containing: obstacle)
                )
                guard target != window.frame else { return }
                Log.ui.info(
                    "moving setup \(NSStringFromRect(window.frame), privacy: .public) to \(NSStringFromRect(target), privacy: .public)"
                )
                window.setFrame(target, display: true, animate: true)
            }
        }
    }

    public func closeSetup() {
        if let setupPlacementToken {
            NSWorkspace.shared.notificationCenter.removeObserver(setupPlacementToken)
        }
        setupPlacementToken = nil
        // The observer polls while the window is up, so closing it by any route
        // has to stop that, not only pressing Done.
        setupModel?.end()
        setupWindow?.close()
        setupWindow = nil
        setupModel = nil
        // The grant may have been given in System Settings with Setup
        // closed. One read clears the red icon if it was.
        Task { @MainActor [runtime] in await runtime.recheckPermissions() }
    }

    /// The meetings window: everything ever recorded, and one of them open.
    ///
    /// One window rather than a panel per meeting. The panel only existed for as
    /// long as somebody left it open, so a meeting that scrolled out of the
    /// menu's recent list could only be reached through the Finder, where
    /// nothing can rename a speaker.
    ///
    /// `select` is what a finished recording passes. It never steals focus:
    /// saving a meeting should not pull the user out of what they are doing.
    public func showMeetings(select meetingID: String? = nil, activating: Bool = true) {
        let model = meetingsModel ?? MeetingsWindowModel(runtime: runtime)
        model.onOpenSettings = { [weak self] in self?.showSettings() }
        meetingsModel = model
        let window =
            meetingsWindow
            ?? {
                let created = Self.makeMeetingsWindow(content: MeetingsWindowView(model: model))
                meetingsWindow = created
                installFindShortcut(for: created)
                return created
            }()
        // Reloaded on every open, because meetings recorded since the last one
        // are not in the list this window is holding.
        present(window, activating: activating)
        Task { @MainActor in
            // After the window's first frame, so it appears at once.
            try? await Task.sleep(for: .milliseconds(1))
            model.showLastList(opening: meetingID)
            await model.reload()
            if let meetingID { model.show(meetingID: meetingID) }
        }
    }

    /// Command-F on the Transcript tab searches the transcript,
    /// Option-Command-F goes to the sidebar's search, and Space on any tab
    /// plays and pauses the recording.
    ///
    /// A key monitor rather than the Edit menu's key equivalents alone: the
    /// sidebar's search field is the window's first responder, and it took
    /// the keystroke as typing before any equivalent was consulted. With no
    /// meeting open, or on another tab, Command-F falls through to the sidebar
    /// as before.
    private func installFindShortcut(for window: NSWindow) {
        findMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, window.isKeyWindow, let model = meetingsModel else { return event }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch Self.findShortcut(for: event) {
            case .searchMeetings:
                searchMeetings()
                return nil
            case .findInTranscript where model.tab == .transcript && model.detail != nil:
                findInTranscript()
                return nil
            default: break
            }
            guard let detail = model.detail else { return event }
            if Self.isPlayPause(event, modifiers: modifiers, in: window), detail.playback.hasAudio {
                detail.playback.toggle()
                return nil
            }
            // I and O set the trim's start and end at the playhead, as in
            // Final Cut, under the same rule as Space: not while typing.
            if detail.trimDraft != nil, let edge = Self.trimEdge(for: event, modifiers: modifiers, in: window) {
                detail.moveTrimEdge(edge, to: detail.playback.position)
                return nil
            }
            guard model.tab == .transcript else { return event }
            // Escape closes the strip wherever focus is. The strip's own
            // cancel button never saw the key while the sidebar field held it.
            let escape: UInt16 = 53
            if event.keyCode == escape,
                modifiers.isDisjoint(with: [.command, .option, .control, .shift]),
                detail.navigation != nil || detail.isSearching
            {
                detail.endNavigation()
                return nil
            }
            return event
        }
    }

    /// Space plays and pauses the open meeting, except where it is typing.
    ///
    /// The sidebar's search field holds focus whenever nothing else does, so
    /// an empty single-line field gives the key up: a leading space searches
    /// for nothing. A field with text in it, and the notes editor, keep it.
    private static func isPlayPause(
        _ event: NSEvent, modifiers: NSEvent.ModifierFlags, in window: NSWindow
    ) -> Bool {
        let space: UInt16 = 49
        guard event.keyCode == space, modifiers.isDisjoint(with: [.command, .option, .control, .shift])
        else { return false }
        if let text = window.firstResponder as? NSTextView, text.isEditable {
            return text.isFieldEditor && text.string.isEmpty
        }
        return true
    }

    /// The trim edge a plain I or O moves, unless focus is somewhere typing.
    private static func trimEdge(
        for event: NSEvent, modifiers: NSEvent.ModifierFlags, in window: NSWindow
    ) -> MeetingReviewModel.TrimEdge? {
        guard modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return nil }
        if let text = window.firstResponder as? NSTextView, text.isEditable,
            !(text.isFieldEditor && text.string.isEmpty)
        {
            return nil
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "i": return .start
        case "o": return .end
        default: return nil
        }
    }

    /// Where a finished recording lands.
    public func showReview(meetingID: String) {
        showMeetings(select: meetingID, activating: false)
    }

    /// Asks whether to keep a recording of an application Pipit does not
    /// recognise.
    ///
    /// The notification carries the same question, and macOS refuses to deliver
    /// notifications at all under an ad-hoc signature, so the recording would
    /// otherwise run with nothing on screen to say it had started.
    public func showProvisionalPrompt(_ prompt: ProvisionalPrompt) {
        if provisionalPromptID == prompt.id, let window = provisionalWindow {
            present(window, activating: false, holdsDockPresence: false)
            return
        }
        closeProvisionalPrompt()
        let window = makeWindow(
            title: "Is this a meeting?",
            size: NSSize(width: 420, height: 200),
            content: ProvisionalPromptView(
                prompt: prompt,
                onKeep: { [weak self] in
                    self?.runtime.resolveProvisional(keep: true)
                    self?.closeProvisionalPrompt()
                },
                onDiscard: { [weak self] in
                    self?.runtime.resolveProvisional(keep: false)
                    self?.closeProvisionalPrompt()
                },
                onNever: { [weak self] in
                    self?.runtime.neverRecord(applicationBundleID: prompt.applicationBundleID)
                    self?.runtime.resolveProvisional(keep: false)
                    self?.closeProvisionalPrompt()
                }
            )
        )
        window.level = .floating
        provisionalWindow = window
        provisionalPromptID = prompt.id
        present(window, activating: false, holdsDockPresence: false)
    }

    /// Says, in front of everything, that a recording was refused or is
    /// missing its call audio for want of a grant.
    ///
    /// Floating and on every space, ordered front without waiting for
    /// activation: the person pressed Start Recording, or a call was
    /// detected, and the reaction has to be where they are looking. Setup
    /// itself stays at the normal level (see `showSetup`), so the macOS
    /// permission prompts it triggers are never covered.
    public func showPermissionNotice(_ notice: PermissionNotice) {
        // Already up for this problem: the reaction to a second press is the
        // panel coming forward, not a new one appearing over the old.
        if permissionNoticeID == notice.id, let window = permissionWindow {
            Self.place(window)
            present(window, activating: true, holdsDockPresence: false)
            window.orderFrontRegardless()
            return
        }
        closePermissionNotice()
        let model = PermissionNoticeModel(runtime: runtime, notice: notice)
        let size =
            notice.single.map { $0.acceptsDroppedApplication }
                == true ? NSSize(width: 520, height: 470) : NSSize(width: 460, height: 220)
        let window = makeWindow(
            title: notice.title,
            size: size,
            content: PermissionNoticeView(
                model: model,
                onOpenSetup: { [weak self] in
                    self?.runtime.dismissPermissionNotice()
                    self?.closePermissionNotice()
                    self?.showSetup(landingOn: notice.missing.first)
                },
                onDismiss: { [weak self] in
                    self?.runtime.dismissPermissionNotice()
                    self?.closePermissionNotice()
                },
                onResolved: { [weak self] in self?.closePermissionNotice() }
            )
        )
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // The panel polls permissions while it is up, and every change of
        // state made the hosting controller resize the window to the view's
        // ideal height, which is unbounded: measured at 1825 points, with the
        // buttons off the bottom of the screen. The size is fixed here and
        // the host is told not to touch it.
        if let host = window.contentViewController as? NSHostingController<AnyView> {
            host.sizingOptions = []
        }
        window.setContentSize(size)
        window.contentMinSize = size
        window.contentMaxSize = size
        model.onNeedsFocus = { [weak window] in
            guard let window else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        }
        permissionWindow = window
        permissionNoticeModel = model
        permissionNoticeID = notice.id
        Self.place(window)
        present(window, activating: true, holdsDockPresence: false)
        window.orderFrontRegardless()
    }

    public func closePermissionNotice() {
        permissionNoticeModel?.end()
        permissionWindow?.close()
        permissionWindow = nil
        permissionNoticeModel = nil
        permissionNoticeID = nil
    }

    public func closeProvisionalPrompt() {
        provisionalWindow?.close()
        provisionalWindow = nil
        provisionalPromptID = nil
    }

    /// The meetings window: a system split view whose detail puts the tabs and
    /// the meeting's commands in the window's toolbar.
    static func makeMeetingsWindow(
        content: some View, autosaveName: String = "PipitMeetings"
    ) -> NSWindow {
        makeSplitWindow(
            title: "Meetings", size: NSSize(width: 1_120, height: 720), content: content,
            autosaveName: autosaveName
        )
    }

    /// A window built around a system split view, the way the Meetings,
    /// People, Settings and Setup windows are: the sidebar floats inside the
    /// frame with the window buttons on it, and the window's toolbar runs
    /// along the top of the detail.
    ///
    /// SwiftUI manages the toolbar only. Left to manage the title as well, it
    /// drew "Meetings" over the tabs despite the hidden title. The sidebar
    /// reaches the top only while the detail puts an item in the toolbar;
    /// without one the window buttons sit on a strip of their own above it.
    ///
    /// The style is set before the saved frame is restored. Set after, the
    /// change kept the restored frame's content size and moved the window down
    /// by a title bar on every launch.
    static func makeSplitWindow(
        title: String, size: NSSize, content: some View, autosaveName: String? = nil
    ) -> NSWindow {
        let controller = NSHostingController(rootView: AnyView(content))
        controller.sceneBridgingOptions = [.toolbars]
        let window: NSWindow
        if #available(macOS 26.0, *) {
            window = SmallCornerWindow(contentViewController: controller)
        } else {
            window = NSWindow(contentViewController: controller)
        }
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titleVisibility = .hidden
        if #available(macOS 26.0, *) {
            // Otherwise the toolbar strip keeps the titlebar's grey over the
            // detail pane, a band across the top that the pane's background
            // does not reach. macOS 26 blurs content scrolled under the
            // toolbar itself; earlier versions need the titlebar to do it.
            window.titlebarAppearsTransparent = true
        }
        window.toolbarStyle = .unified
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.center()
        if let autosaveName { window.setFrameAutosaveName(autosaveName) }
        return window
    }

    /// Lets the hidden Meetings window go once the system asks for memory back.
    private func watchMemoryPressure() {
        guard memoryPressure == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.releaseHiddenMeetingsWindow() }
        }
        source.resume()
        memoryPressure = source
    }

    func releaseHiddenMeetingsWindow() {
        guard let window = meetingsWindow, !openWindows.contains(ObjectIdentifier(window)) else { return }
        meetingsModel?.end()
        meetingsWindow = nil
        meetingsModel = nil
        if let findMonitor { NSEvent.removeMonitor(findMonitor) }
        findMonitor = nil
    }

    private func makeWindow(title: String, size: NSSize, content: some View) -> NSWindow {
        let controller = NSHostingController(rootView: AnyView(content))
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    /// Shows a window, and with it the Dock icon that keeps the window
    /// reachable.
    ///
    /// `holdsDockPresence` is false only for the keep-or-discard prompt, which
    /// sits at the floating level and is answered where it stands.
    private func present(
        _ window: NSWindow, activating: Bool = true, holdsDockPresence: Bool = true
    ) {
        // Before activating, not after. A policy raised while the application is
        // already inactive does not bring it back: measured, an inactive
        // application stayed inactive across the change.
        if holdsDockPresence { hold(window) }
        window.hideIfNobodyCanSeeIt()
        if activating {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            // Saving a meeting should not pull the user out of what they are doing.
            window.orderFrontRegardless()
        }
    }

    /// Counts a window as open until it closes.
    private func hold(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        if openWindows.insert(key).inserted {
            closeTokens[key] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.release(key) }
            }
        }
        refreshDockPresence()
    }

    private func release(_ key: ObjectIdentifier) {
        openWindows.remove(key)
        if let token = closeTokens.removeValue(forKey: key) {
            NotificationCenter.default.removeObserver(token)
        }
        refreshDockPresence()
        // After the close finishes, not during its notification.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.discardClosedWindow(key) }
        }
    }

    /// Lets a closed window and its model go, so Pipit returns to its small
    /// idle footprint once the person is done with them.
    ///
    /// A window kept for reuse keeps its whole view tree, its layers and
    /// whatever it last loaded. Each of these windows reloads its contents on
    /// every open anyway, and its frame is saved under its autosave name, so
    /// building it again on the next open loses nothing the person sees.
    ///
    /// Except the Meetings window, which is kept hidden. Building it again and
    /// drawing the open meeting took a third of a second on every open, with
    /// the meeting arriving after the list; kept, it comes back as it was in
    /// one frame. Measured, keeping it costs about fifteen megabytes once it
    /// has been used, because what the allocator keeps after a close is most
    /// of what the window held. Its search index, which holds every transcript,
    /// is dropped on close, and the whole window goes when memory runs short.
    private func discardClosedWindow(_ key: ObjectIdentifier) {
        // Reopened before this ran.
        guard !openWindows.contains(key) else { return }
        func matches(_ window: NSWindow?) -> Bool { window.map { ObjectIdentifier($0) == key } ?? false }
        if matches(meetingsWindow) {
            watchMemoryPressure()
        } else if matches(settingsWindow) {
            settingsWindow = nil
            settingsModel = nil
        } else if matches(peopleWindow) {
            // A note saves a beat after typing stops, through a timer that
            // holds the model weakly. Saved here, holding it, so a note typed
            // just before the window closed is not lost with the model.
            if let peopleModel { Task { @MainActor in await peopleModel.flushNotes() } }
            peopleWindow = nil
            peopleModel = nil
        } else if matches(aboutWindow) {
            aboutWindow = nil
        }
    }

    /// Whether a window Pipit has to stay reachable behind is on screen.
    public var hasOpenWindow: Bool { !openWindows.isEmpty }

    /// Applies the policy the setting and the open windows ask for. Called at
    /// launch, on every settings change, and whenever a window opens or closes.
    public func refreshDockPresence() {
        applyPolicy(
            DockPresence.policy(
                showsDockIcon: runtime.settings.showsDockIcon, hasOpenWindow: hasOpenWindow
            )
        )
    }
}

/// The keep-or-discard question for an unrecognised call.
/// The panel's live state: which grants are still missing, polled while it
/// is up so a grant given in System Settings closes it on its own.
@MainActor
@Observable
public final class PermissionNoticeModel {
    public let notice: PermissionNotice
    public var statuses: [PermissionStatus] = []
    @ObservationIgnored public let runtime: PipitRuntime
    @ObservationIgnored private let observer = PermissionObserver()
    /// Called when a prompt has closed and focus went back to whatever was in
    /// front of Pipit before it opened.
    @ObservationIgnored public var onNeedsFocus: (() -> Void)?

    public init(runtime: PipitRuntime, notice: PermissionNotice) {
        self.runtime = runtime
        self.notice = notice
    }

    public var isResolved: Bool { runtime.status.permissionNotice == nil }

    public func status(for kind: PermissionKind) -> PermissionStatus {
        statuses.first { $0.kind == kind } ?? PermissionStatus(kind: kind, state: .notDetermined)
    }

    public func begin() async {
        statuses = await runtime.permissions.allStatuses()
        runtime.permissionsDidChange(statuses)
        observer.start { [weak self] statuses in
            guard let self else { return }
            self.statuses = statuses
            self.runtime.permissionsDidChange(statuses)
        }
    }

    public func end() {
        observer.stop()
    }

    /// The same move as Setup's permission step: one call raises the prompt
    /// for a prompt permission, and puts Pipit into the list then opens the
    /// pane for a list permission.
    public func request(_ kind: PermissionKind) async {
        let status = await runtime.permissions.request(kind)
        statuses = await runtime.permissions.allStatuses()
        runtime.permissionsDidChange(statuses)
        if !status.isUsable, !kind.isGrantedByPrompt {
            runtime.permissions.openSettings(for: kind)
        } else if !status.isUsable {
            onNeedsFocus?()
        }
        Log.ui.info(
            "panel requested \(kind.rawValue, privacy: .public): now \(status.state.rawValue, privacy: .public)"
        )
    }

    public func actionLabel(for kind: PermissionKind) -> String {
        if kind.isGrantedByPrompt, status(for: kind).state == .notDetermined {
            return "Allow \(kind.title)"
        }
        return "Open System Settings…"
    }
}

struct PermissionNoticeView: View {
    let model: PermissionNoticeModel
    let onOpenSetup: () -> Void
    let onDismiss: () -> Void
    let onResolved: () -> Void

    private var notice: PermissionNotice { model.notice }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                // The same red bird as the menu bar, so the panel reads as
                // Pipit's at a glance and not as a system alert.
                if let bird = MenuBarController.attentionImage(height: 40) {
                    Image(nsImage: bird)
                        .accessibilityLabel("Pipit needs attention")
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(.red)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(notice.title).font(.headline)
                    Text(notice.body).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let kind = notice.single, kind.acceptsDroppedApplication {
                SettingsPaneIllustration(kind: kind)
                    .frame(maxWidth: 440)
                if let advice = model.status(for: kind).advice,
                    model.status(for: kind).state != .notDetermined
                {
                    Label(advice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            HStack {
                if let kind = notice.single, kind.acceptsDroppedApplication { AppDragChip() }
                Spacer()
                Button(notice.recordingContinues ? "Keep Recording" : "Not Now") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
                if let kind = notice.single {
                    Button(model.actionLabel(for: kind)) { Task { await model.request(kind) } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Open Setup") { onOpenSetup() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await model.begin() }
        .onDisappear { model.end() }
        .onChange(of: model.isResolved) { _, resolved in
            if resolved { onResolved() }
        }
    }
}

struct ProvisionalPromptView: View {
    let prompt: ProvisionalPrompt
    let onKeep: () -> Void
    let onDiscard: () -> Void
    let onNever: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pipit is recording \(prompt.applicationName)")
                .font(.headline)
            Text("Looks like a call.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let title = prompt.title {
                Text(title).font(.callout)
            }
            Spacer()
            HStack {
                Button("Never Record This App") { onNever() }
                Spacer()
                Button("Discard") { onDiscard() }
                Button("Keep Recording") { onKeep() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A window with the corner macOS 26 gives a window without a toolbar.
///
/// macOS 26 rounds a window with a toolbar much more than one without, so the
/// split-view windows looked rounder than the other windows beside them.
/// AppKit reads the radius from the private `_cornerRadius`; a release that
/// stops reading it draws the system's corner, and nothing else changes.
@available(macOS 26.0, *)
final class SmallCornerWindow: NSWindow {
    /// The radius macOS 26 draws on a window without a toolbar, matched by
    /// measuring the two side by side.
    static let cornerRadius: CGFloat = 16

    @objc(_cornerRadius) private var smallCornerRadius: CGFloat { Self.cornerRadius }
}

extension NSWindow {
    /// Keeps a window out of sight in a process that may not be activated.
    ///
    /// Pipit itself runs as a regular or accessory application. The test suite
    /// runs Pipit's windows in a process set to `.prohibited`, and a window it
    /// ordered in sat on top of whatever the person was using while the suite
    /// ran. The window is still ordered in, so it lays out and its views load,
    /// but it is transparent and lets clicks through.
    func hideIfNobodyCanSeeIt() {
        guard NSApp.activationPolicy() == .prohibited else { return }
        alphaValue = 0
        ignoresMouseEvents = true
        animationBehavior = .none
    }
}

// MARK: - the meetings window's two searches

extension WindowManager {
    /// The meetings window's two searches, by their keys.
    enum FindShortcut: Equatable {
        /// Command-F: the open transcript.
        case findInTranscript
        /// Option-Command-F: the sidebar's search field.
        case searchMeetings
    }

    /// Which search a key press asks for, if either.
    /// Caps Lock is left out of the comparison: it is a modifier flag too,
    /// and with it on neither key was recognised.
    static func findShortcut(for event: NSEvent) -> FindShortcut? {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.charactersIgnoringModifiers?.lowercased() == "f" else { return nil }
        switch modifiers {
        case .command: return .findInTranscript
        case [.command, .option]: return .searchMeetings
        default: return nil
        }
    }

    /// Whether Edit > Find > Find in Transcript has a transcript to search:
    /// the meetings window is in front with a meeting's transcript showing.
    var canFindInTranscript: Bool {
        guard meetingsWindow?.isKeyWindow == true, let model = meetingsModel, let detail = model.detail
        else { return false }
        return model.tab == .transcript && !detail.combinedLines.isEmpty
    }

    /// Whether Edit > Find > Search Meetings has a search field to go to.
    var canSearchMeetings: Bool { meetingsWindow?.isKeyWindow == true && meetingsModel != nil }

    /// Opens the find strip over the open transcript (Command-F).
    func findInTranscript() {
        guard canFindInTranscript else { return }
        meetingsModel?.detail?.beginSearch()
    }

    /// Puts the keys in the sidebar's search field (Option-Command-F).
    func searchMeetings() {
        guard canSearchMeetings else { return }
        meetingsModel?.focusSearchField()
    }
}
