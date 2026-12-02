import AppKit
import OSLog
import WMCore

/// One run of tiling, from start to stop: the model, the windows it moved and the apps it watches.
///
/// `WindowEngine` has one or none, so "is tiling on" and "what does it hold" cannot disagree. Work
/// that was scheduled for a run finds it ended and does nothing. Everything here is used on the
/// engine's queue only, which is why the compiler is told to trust it across threads.
final class TilingRun: @unchecked Sendable {
    private enum Timing {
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
        /// An app that did not answer is left alone for this long, then twice as long after each
        /// further failure, up to the limit: a stopped app must not cost a timeout on every step.
        static let firstRetrySeconds = 0.5
        static let longestRetrySeconds = 5.0
        /// A window that took a larger size changes the layout, which can make another window
        /// refuse its new size. Three rounds settle every case seen; a window that still differs
        /// keeps the size it has.
        static let layoutRounds = 3
    }

    /// Where the run last put a window, or may have put it. When it is not known whether a
    /// move to the corner was made, the record says hidden: an app that did not answer in time
    /// can still make the move later, and giving back a window that is in view does no harm.
    private enum Placement: Equatable {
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
    }

    /// One window the run has moved, from the first move until the window closes. The only
    /// record of it, so no window can be in the layout and missing from the list to give back.
    private struct Tracked {
        let window: AccessibleWindow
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
    }

    private struct Watched {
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

    /// The windows of one app, sorted by what tiling does with them.
    private struct Listing {
        /// Every window the app lists on this desktop.
        let present: Set<WindowID>
        let tileable: [AccessibleWindow]
        /// Listed windows currently in macOS native full screen (`AXFullScreen == true`).
        let fullScreen: Set<WindowID>

        init(of application: AccessibleApplication) throws(AccessibilityFailure) {
            let listed = try application.windows()
            present = Set(listed.map(\.id))
            guard try !application.isHidden() else {
                tileable = []
                fullScreen = []
                return
            }
            var tileable: [AccessibleWindow] = []
            var fullScreen: Set<WindowID> = []
            for window in listed {
                do {
                    if try window.isTileable() {
                        tileable.append(window)
                    } else if try window.isFullScreen() {
                        fullScreen.insert(window.id)
                    }
                } catch .stalled {
                    throw .stalled
                } catch {
                    // A window that closed while it was read, or one that reports nothing usable.
                    continue
                }
            }
            self.tileable = tileable
            self.fullScreen = fullScreen
        }
    }

    private let queue: DispatchQueue
    private let logger: Logger
    /// Called when an app refused a message for want of the permission. The engine decides.
    private let onPermissionDoubt: @Sendable () -> Void
    /// Called whenever the active grid cell or zoom depth changes so UI indicators stay live.
    private let onWorkspaceChange: @Sendable (WorkspaceSummary) -> Void
    private var configuration: WindowEngine.Configuration
    private var state: WMState
    private var tracked: [WindowID: Tracked] = [:]
    private var applications: [pid_t: Watched] = [:]
    /// Processes awaiting a debounced reconcile; value is true when a focus notification arrived.
    private var pendingReconcile: [pid_t: Bool] = [:]
    private var pendingSettle: Set<pid_t> = []
    private var focusTracker = FocusTracker()
    private var lastPublishedSummary: WorkspaceSummary?
    /// True between sleep and wake notifications so transient display drops and silent apps do
    /// not disturb the workspace layout.
    private var isSleeping = false
    private var pendingDisplayUpdate: Display?
    private var wakeGeneration: UInt64 = 0
    private var spaceChangeGeneration: UInt64 = 0
    /// False from the moment the run ends; scheduled work and late news then do nothing.
    private var isOn = true

    var windowCount: Int {
        tracked.count
    }

    var currentDisplay: Display {
        configuration.display
    }

    init(
        _ configuration: WindowEngine.Configuration,
        queue: DispatchQueue,
        logger: Logger,
        onPermissionDoubt: @escaping @Sendable () -> Void,
        onWorkspaceChange: @escaping @Sendable (WorkspaceSummary) -> Void
    ) {
        self.configuration = configuration
        self.queue = queue
        self.logger = logger
        self.onPermissionDoubt = onPermissionDoubt
        self.onWorkspaceChange = onWorkspaceChange
        state = WMState(displays: configuration.display.screens, gaps: configuration.gaps)
    }

    // MARK: - Start and stop

    func manages(_ application: WindowEngine.Application) -> Bool {
        configuration.manages(application)
    }

    /// Takes the windows of the apps that run now, in one step, so each one moves once, to its
    /// final frame.
    func start(with running: [WindowEngine.Application]) {
        let managed = running.filter(manages)
        managed.forEach(attach)
        reconcile(managed.map(\.processID), initialDiscovery: true)
        logger.info("Window tiling started: applications=\(managed.count, privacy: .public) windows=\(self.tracked.count, privacy: .public)")
    }

    /// Ends the run and asks every window to take its first frame again. The run ends first:
    /// a message that fails on the way, or news that arrives, can then start nothing.
    ///
    /// Hidden windows go first via `StrandedWindows.restore`: they are the ones a user cannot get
    /// back by hand. Native full-screen windows stay in their own Space and are left untouched.
    /// Returns every window that was not given back, hidden or in view, so its first frame is kept
    /// until its app answers again.
    func end() -> [StrandedWindows.Entry] {
        isOn = false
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
        return StrandedWindows.restore(entries, clampTo: configuration.display)
    }

    /// Runs `work` on the queue later, and only while this run is on.
    private func later(_ deadline: DispatchTime, _ work: @escaping @Sendable (TilingRun) -> Void) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, isOn else { return }
            work(self)
        }
    }

    // MARK: - Apps

    /// An app started, was hidden, was shown, or (when `activated` is true) became frontmost.
    func applicationChanged(_ application: WindowEngine.Application, activated: Bool = false) {
        guard manages(application) else { return }
        attach(application)
        guard !isSleeping else { return }
        observe(application.processID)
        reconcile([application.processID], trigger: activated ? .explicit(application.processID) : .passive)
    }

    private func attach(_ application: WindowEngine.Application) {
        let processID = application.processID
        if applications[processID] != nil {
            if let bundleID = application.bundleIdentifier {
                applications[processID]?.bundleIdentifier = bundleID
            }
            return
        }
        let exit = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.detach(processID) }
        exit.resume()
        applications[processID] = Watched(
            application: AccessibleApplication(processID: processID),
            bundleIdentifier: application.bundleIdentifier,
            exit: exit
        )
        observe(processID)
    }

    /// A starting app often does not answer yet; `fail` then schedules the next try.
    private func observe(_ processID: pid_t) {
        guard let watched = applications[processID], watched.observer == nil else { return }
        let handler: ApplicationObserver.Handler = { [weak self, queue] processID, change in
            queue.async { [weak self] in self?.note(change, from: processID) }
        }
        let observer = attempt(processID) { () throws(AccessibilityFailure) in
            try ApplicationObserver(application: watched.application, handler: handler)
        }
        applications[processID]?.observer = observer
    }

    /// The app is gone: its windows leave the layout and the others take the room.
    func detach(_ processID: pid_t) {
        guard isOn, let watched = applications.removeValue(forKey: processID) else { return }
        watched.observer?.invalidate()
        watched.exit.cancel()
        focusTracker.forget(processID: processID)
        step(windows(of: processID).compactMap(drop), raise: false)
        if !isSleeping {
            followSystemFocus(trigger: .passive)
        }
    }

    private func note(_ change: WindowChange, from processID: pid_t) {
        guard isOn, !isSleeping, applications[processID] != nil else { return }
        switch change {
        case .windows, .focus:
            let alreadyScheduled = pendingReconcile[processID] != nil
            pendingReconcile[processID] = (pendingReconcile[processID] ?? false) || change == .focus
            guard !alreadyScheduled else { return }
            later(.now() + Timing.reconcileDelay) { run in
                guard !run.isSleeping, let sawFocus = run.pendingReconcile.removeValue(forKey: processID) else { return }
                run.reconcile([processID], trigger: sawFocus ? .explicit(processID) : .passive)
            }
        case .geometry:
            guard pendingSettle.insert(processID).inserted else { return }
            settleLater(processID)
        }
    }

    private func windows(of processID: pid_t) -> [WindowID] {
        tracked.filter { $0.value.processID == processID }.keys.sorted()
    }

    private func appRule(for processID: pid_t) -> AppRuleAction? {
        configuration.rules.action(forBundleID: applications[processID]?.bundleIdentifier)
    }

    // MARK: - Messages to apps

    private func isAnswering(_ processID: pid_t) -> Bool {
        guard let watched = applications[processID] else { return false }
        return watched.silentUntil.map { $0 <= .now() } ?? true
    }

    /// Sends one message, or a few, to an app. Nil when the app is being left alone or the
    /// message failed; the failure is handled here, once, so no caller can forget a case.
    private func attempt<Value>(_ processID: pid_t, _ body: () throws(AccessibilityFailure) -> Value) -> Value? {
        guard isAnswering(processID) else { return nil }
        do {
            let value = try body()
            applications[processID]?.failures = 0
            return value
        } catch {
            fail(error, processID)
            return nil
        }
    }

    /// `attempt` for a window the run holds.
    private func attempt<Value>(on id: WindowID, _ body: (AccessibleWindow) throws(AccessibilityFailure) -> Value) -> Value? {
        guard let tracked = tracked[id] else { return nil }
        return attempt(tracked.processID) { () throws(AccessibilityFailure) in try body(tracked.window) }
    }

    /// Decides what a failed message means. Whatever ends the run or removes an app is done
    /// later, on the queue: the caller is in the middle of a step, and the windows it still
    /// holds must not change under it.
    private func fail(_ failure: AccessibilityFailure, _ processID: pid_t) {
        switch failure {
        case .stalled:
            let failures = (applications[processID]?.failures ?? 0) + 1
            let wait = min(Timing.firstRetrySeconds * pow(2, Double(failures - 1)), Timing.longestRetrySeconds)
            applications[processID]?.failures = failures
            applications[processID]?.silentUntil = .now() + wait
            logger.notice("Application does not answer: pid=\(processID, privacy: .public) attempt=\(failures, privacy: .public) retryAfterSeconds=\(wait, privacy: .public)")
            later(.now() + wait) { $0.retry(processID) }
        case .denied:
            later(.now()) { $0.onPermissionDoubt() }
        case .gone:
            if kill(processID, 0) == 0 || errno != ESRCH {
                note(.windows, from: processID)
            } else {
                // A process ID with no process behind it sends no exit event.
                later(.now()) { $0.detach(processID) }
            }
        case let .unsupported(code):
            logger.debug("Window refused a message: pid=\(processID, privacy: .public) code=\(code, privacy: .public)")
        }
    }

    /// The app may answer again: look at its windows, and give each one the frame it missed.
    private func retry(_ processID: pid_t) {
        guard !isSleeping, let until = applications[processID]?.silentUntil, until <= .now() else { return }
        applications[processID]?.silentUntil = nil
        observe(processID)
        reconcile([processID])
        guard isAnswering(processID) else { return }
        replace(windows(of: processID))
    }

    // MARK: - Windows

    /// Looks at every app again and gives every window its frame again. For the moments when
    /// apps could not be asked and sent no news: while the screen is locked, the system answers
    /// for no window.
    func refresh() {
        guard isOn, !isSleeping else { return }
        reconcile(applications.keys.sorted())
        replace(tracked.filter { $0.value.placement != .floating && $0.value.placement != .fullScreen }.keys.sorted())
    }

    /// Compares what the run holds with the windows the apps have now, and tells the model the
    /// difference. A window leaves only when it is known why: closed, native full screen, floating
    /// by per-app rule, or no longer a window to tile.
    private func reconcile(
        _ processes: [pid_t],
        trigger: FocusTracker.Trigger = .passive,
        initialDiscovery: Bool = false
    ) {
        guard !isSleeping else { return }
        var inputs: [Input] = []
        var found: [(window: AccessibleWindow, processID: pid_t, frame: Rect)] = []
        for processID in processes {
            reconcileProcess(processID, inputs: &inputs, found: &found)
        }
        // Left to right, then top to bottom: tiling keeps the order the windows already had.
        for (window, processID, frame) in found.sorted(by: { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) }) {
            let first = firstFrame(of: window.id, now: frame)
            // A window that may be at the corner stays on record as hidden until a move brings it in.
            tracked[window.id] = Tracked(window: window, processID: processID, original: first.frame,
                                         knownSize: frame.size,
                                         placement: first.isInPlace ? .tiled(settled: nil) : .hidden)
            _ = attempt(processID) { () throws(AccessibilityFailure) in try applications[processID]?.observer?.watch(window) }
            inputs.append(creationInput(for: window.id, processID: processID, frame: first.isInPlace ? frame : nil, initialDiscovery: initialDiscovery))
        }
        step(inputs, raise: false)
        followSystemFocus(trigger: trigger)
    }

    private func reconcileProcess(
        _ processID: pid_t,
        inputs: inout [Input],
        found: inout [(window: AccessibleWindow, processID: pid_t, frame: Rect)]
    ) {
        guard let watched = applications[processID], let listing = attempt(processID, { () throws(AccessibilityFailure) in
            try Listing(of: watched.application)
        }) else { return }

        if appRule(for: processID) == .float {
            reconcileForcedFloat(processID, listing: listing, inputs: &inputs)
            return
        }
        let tileable = Set(listing.tileable.map(\.id))
        for id in windows(of: processID) where !tileable.contains(id) {
            inputs += reconcileUntiledWindow(id, listing: listing)
        }
        for window in listing.tileable {
            reconcileTileableWindow(window, processID: processID, inputs: &inputs, found: &found)
        }
    }

    private func reconcileForcedFloat(_ processID: pid_t, listing: Listing, inputs: inout [Input]) {
        for id in windows(of: processID) {
            if !listing.present.contains(id), !WindowServer.holds(id) {
                if let input = drop(id) {
                    inputs.append(input)
                }
            } else if tracked[id]?.placement != .floating {
                inputs += float(id)
            }
        }
    }

    private func reconcileUntiledWindow(_ id: WindowID, listing: Listing) -> [Input] {
        if listing.fullScreen.contains(id) {
            return enterFullScreen(id)
        }
        if listing.present.contains(id) {
            return float(id)
        }
        if !WindowServer.holds(id) {
            return drop(id).map { [$0] } ?? []
        }
        // A window moved to a dedicated macOS native full-screen Space disappears from the
        // desktop Space's kAXWindowsAttribute while staying alive in WindowServer; probe its
        // retained AXUIElement directly so remaining siblings reclaim its screen space.
        if tracked[id]?.placement != .fullScreen,
           attempt(on: id, { window throws(AccessibilityFailure) in try window.isFullScreen() }) == true
        {
            return enterFullScreen(id)
        }
        return []
    }

    private func reconcileTileableWindow(
        _ window: AccessibleWindow,
        processID: pid_t,
        inputs: inout [Input],
        found: inout [(window: AccessibleWindow, processID: pid_t, frame: Rect)]
    ) {
        if let known = tracked[window.id] {
            if known.placement == .fullScreen {
                tracked[window.id]?.knownSize = nil
                tracked[window.id]?.placement = .tiled(settled: nil)
                inputs.append(.event(.exitedFullScreen(window.id)))
            } else if known.placement == .floating {
                tracked[window.id]?.knownSize = nil
                tracked[window.id]?.placement = .tiled(settled: nil)
                inputs.append(creationInput(for: window.id, processID: processID, frame: nil, initialDiscovery: false))
            }
        } else if let frame = attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) {
            found.append((window, processID, frame))
        }
    }

    private func creationInput(
        for id: WindowID,
        processID: pid_t,
        frame: Rect?,
        initialDiscovery: Bool
    ) -> Input {
        if case let .workspace(_, coord) = appRule(for: processID) {
            return .event(.createdInWorkspace(id, coord))
        }
        if initialDiscovery,
           configuration.display.monitors.count > 1,
           let frame,
           let coord = state.workspaceCoord(for: configuration.display.displayID(containing: frame))
        {
            return .event(.createdInWorkspace(id, coord))
        }
        return .event(.created(id))
    }

    /// The frame to give a new window back at the end. It is the frame the window has now,
    /// with two exceptions: a window an earlier stop could not restore (hidden or in view) keeps
    /// the frame that run recorded, and any other window found parked at the hiding corner
    /// (SweetMX was killed) gets a place on the screen. `isInPlace` is false when the window may
    /// still sit at the hiding corner.
    private func firstFrame(of id: WindowID, now frame: Rect) -> (frame: Rect, isInPlace: Bool) {
        if let recorded = StrandedWindows.adopt(id) {
            return (recorded.original, !recorded.needsReveal)
        }
        guard configuration.display.hidingCorner.holds(frame, tolerance: AccessibleWindow.frameTolerance) else { return (frame, true) }
        let area = configuration.display.tilingArea
        return (Rect(x: area.x, y: area.y, width: frame.width, height: frame.height), false)
    }

    /// Removes a window from the tiling tree while macOS holds it in native full screen, keeping
    /// its `FullScreenSlot` in `WMState` so exiting full screen returns it to the exact slot.
    private func enterFullScreen(_ id: WindowID) -> [Input] {
        guard let known = tracked[id], known.placement != .fullScreen else { return [] }
        let wasFloating = known.placement == .floating
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .fullScreen
        focusTracker.forget(id)
        return wasFloating ? [] : [.event(.enteredFullScreen(id))]
    }

    /// A window that is still there but not one to tile now leaves the model and stays known.
    /// One that sits at the corner goes back to where it was first: nobody could find it there,
    /// and the model no longer says it is hidden. When that move fails the window stays as it
    /// is, and the next look at its app tries again.
    private func float(_ id: WindowID) -> [Input] {
        guard let known = tracked[id], known.placement != .floating else { return [] }
        if known.placement == .hidden {
            let safeOrigin = configuration.display.clampToVisible(known.original).origin
            guard attempt(on: id, { window throws(AccessibilityFailure) in try window.move(to: safeOrigin) }) != nil else { return [] }
        }
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .floating
        focusTracker.forget(id)
        return [.event(.destroyed(id))]
    }

    /// The window closed. Returns the news for the model, when the model held the window.
    private func drop(_ id: WindowID) -> Input? {
        guard let known = tracked.removeValue(forKey: id) else { return nil }
        applications[known.processID]?.observer?.forget(id)
        focusTracker.forget(id)
        return known.placement == .floating ? nil : .event(.destroyed(id))
    }

    // MARK: - The model

    /// Sends inputs through the model and applies what comes back.
    ///
    /// `raise` is true only for a command. After a passive event the system has already chosen where
    /// the keyboard goes, and the model follows it; raising a window then would take the keyboard
    /// away from whatever the user is typing in.
    private func step(_ inputs: [Input], raise: Bool) {
        var inputs = inputs
        var round = 0
        while !inputs.isEmpty, round < Timing.layoutRounds {
            round += 1
            let current = state
            var next = current
            var reportedFocus: WindowID?
            for input in inputs {
                next = reduce(next, input).state
                if case let .event(.focused(window)) = input {
                    reportedFocus = window
                }
            }
            state = next
            // One difference for the whole batch, so a window moves once and not once per input.
            let previousPresentation = Presentation(of: current)
            let nextPresentation = Presentation(of: next)
            let effects = previousPresentation.effects(to: nextPresentation, reportedFocus: reportedFocus)
            inputs = apply(effects, raise: raise, outgoingFocus: previousPresentation.focus)
            if raise, nextPresentation.focus == nil {
                focusTracker.noteEmptyWorkspace(outgoing: windowRef(for: previousPresentation.focus))
            }
        }
        publishCrashRescue()
        publishWorkspaceSummary()
    }

    private func publishCrashRescue() {
        let records = tracked.values.filter { $0.placement == .hidden }.map {
            CrashRescue.WindowRecord(window: $0.window, processID: $0.processID, original: $0.original)
        }
        CrashRescue.remember(records, clampTo: configuration.display)
    }

    private func publishWorkspaceSummary() {
        guard isOn else { return }
        let summary = state.workspaceSummary
        guard summary != lastPublishedSummary else { return }
        lastPublishedSummary = summary
        onWorkspaceChange(summary)
    }

    /// Returns what the windows said back: a window that kept a larger size than it was given
    /// has a smallest size, which the model must know before the layout is right.
    private func apply(_ effects: [Effect], raise: Bool, outgoingFocus: WindowID?) -> [Input] {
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
        tracked[id]?.placement = .tiled(settled: actual)
        return limit(of: id, given: frame, took: actual)
    }

    /// What a placement says about the smallest size of a window; nil when it says nothing new.
    ///
    /// A larger size counts only the second time. Some apps apply a new size a moment late and
    /// answer with the old one; taking that for a limit would keep the window large for good.
    /// So the first time the run only asks again after a pause. A window that takes a frame
    /// below the limit on record proves the record wrong, and the limit comes down.
    private func limit(of id: WindowID, given frame: Rect, took actual: Rect) -> Size? {
        let known = state.minimumSize(of: id)
        let tolerance = AccessibleWindow.frameTolerance
        let wider = actual.width > frame.width + tolerance
        let taller = actual.height > frame.height + tolerance
        guard wider || taller else {
            tracked[id]?.refusedSize = false
            let proven = Size(width: min(known.width, frame.width), height: min(known.height, frame.height))
            return proven == known ? nil : proven
        }
        guard tracked[id]?.refusedSize == true else {
            tracked[id]?.refusedSize = true
            later(.now() + Timing.settleDelay) { $0.replace([id]) }
            return nil
        }
        let limit = Size(width: wider ? actual.width : known.width, height: taller ? actual.height : known.height)
        return limit == known ? nil : limit
    }

    private func hide(_ id: WindowID) {
        let corner = configuration.display.hidingCorner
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
        tracked[id]?.placement = .hidden
        _ = attempt(on: id) { window throws(AccessibilityFailure) in try window.move(to: point) }
    }

    private func focus(_ id: WindowID) -> Bool {
        guard let processID = tracked[id]?.processID,
              attempt(on: id, { window throws(AccessibilityFailure) in try window.raise() }) != nil
        else { return false }
        NSRunningApplication(processIdentifier: processID)?.activate()
        return true
    }

    private func windowRef(for id: WindowID?) -> FocusTracker.WindowRef? {
        guard let id, let processID = tracked[id]?.processID else { return nil }
        return FocusTracker.WindowRef(window: id, processID: processID)
    }

    /// Raises `target` and records the transition in `focusTracker` only when raising succeeded.
    @discardableResult
    private func raiseAndTrack(_ target: WindowID, outgoing: WindowID?) -> Bool {
        guard focus(target), let targetRef = windowRef(for: target) else { return false }
        focusTracker.noteRaised(target: targetRef, outgoing: windowRef(for: outgoing))
        return true
    }

    /// Gives windows the place the model has for them now, whatever they have on the screen.
    private func replace(_ ids: [WindowID]) {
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

    /// The model follows the window that has the keyboard, switching workspaces or widening zoom
    /// when an external activation brings a managed window forward while avoiding bounce-backs
    /// caused by SweetMX's own workspace switches.
    private func followSystemFocus(trigger: FocusTracker.Trigger) {
        let currentFocus = state.grid.currentWorkspace.focusedWindow
        guard let processID = AccessibleApplication.focusedProcess() else { return }
        guard let watched = applications[processID] else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
            return
        }
        let focused = attempt(processID) { () throws(AccessibilityFailure) in try watched.application.focusedWindow() } ?? nil
        guard let focused, let known = tracked[focused], known.placement != .floating, known.placement != .fullScreen else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
            return
        }
        let ref = FocusTracker.WindowRef(window: focused, processID: known.processID)
        guard focusTracker.shouldFollow(
            ref,
            isHidden: known.placement == .hidden,
            currentFocus: currentFocus,
            trigger: trigger
        ) else { return }
        step([.event(.focused(focused))], raise: false)
    }

    // MARK: - Windows the user or an app moved

    private func settleLater(_ processID: pid_t) {
        later(.now() + Timing.settleDelay) { run in
            guard run.pendingSettle.contains(processID) else { return }
            guard !WindowServer.isDragging else {
                run.settleLater(processID)
                return
            }
            run.pendingSettle.remove(processID)
            run.settle(processID)
        }
    }

    /// Puts back every tiled window of an app that is not where the run left it, while detecting
    /// native full-screen enter/exit transitions before attempting any geometry correction.
    private func settle(_ processID: pid_t) {
        guard !isSleeping else { return }
        var moved: [WindowID] = []
        var fullScreenInputs: [Input] = []
        var exitedFullScreen = false
        for id in windows(of: processID) {
            if tracked[id]?.placement == .fullScreen {
                let returned = attempt(on: id) { window throws(AccessibilityFailure) -> Bool in
                    guard try !window.isFullScreen() else { return false }
                    return try window.isTileable()
                }
                if returned == true {
                    exitedFullScreen = true
                }
                continue
            }
            guard case let .tiled(settled) = tracked[id]?.placement else { continue }
            if attempt(on: id, { window throws(AccessibilityFailure) in try window.isFullScreen() }) == true {
                fullScreenInputs += enterFullScreen(id)
                continue
            }
            guard let actual = attempt(on: id, { window throws(AccessibilityFailure) in try window.frame() }) else { continue }
            tracked[id]?.knownSize = actual.size
            if actual != settled {
                moved.append(id)
            }
        }
        if !fullScreenInputs.isEmpty {
            step(fullScreenInputs, raise: false)
        }
        if !moved.isEmpty {
            replace(moved)
        }
        if exitedFullScreen {
            reconcile([processID])
        }
    }

    /// Pauses layout churn while the Mac or its displays sleep so temporary monitor drops never
    /// scramble workspaces or trigger Accessibility timeout cascades.
    func willSleep() {
        guard isOn, !isSleeping else { return }
        isSleeping = true
        wakeGeneration &+= 1
        pendingReconcile.removeAll()
        pendingSettle.removeAll()
        CrashRescue.flushToDisk()
        logger.info("Window tiling paused for sleep: operation=sleep windows=\(self.tracked.count, privacy: .public)")
    }

    /// Resumes layout reconciliation after wake with a brief settle delay so external displays
    /// finish re-enumerating before frames are re-applied.
    func didWake(display: Display?) {
        guard isOn else { return }
        isSleeping = false
        if let display {
            pendingDisplayUpdate = display
        }
        wakeGeneration &+= 1
        let generation = wakeGeneration
        later(.now() + Timing.wakeSettleDelay) { run in
            run.completeWake(generation: generation)
        }
    }

    private func completeWake(generation: UInt64) {
        guard generation == wakeGeneration, !isSleeping else { return }
        if let display = pendingDisplayUpdate {
            pendingDisplayUpdate = nil
            if display != configuration.display {
                applyDisplayUpdate(display)
            }
        }
        reconcile(applications.keys.sorted())
        replace(tracked.filter { $0.value.placement != .floating && $0.value.placement != .fullScreen }.keys.sorted())
        tracked.filter { $0.value.placement == .hidden }.keys.sorted().forEach(hide)
        publishCrashRescue()
        logger.info("Window tiling resumed after wake: operation=wake displays=\(self.configuration.display.monitors.count, privacy: .public) windows=\(self.tracked.count, privacy: .public)")
    }

    /// Reconciles after a macOS Space switch (entering or exiting a native full-screen Space).
    func activeSpaceChanged() {
        guard isOn, !isSleeping else { return }
        spaceChangeGeneration &+= 1
        let generation = spaceChangeGeneration
        later(.now() + Timing.spaceChangeDelay) { run in
            guard run.spaceChangeGeneration == generation, !run.isSleeping else { return }
            run.reconcile(run.applications.keys.sorted())
        }
    }

    func moveTo(_ display: Display) {
        guard isOn else { return }
        if isSleeping {
            pendingDisplayUpdate = display
            return
        }
        applyDisplayUpdate(display)
    }

    private func applyDisplayUpdate(_ display: Display) {
        let previousIDs = Set(configuration.display.monitors.map(\.id))
        let nextIDs = Set(display.monitors.map(\.id))
        configuration.display = display
        StrandedWindows.updateDisplay(display)
        step([.event(.displaysChanged(display.screens))], raise: false)
        // The corner that hides windows may be somewhere else now, and disconnected display
        // windows that became hidden must leave the dead screen immediately.
        tracked.filter { $0.value.placement == .hidden }.keys.sorted().forEach(hide)
        if previousIDs != nextIDs {
            replace(Presentation(of: state).frames.map(\.window))
        }
        publishCrashRescue()
    }

    /// Applies updated gap spacing from a reloaded config to the active layout.
    func setGaps(_ gaps: Gaps) {
        configuration.gaps = gaps
        step([.event(.gapsChanged(gaps))], raise: false)
    }

    /// Applies updated per-app rules from a reloaded config immediately for float/unfloat changes.
    func setRules(_ rules: AppRuleTable) {
        configuration.rules = rules
        guard !isSleeping else { return }
        reconcile(applications.keys.sorted())
    }

    // MARK: - Answers

    func perform(_ command: Command) {
        step([.command(command)], raise: true)
    }

    /// Switches to the workspace holding a live managed window of `processIDs` and focuses it.
    /// Returns `false` when no matching process owns a live, answering, non-floating window or
    /// raising fails, so App Search falls back to launching or activating via NSWorkspace.
    func focusApplication(processIDs: Set<pid_t>) -> Bool {
        guard isOn else { return false }
        let candidates = Set(tracked.compactMap { id, known -> WindowID? in
            guard known.placement != .floating,
                  known.placement != .fullScreen,
                  processIDs.contains(known.processID),
                  isAnswering(known.processID),
                  WindowServer.holds(id)
            else { return nil }
            return id
        })
        guard let target = state.preferredWindow(among: candidates) else { return false }
        let outgoing = state.grid.currentWorkspace.focusedWindow
        if outgoing != target {
            step([.event(.focused(target))], raise: false)
        }
        return raiseAndTrack(target, outgoing: outgoing)
    }

    func report() -> WindowEngine.Snapshot {
        let frames = Presentation(of: state).frameByWindow
        let rows = tracked.sorted { $0.key < $1.key }
            .filter { $0.value.placement != .floating && $0.value.placement != .fullScreen }
            .map { id, known in
                WindowEngine.ManagedWindow(id: id, processID: known.processID, frame: frames[id],
                                           actual: attempt(on: id) { window throws(AccessibilityFailure) in try window.frame() })
            }
        return WindowEngine.Snapshot(
            state: state,
            windows: rows,
            fullScreenWindows: state.fullScreenSlots.keys.sorted()
        )
    }
}

private extension Presentation {
    /// The frame of each window in view, by window.
    var frameByWindow: [WindowID: Rect] {
        Dictionary(frames.map { ($0.window, $0.frame) }) { first, _ in first }
    }
}
