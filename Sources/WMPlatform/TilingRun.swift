import AppKit
import OSLog
import WMCore

/// One run of tiling, from start to stop: the model, the windows it moved and the apps it watches.
///
/// `WindowEngine` has one or none, so "is tiling on" and "what does it hold" cannot disagree. Work
/// that was scheduled for a run finds it ended and does nothing. Everything here is used on the
/// engine's queue only, which is why the compiler is told to trust it across threads.
///
/// Lifecycle/sleep/display coordination lives in `TilingRunLifecycle.swift`, focus following and
/// activation retries live in `TilingRunFocus.swift`, and window discovery / full-screen /
/// geometry reconciliation lives in `TilingRunReconcile.swift`.
final class TilingRun: @unchecked Sendable {
    enum Timing {
        /// Several notifications arrive for one change (a new window also takes the focus), so
        /// the run waits this long and then looks once.
        static let reconcileDelay: DispatchTimeInterval = .milliseconds(10)
        /// A drag sends a notification for each step. The run waits for a pause this long
        /// before it puts the window back, and again while the mouse button is down. An app that
        /// applies a new size late gets the same time before its answer counts as a refusal.
        static let settleDelay: DispatchTimeInterval = .milliseconds(150)
        /// Native full-screen Space animations finish asynchronously; waiting briefly before
        /// reconciling avoids reading a stale `AXFullScreen == true` mid-transition.
        static let spaceChangeDelay: DispatchTimeInterval = .milliseconds(350)
        /// External displays take a moment to handshake after wake; settling once avoids false
        /// disconnect churn while monitors re-enumerate.
        static let wakeSettleDelay: DispatchTimeInterval = .milliseconds(500)
        /// Follow-up audit after display topology changes or wake/unlock so late WindowServer and
        /// AppKit screen-clamping passes never leave tiled windows overlapping or hidden workspaces
        /// visible on screen.
        static let displaySettleDelay: DispatchTimeInterval = .milliseconds(400)
        /// An app that did not answer is left alone for this long, then twice as long after each
        /// further failure, up to the limit: a stopped app must not cost a timeout on every step.
        static let firstRetrySeconds = 0.5
        static let longestRetrySeconds = 5.0
        /// A window that took a larger size changes the layout, which can make another window
        /// refuse its new size. Three rounds settle every case seen; a window that still differs
        /// keeps the size it has.
        static let layoutRounds = 3
        /// Short exponential follow-up intervals (`35 ms`, `70 ms`, `140 ms`) when an explicit app
        /// activation races ahead of macOS updating `kAXFocusedApplicationAttribute` or the app's
        /// focused/main window.
        static let activationRetrySeconds = 0.035
        static let activationRetryLimit = 3
        /// Upper bound on preserving an unresolved explicit activation across stall-backoff
        /// retries so a long-hung process can never hijack focus later.
        static let activationRetryCeilingSeconds = 2.0
        /// Small margin past `FocusTracker.gracePeriod` so post-grace healing always runs after
        /// the arrival deadline has strictly elapsed.
        static let postGraceMargin: DispatchTimeInterval = .milliseconds(5)
        /// Maximum consecutive re-hide attempts for an escaped hidden window before yielding to an
        /// app that persistently constrains its own frame back onto screen, preventing AX spin.
        static let maxConsecutiveRehides = 3
    }

    /// Explicit run lifecycle state so sleep and wake-settling coalesce display updates cleanly
    /// and `ensureActiveUnlocked()` protects every Accessibility-emitting path.
    enum Phase {
        case active
        case sleeping(pendingDisplay: Display?)
        case waking(generation: UInt64, pendingDisplay: Display?)
        case stopped

        var isActive: Bool {
            if case .active = self {
                return true
            }
            return false
        }

        var isStopped: Bool {
            if case .stopped = self {
                return true
            }
            return false
        }

        var pendingDisplay: Display? {
            switch self {
            case let .sleeping(pending), let .waking(_, pending): pending
            case .active, .stopped: nil
            }
        }
    }

    /// Where the run last put a window, or may have put it. When it is not known whether a
    /// move to the corner was made, the record says hidden: an app that did not answer in time
    /// can still make the move later, and giving back a window that is in view does no harm.
    enum Placement: Equatable {
        /// On the screen, in the model's frame. `settled` is the frame the real window had after
        /// the move; a report of the same frame is the run's own move coming back, not the
        /// user's. Nil for a window that has not been moved yet.
        case tiled(settled: Rect?)
        /// At the corner of the display, with one point showing.
        case hidden
        /// Temporarily out of the tiling tree inside a macOS native full-screen Space; never
        /// resized or hidden until it exits full screen and returns to its saved slot.
        case fullScreen
        /// Not in the model now, and where the app or the user left it: minimized, floating by
        /// per-app rule, or its app is hidden. Still known so it gets its first frame back at stop.
        case floating

        /// True while the window belongs to a `WMState` workspace tree (tiled or hidden).
        var isManagedInTree: Bool {
            switch self {
            case .tiled, .hidden: true
            case .floating, .fullScreen: false
            }
        }
    }

    /// One window the run has moved, from the first move until the window closes. The only
    /// record of it, so no window can be in the layout and missing from the list to give back.
    struct Tracked {
        /// Mutable so a retained window reopened with the same `WindowID` refreshes its live
        /// `AXUIElement` handle instead of keeping an invalidated element.
        var window: AccessibleWindow
        let processID: pid_t
        /// The frame before tiling first moved the window.
        let original: Rect
        /// The size the window is last known to have taken, cleared when it floats or fails a
        /// placement so stale dimensions are never used to skip a resize.
        var knownSize: Size?
        var placement: Placement
        /// True after the window kept a larger size than it was given, once. The size counts as
        /// its limit only when it does so again after `Timing.settleDelay`.
        var refusedSize = false
        /// True after a clamped origin already scheduled one follow-up `replace`, bounding retries.
        var retriedOrigin = false
        /// Consecutive re-hide attempts for an escaped `.hidden` window; reset on fresh hides,
        /// verified hiding-corner frames, wakes, and display topology changes.
        var rehideAttempts = 0
    }

    struct Watched {
        let application: AccessibleApplication
        var bundleIdentifier: String?
        /// Fires when the process ends, however it ends. The workspace reports the end of an
        /// app late or, for a helper app, not at all, and the gap must close at once.
        let exit: DispatchSourceProcess
        var observer: ApplicationObserver?
        /// Set while the app does not answer; no message goes to it before this time.
        var silentUntil: DispatchTime?
        var failures = 0
    }

    let queue: DispatchQueue
    let logger: Logger
    let sessionWriter: SessionWriter?
    /// Called when an app refused a message for want of the permission. The engine decides.
    let onPermissionDoubt: @Sendable () -> Void
    /// Called whenever the active grid cell or zoom depth changes so UI indicators stay live.
    let onWorkspaceChange: @Sendable (WorkspaceSummary) -> Void
    var configuration: WindowEngine.Configuration
    var state: WMState
    var tracked: [WindowID: Tracked] = [:]
    var applications: [pid_t: Watched] = [:]
    /// Processes awaiting a debounced reconcile; value is true when a focus notification arrived.
    var pendingReconcile: [pid_t: Bool] = [:]
    var pendingSettle: Set<pid_t> = []
    /// One in-flight explicit app activation waiting for macOS Accessibility focus to settle,
    /// bounded by generation, retry count, and deadline so stale retries cannot steal focus.
    /// Stored as flat scalar fields rather than a nested struct to avoid Swift nominal-type
    /// metadata/value-witness overhead pushing the release binary across an arm64 `__TEXT` page.
    var pendingActivationPID: pid_t?
    var pendingActivationGeneration: UInt64 = 0
    var pendingActivationDeadline = DispatchTime(uptimeNanoseconds: 0)
    var pendingActivationAttempt = 0
    var pendingActivationTimerArmed = false
    /// Coalesced deadline for one post-grace passive focus check after an explicit visible click
    /// was suppressed during an in-flight SweetMX raise transition.
    var postGraceFocusDeadline: DispatchTime?
    var focusTracker = FocusTracker()
    var lastPublishedSummary: WorkspaceSummary?
    var phase: Phase = .active
    /// True while a non-empty persisted session was loaded at startup before any managed window
    /// opened (e.g., right after login), protecting `wm-session.json` from being overwritten with
    /// an empty layout until a window opens or the user issues an explicit command.
    var preservingEmptyStartupSession = false
    /// Set when `start(with:session:)` runs while the screen is locked so initial session replay
    /// and window discovery defer cleanly until unlock. Stored as flat fields alongside
    /// `pendingActivation*` to avoid extra nominal-type metadata in the release binary.
    var deferredInitialStart = false
    /// Validated `wm-session.json` snapshot held until a locked-at-launch run unlocks.
    var pendingInitialSession: WMSessionSnapshot?
    var nextWakeGeneration: UInt64 = 0
    var spaceChangeGeneration: UInt64 = 0
    /// Monotonic token canceling stale post-transition placement audits on sleep or newer updates.
    var displaySettleGeneration: UInt64 = 0

    var windowCount: Int {
        tracked.count
    }

    var currentDisplay: Display {
        configuration.display
    }

    var managedWindowIDs: [WindowID] {
        tracked.filter(\.value.placement.isManagedInTree).keys.sorted()
    }

    init(
        _ configuration: WindowEngine.Configuration,
        queue: DispatchQueue,
        logger: Logger,
        sessionWriter: SessionWriter? = nil,
        onPermissionDoubt: @escaping @Sendable () -> Void,
        onWorkspaceChange: @escaping @Sendable (WorkspaceSummary) -> Void
    ) {
        self.configuration = configuration
        self.queue = queue
        self.logger = logger
        self.sessionWriter = sessionWriter
        self.onPermissionDoubt = onPermissionDoubt
        self.onWorkspaceChange = onWorkspaceChange
        state = WMState(displays: configuration.display.screens, gaps: configuration.gaps)
            ?? WMState(screen: configuration.display.tilingArea, gaps: configuration.gaps)
    }

    // MARK: - Start and stop

    func manages(_ application: WindowEngine.Application) -> Bool {
        configuration.manages(application)
    }

    /// Takes the windows of the apps that run now, in one step, so each one moves once to its
    /// final frame. When `session` is present and valid, replays the persisted layout directly
    /// without flashing windows onto Workspace 1.
    func start(with running: [WindowEngine.Application], session: WMSessionSnapshot? = nil) {
        // Arm empty-session protection before any Accessibility IPC so a screen lock mid-attach or
        // mid-discovery cannot flush an empty 0-window snapshot over `wm-session.json`.
        preservingEmptyStartupSession = session.map { !$0.windows.isEmpty } ?? false
        let managed = running.filter(manages)
        if configuration.isScreenLocked() {
            // Enter `.sleeping` before attaching apps so only process-exit sources register and
            // zero Accessibility observer IPCs run while the lock screen is active.
            deferInitialStart(session: session)
            managed.forEach(attach)
            logger.info("Window tiling deferred while screen is locked: applications=\(managed.count, privacy: .public)")
            return
        }
        managed.forEach(attach)
        beginInitialTiling(
            processes: managed.map(\.processID).sorted(),
            session: session,
            afterUnlock: false
        )
    }

    /// Defers initial replay/discovery into `.sleeping` while protecting any non-empty persisted
    /// session on disk from being overwritten before the user unlocks.
    private func deferInitialStart(session: WMSessionSnapshot?) {
        deferredInitialStart = true
        pendingInitialSession = session
        preservingEmptyStartupSession = session.map { !$0.windows.isEmpty } ?? false
        if case .sleeping = phase {
            return
        }
        phase = .sleeping(pendingDisplay: phase.pendingDisplay)
        clearPendingNotifications()
    }

    /// Runs the shared initial replay-or-reconcile startup pipeline, then rescues any leftover
    /// crash-rescue or stranded windows tiling did not adopt so hidden windows are never flashed
    /// onto screen before replay claims them. Fails closed and re-defers without clobbering
    /// `wm-session.json` if the screen locks mid-startup.
    func beginInitialTiling(
        processes: [pid_t],
        session: WMSessionSnapshot?,
        afterUnlock: Bool
    ) {
        guard ensureActiveUnlocked() else {
            deferInitialStart(session: session)
            return
        }
        let replayed: Bool
        if let session, replayInitialSession(session, processes: processes) {
            replayed = true
        } else {
            guard ensureActiveUnlocked() else {
                deferInitialStart(session: session)
                return
            }
            reconcile(processes)
            guard ensureActiveUnlocked() else {
                if tracked.isEmpty {
                    deferInitialStart(session: session)
                }
                return
            }
            preservingEmptyStartupSession = false
            scheduleSessionSave(immediate: true)
            replayed = false
        }
        guard ensureActiveUnlocked() else { return }
        retryDeferredRescue()
        StrandedWindows.retry(clampTo: configuration.display)
        if afterUnlock {
            schedulePlacementVerification()
        }
        let mode = replayed ? "session" : "fresh"
        let trigger = afterUnlock ? "unlock" : "launch"
        logger.info("Window tiling started: mode=\(mode, privacy: .public) trigger=\(trigger, privacy: .public) applications=\(processes.count, privacy: .public) windows=\(self.tracked.count, privacy: .public)")
    }

    /// Ends the run and asks every window to take its first frame again. The run ends first:
    /// a message that fails on the way, or news that arrives, can then start nothing.
    ///
    /// Flushes `wm-session.json` before restoring windows (preserving every pre-tiling frame in
    /// case restore is interrupted), then updates the saved session after restore while retaining
    /// pre-tiling frames for any stranded or native full-screen window.
    /// Hidden windows go first via `StrandedWindows.restore`: they are the ones a user cannot get
    /// back by hand. Native full-screen windows stay in their own Space and are left untouched.
    /// Returns every window that was not given back, hidden or in view, so its first frame is kept
    /// until its app answers again.
    func end() -> [StrandedWindows.Entry] {
        if let pending = phase.pendingDisplay {
            configuration.display = pending
        }
        flushSession()
        phase = .stopped
        clearPendingNotifications()
        for watched in applications.values {
            watched.observer?.invalidate()
            watched.exit.cancel()
        }
        let entries = tracked.sorted { $0.key < $1.key }.compactMap { _, tracked -> StrandedWindows.Entry? in
            guard tracked.placement != .fullScreen else { return nil }
            return StrandedWindows.Entry(
                window: tracked.window,
                processID: tracked.processID,
                original: tracked.original,
                needsReveal: tracked.placement == .hidden
            )
        }
        let stranded = StrandedWindows.restore(entries, clampTo: configuration.display)
        let fullScreenIDs = Set(tracked.filter { $0.value.placement == .fullScreen }.keys)
        let retainedIDs = Set(stranded.map(\.window.id)).union(fullScreenIDs)
        flushSession(retainedOriginalIDs: retainedIDs)
        return stranded
    }

    /// Runs `work` on the queue later, as long as this run has not stopped.
    func later(_ deadline: DispatchTime, _ work: @escaping @Sendable (TilingRun) -> Void) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !phase.isStopped else { return }
            work(self)
        }
    }

    // MARK: - Model stepping & effects

    /// Sends inputs through the model and applies what comes back.
    ///
    /// `raise` is true only for a command. After a passive event the system has already chosen where
    /// the keyboard goes, and the model follows it; raising a window then would take the keyboard
    /// away from whatever the user is typing in.
    func step(_ inputs: [Input], raise: Bool) {
        let didReceiveInputs = !inputs.isEmpty
        var inputs = inputs
        var round = 0
        while !inputs.isEmpty, round < Timing.layoutRounds {
            round += 1
            let current = state
            var next = current
            var reportedFocus: WindowID?
            var destroyed: Set<WindowID> = []
            for input in inputs {
                next = reduce(next, input).state
                switch input {
                case let .event(.focused(window)):
                    reportedFocus = window
                case let .event(.destroyed(window)):
                    destroyed.insert(window)
                default:
                    break
                }
            }
            state = next
            // One difference for the whole batch, so a window moves once and not once per input.
            let previousPresentation = Presentation(of: current)
            let nextPresentation = Presentation(of: next)
            let effects = previousPresentation.effects(
                to: nextPresentation,
                reportedFocus: reportedFocus,
                invalidated: destroyed
            )
            inputs = apply(effects, raise: raise, outgoingFocus: previousPresentation.focus)
            if raise, nextPresentation.focus == nil {
                focusTracker.noteEmptyWorkspace(outgoing: windowRef(for: previousPresentation.focus))
            }
        }
        publishCrashRescue()
        publishWorkspaceSummary()
        if didReceiveInputs {
            if !tracked.isEmpty {
                preservingEmptyStartupSession = false
            }
            scheduleSessionSave()
        }
    }

    func scheduleSessionSave(immediate: Bool = false) {
        guard !phase.isStopped, !preservingEmptyStartupSession, let sessionWriter else { return }
        sessionWriter.schedule(makeSessionSnapshot(), immediate: immediate)
    }

    func flushSession(retainedOriginalIDs: Set<WindowID>? = nil) {
        guard !preservingEmptyStartupSession, let sessionWriter else { return }
        sessionWriter.flush(makeSessionSnapshot(retainedOriginalIDs: retainedOriginalIDs))
    }

    private func makeSessionSnapshot(retainedOriginalIDs: Set<WindowID>? = nil) -> WMSessionSnapshot {
        let metadata: [SessionWindowMetadata] = state.orderedWindows.compactMap { id in
            guard let known = tracked[id] else { return nil }
            let keepOriginal = retainedOriginalIDs.map { $0.contains(id) } ?? true
            return SessionWindowMetadata(
                windowID: id,
                processID: known.processID,
                bundleIdentifier: applications[known.processID]?.bundleIdentifier,
                originalFrame: keepOriginal ? known.original : nil
            )
        }
        return WMSessionSnapshot.capture(
            from: state,
            windows: metadata,
            bootSessionID: PrivateFileStore.currentBootSessionID
        )
    }

    func publishCrashRescue() {
        let records = tracked.values.filter { $0.placement == .hidden }.map {
            CrashRescue.WindowRecord(window: $0.window, processID: $0.processID, original: $0.original)
        }
        CrashRescue.remember(records, slot: .hidden, clampTo: configuration.display)
    }

    func publishWorkspaceSummary() {
        guard !phase.isStopped else { return }
        let summary = state.workspaceSummary
        guard summary != lastPublishedSummary else { return }
        lastPublishedSummary = summary
        onWorkspaceChange(summary)
    }

    /// Returns what the windows said back: a window that kept a larger size than it was given
    /// has a smallest size, which the model must know before the layout is right.
    func apply(_ effects: [Effect], raise: Bool, outgoingFocus: WindowID?) -> [Input] {
        var limits: [Input] = []
        for effect in effects {
            switch effect {
            case let .hide(window):
                hide(window)
            case let .setFrame(window, frame):
                if let limit = place(window, at: frame) {
                    limits.append(.event(.minimumSize(window, limit)))
                }
            case let .raiseAndFocus(window):
                if raise {
                    raiseAndTrack(window, outgoing: outgoingFocus)
                }
            }
        }
        return limits
    }

    /// A window whose app did not answer keeps its record: one that is still at the corner must
    /// stay known as hidden, or nothing would bring it back at the end.
    private func place(_ id: WindowID, at frame: Rect) -> Size? {
        let knownSize = tracked[id]?.knownSize
        guard let actual = attempt(on: id, { window throws(AccessibilityFailure) in try window.setFrame(frame, knownSize: knownSize) }) else {
            tracked[id]?.knownSize = nil
            return nil
        }
        tracked[id]?.knownSize = actual.size
        // Always record `actual` as the settled frame so permanently clamped windows do not
        // re-trigger infinite 150 ms `settle()` loops or break `crossDisplayMove` translation checks.
        tracked[id]?.placement = .tiled(settled: actual)
        var scheduleRetry = false
        if AccessibleWindow.matchesOrigin(actual, frame.origin) {
            tracked[id]?.retriedOrigin = false
        } else if tracked[id]?.retriedOrigin != true {
            tracked[id]?.retriedOrigin = true
            scheduleRetry = true
        }
        let sizeResult = limit(of: id, given: frame, took: actual)
        if scheduleRetry || sizeResult.needsRetry {
            later(.now() + Timing.settleDelay) { run in
                run.replace([id])
            }
        }
        return sizeResult.limit
    }

    /// What a placement says about the smallest size of a window; nil when it says nothing new.
    ///
    /// A larger size counts only the second time. Some apps apply a new size a moment late and
    /// answer with the old one; taking that for a limit would keep the window large for good.
    /// So the first time the run only asks again after a pause. A window that takes a frame
    /// below the limit on record proves the record wrong, and the limit comes down.
    private func limit(of id: WindowID, given frame: Rect, took actual: Rect) -> (limit: Size?, needsRetry: Bool) {
        let known = state.minimumSize(of: id)
        let tolerance = AccessibleWindow.frameTolerance
        let wider = actual.width > frame.width + tolerance
        let taller = actual.height > frame.height + tolerance
        guard wider || taller else {
            tracked[id]?.refusedSize = false
            let proven = Size(width: min(known.width, frame.width), height: min(known.height, frame.height))
            return (proven == known ? nil : proven, false)
        }
        guard tracked[id]?.refusedSize == true else {
            tracked[id]?.refusedSize = true
            return (nil, true)
        }
        let limit = Size(width: wider ? actual.width : known.width, height: taller ? actual.height : known.height)
        return (limit == known ? nil : limit, false)
    }

    func hide(_ id: WindowID) {
        let corner = configuration.display.hidingCorner(for: state.displayID(of: id))
        let width: Double
        if corner.edge == .left {
            // Left-edge hiding depends on the window's exact width: overestimating by even 2 pt
            // puts the whole window off-screen and makes macOS snap it back into view.
            if let liveSize = attempt(on: id, { window throws(AccessibilityFailure) in try window.size() }) {
                tracked[id]?.knownSize = liveSize
                width = liveSize.width
            } else {
                width = tracked[id]?.knownSize?.width ?? tracked[id]?.original.width ?? 0
            }
        } else {
            width = 0
        }
        let point = corner.origin(forWindowWidth: width)
        // Before the message, because its result may never be known: an app that does not
        // answer in time can still make the move later.
        let wasHidden = tracked[id]?.placement == .hidden
        tracked[id]?.placement = .hidden
        tracked[id]?.retriedOrigin = false
        if !wasHidden {
            tracked[id]?.rehideAttempts = 0
        }
        _ = attempt(on: id) { window throws(AccessibilityFailure) in try window.move(to: point) }
    }

    func focus(_ id: WindowID) -> Bool {
        guard let processID = tracked[id]?.processID,
              attempt(on: id, { window throws(AccessibilityFailure) in try window.raise() }) != nil
        else { return false }
        if NSRunningApplication(processIdentifier: processID)?.activate() != true,
           let application = applications[processID]?.application
        {
            _ = attempt(processID) { () throws(AccessibilityFailure) in
                try application.activate()
            }
        }
        return true
    }

    func windowRef(for id: WindowID?) -> FocusTracker.WindowRef? {
        guard let id, let processID = tracked[id]?.processID else { return nil }
        return FocusTracker.WindowRef(window: id, processID: processID)
    }

    /// Raises `target` and records the transition in `focusTracker` only when raising succeeded.
    @discardableResult
    func raiseAndTrack(
        _ target: WindowID,
        outgoing: WindowID?,
        awaitingArrival: Bool = true
    ) -> Bool {
        guard focus(target), let targetRef = windowRef(for: target) else { return false }
        focusTracker.noteRaised(
            target: targetRef,
            outgoing: windowRef(for: outgoing),
            awaitingArrival: awaitingArrival
        )
        return true
    }

    /// Gives windows the place the model has for them now, whatever they have on the screen.
    func replace(_ ids: [WindowID]) {
        guard !ids.isEmpty, ensureActiveUnlocked() else { return }
        let presentation = Presentation(of: state)
        let frames = presentation.frameByWindow
        let hidden = Set(presentation.hidden)
        let effects = ids.compactMap { id -> Effect? in
            if let frame = frames[id] {
                return .setFrame(id, frame)
            }
            return hidden.contains(id) ? .hide(id) : nil
        }
        step(apply(effects, raise: false, outgoingFocus: nil), raise: false)
    }

    func report() -> WindowEngine.Snapshot {
        let frames = Presentation(of: state).frameByWindow
        let rows = tracked.sorted { $0.key < $1.key }
            .filter(\.value.placement.isManagedInTree)
            .map { id, known in
                WindowEngine.ManagedWindow(id: id, processID: known.processID, frame: frames[id],
                                           actual: attempt(on: id) { window throws(AccessibilityFailure) in try window.frame() })
            }
        return WindowEngine.Snapshot(state: state, windows: rows)
    }
}

extension Presentation {
    /// The frame of each window in view, by window.
    var frameByWindow: [WindowID: Rect] {
        Dictionary(frames.map { ($0.window, $0.frame) }) { first, _ in first }
    }
}
