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
        /// Not in the model now, and where the app or the user left it: minimized, full screen,
        /// or its app is hidden. It is still known, so it returns to the layout later and gets
        /// its first frame back at the end.
        case floating
    }

    /// One window the run has moved, from the first move until the window closes. The only
    /// record of it, so no window can be in the layout and missing from the list to give back.
    private struct Tracked {
        let window: AccessibleWindow
        let processID: pid_t
        /// The frame before tiling first moved the window.
        let original: Rect
        /// The size the window last took. Used to skip redundant resizes on move-only updates and
        /// to place the right edge of a window hidden off a left display edge.
        var lastSize: Size
        var placement: Placement
        /// True after the window kept a larger size than it was given, once. The size counts as
        /// its limit only when it does so again after `Timing.settleDelay`.
        var refusedSize = false

        var originalOrigin: Point {
            Point(x: original.x, y: original.y)
        }
    }

    private struct Watched {
        let application: AccessibleApplication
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

        init(of application: AccessibleApplication) throws(AccessibilityFailure) {
            let listed = try application.windows()
            present = Set(listed.map(\.id))
            guard try !application.isHidden() else {
                tileable = []
                return
            }
            var tileable: [AccessibleWindow] = []
            for window in listed {
                do {
                    if try window.isTileable() {
                        tileable.append(window)
                    }
                } catch .stalled {
                    throw .stalled
                } catch {
                    // A window that closed while it was read, or one that reports nothing usable.
                    continue
                }
            }
            self.tileable = tileable
        }
    }

    private let queue: DispatchQueue
    private let logger: Logger
    /// Called when an app refused a message for want of the permission. The engine decides.
    private let onPermissionDoubt: @Sendable () -> Void
    private var configuration: WindowEngine.Configuration
    private var state: WMState
    private var tracked: [WindowID: Tracked] = [:]
    private var applications: [pid_t: Watched] = [:]
    private var pendingReconcile: Set<pid_t> = []
    private var pendingSettle: Set<pid_t> = []
    /// False from the moment the run ends; scheduled work and late news then do nothing.
    private var isOn = true

    var windowCount: Int {
        tracked.count
    }

    init(_ configuration: WindowEngine.Configuration, queue: DispatchQueue, logger: Logger, onPermissionDoubt: @escaping @Sendable () -> Void) {
        self.configuration = configuration
        self.queue = queue
        self.logger = logger
        self.onPermissionDoubt = onPermissionDoubt
        state = WMState(screen: configuration.display.tilingArea, gaps: configuration.gaps)
    }

    // MARK: - Start and stop

    func manages(_ application: WindowEngine.Application) -> Bool {
        guard application.processID != configuration.ownProcessID else { return false }
        return configuration.scope?.contains(application.processID) ?? application.isRegular
    }

    /// Takes the windows of the apps that run now, in one step, so each one moves once, to its
    /// final frame.
    func start(with running: [WindowEngine.Application]) {
        let processes = running.filter(manages).map(\.processID)
        processes.forEach(attach)
        reconcile(processes)
        logger.info("Window tiling started: applications=\(processes.count, privacy: .public) windows=\(self.tracked.count, privacy: .public)")
    }

    /// Ends the run and asks every window to take its first frame again. The run ends first:
    /// a message that fails on the way, or news that arrives, can then start nothing.
    ///
    /// Hidden windows go first: they are the ones a user cannot get back by hand. The wait that
    /// keeps a slow app from costing time on every step is not used: this is the last chance,
    /// each message has its own time limit, and an app is left out only after it failed to
    /// answer in this pass. Returns every window that was not given back, hidden or in view:
    /// its first frame is kept, so it can go back when its app answers again.
    func end() -> [StrandedWindows.Entry] {
        isOn = false
        for watched in applications.values {
            watched.observer?.invalidate()
            watched.exit.cancel()
        }
        var silent: Set<pid_t> = []
        // True when the window took the message or is closed: nothing is left to do for it.
        func send(_ tracked: Tracked, _ message: () throws(AccessibilityFailure) -> Void) -> Bool {
            guard !silent.contains(tracked.processID) else { return false }
            do {
                try message()
                return true
            } catch .gone {
                return true
            } catch .stalled {
                silent.insert(tracked.processID)
                return false
            } catch {
                return false
            }
        }
        let all = tracked.sorted { $0.key < $1.key }.map(\.value)
        var stranded: [WindowID: StrandedWindows.Entry] = [:]
        func strand(_ tracked: Tracked) {
            stranded[tracked.window.id] = StrandedWindows.Entry(window: tracked.window, processID: tracked.processID, original: tracked.original)
        }
        for tracked in all where tracked.placement == .hidden {
            if !send(tracked, { () throws(AccessibilityFailure) in try tracked.window.move(to: tracked.originalOrigin) }) {
                strand(tracked)
            }
        }
        for tracked in all {
            if !send(tracked, { () throws(AccessibilityFailure) in _ = try tracked.window.setFrame(tracked.original) }) {
                strand(tracked)
            }
        }
        return stranded.sorted { $0.key < $1.key }.map(\.value)
    }

    /// Runs `work` on the queue later, and only while this run is on.
    private func later(_ deadline: DispatchTime, _ work: @escaping @Sendable (TilingRun) -> Void) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, isOn else { return }
            work(self)
        }
    }

    // MARK: - Apps

    /// An app started, came to the front, or was hidden or shown.
    func applicationChanged(_ application: WindowEngine.Application) {
        guard manages(application) else { return }
        attach(application.processID)
        reconcile([application.processID])
    }

    private func attach(_ processID: pid_t) {
        guard applications[processID] == nil else { return }
        let exit = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.detach(processID) }
        exit.resume()
        applications[processID] = Watched(application: AccessibleApplication(processID: processID), exit: exit)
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
        step(windows(of: processID).compactMap(drop), raise: false)
        followSystemFocus()
    }

    private func note(_ change: WindowChange, from processID: pid_t) {
        guard isOn, applications[processID] != nil else { return }
        switch change {
        case .windows:
            guard pendingReconcile.insert(processID).inserted else { return }
            later(.now() + Timing.reconcileDelay) { run in
                guard run.pendingReconcile.remove(processID) != nil else { return }
                run.reconcile([processID])
            }
        case .geometry:
            guard pendingSettle.insert(processID).inserted else { return }
            settleLater(processID)
        }
    }

    private func windows(of processID: pid_t) -> [WindowID] {
        tracked.filter { $0.value.processID == processID }.keys.sorted()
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
        guard let until = applications[processID]?.silentUntil, until <= .now() else { return }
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
        reconcile(applications.keys.sorted())
        replace(tracked.keys.sorted())
    }

    /// Compares what the run holds with the windows the apps have now, and tells the model the
    /// difference. A window leaves only when it is known why: closed, or no longer a window to
    /// tile. A window that is merely not listed may be on another desktop.
    private func reconcile(_ processes: [pid_t]) {
        var inputs: [Input] = []
        var found: [(window: AccessibleWindow, processID: pid_t, frame: Rect)] = []
        for processID in processes {
            guard let watched = applications[processID], let listing = attempt(processID, { () throws(AccessibilityFailure) in
                try Listing(of: watched.application)
            }) else { continue }
            let tileable = Set(listing.tileable.map(\.id))
            for id in windows(of: processID) where !tileable.contains(id) {
                if listing.present.contains(id) {
                    inputs += float(id)
                } else if !WindowServer.holds(id), let input = drop(id) {
                    inputs.append(input)
                }
            }
            for window in listing.tileable {
                if let known = tracked[window.id] {
                    if known.placement == .floating {
                        tracked[window.id]?.placement = .tiled(settled: nil)
                        inputs.append(.event(.created(window.id)))
                    }
                } else if let frame = attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) {
                    found.append((window, processID, frame))
                }
            }
        }
        // Left to right, then top to bottom: tiling keeps the order the windows already had.
        for (window, processID, frame) in found.sorted(by: { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) }) {
            let first = firstFrame(of: window.id, now: frame)
            // A window that may be at the corner stays on record as hidden until a move brings it in.
            tracked[window.id] = Tracked(window: window, processID: processID, original: first.frame,
                                         lastSize: Size(width: frame.width, height: frame.height),
                                         placement: first.isInPlace ? .tiled(settled: nil) : .hidden)
            _ = attempt(processID) { () throws(AccessibilityFailure) in try applications[processID]?.observer?.watch(window) }
            inputs.append(.event(.created(window.id)))
        }
        step(inputs, raise: false)
        followSystemFocus()
    }

    /// The frame to give a new window back at the end. It is the frame the window has now,
    /// with two exceptions, both for a window that tiling left at the corner earlier: a window
    /// an earlier run could not move back keeps the frame that run recorded, and any other
    /// window found at the corner (SweetMX was killed) gets a place on the screen.
    /// `isInPlace` is false in both cases: the window is not where it belongs now.
    private func firstFrame(of id: WindowID, now frame: Rect) -> (frame: Rect, isInPlace: Bool) {
        if let recorded = StrandedWindows.adopt(id) {
            return (recorded, false)
        }
        guard configuration.display.hidingCorner.holds(frame, tolerance: AccessibleWindow.frameTolerance) else { return (frame, true) }
        let area = configuration.display.tilingArea
        return (Rect(x: area.x, y: area.y, width: frame.width, height: frame.height), false)
    }

    /// A window that is still there but not one to tile now leaves the model and stays known.
    /// One that sits at the corner goes back to where it was first: nobody could find it there,
    /// and the model no longer says it is hidden. When that move fails the window stays as it
    /// is, and the next look at its app tries again.
    private func float(_ id: WindowID) -> [Input] {
        guard let known = tracked[id], known.placement != .floating else { return [] }
        if known.placement == .hidden {
            guard attempt(on: id, { window throws(AccessibilityFailure) in try window.move(to: known.originalOrigin) }) != nil else { return [] }
        }
        tracked[id]?.placement = .floating
        return [.event(.destroyed(id))]
    }

    /// The window closed. Returns the news for the model, when the model held the window.
    private func drop(_ id: WindowID) -> Input? {
        guard let known = tracked.removeValue(forKey: id) else { return nil }
        applications[known.processID]?.observer?.forget(id)
        return known.placement == .floating ? nil : .event(.destroyed(id))
    }

    // MARK: - The model

    /// Sends inputs through the model and applies what comes back.
    ///
    /// `raise` is true only for a command. After an event the system has already chosen where
    /// the keyboard goes, and the model follows it; raising a window then would take the
    /// keyboard away from whatever the user is typing in.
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
            let effects = Presentation(of: current).effects(to: Presentation(of: next), reportedFocus: reportedFocus)
            inputs = apply(effects, raise: raise)
        }
        CrashRescue.remember(tracked.values.filter { $0.placement == .hidden }.map { ($0.window, $0.originalOrigin) })
    }

    /// Returns what the windows said back: a window that kept a larger size than it was given
    /// has a smallest size, which the model must know before the layout is right.
    private func apply(_ effects: [Effect], raise: Bool) -> [Input] {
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
                    focus(window)
                }
            }
        }
        return limits
    }

    /// A window whose app did not answer keeps its record: one that is still at the corner must
    /// stay known as hidden, or nothing would bring it back at the end.
    private func place(_ id: WindowID, at frame: Rect) -> Size? {
        let sizeMatches = hasMatchingSize(id, for: frame)
        guard let actual = attempt(on: id, { window throws(AccessibilityFailure) in try window.setFrame(frame, sizeMatches: sizeMatches) }) else {
            return nil
        }
        tracked[id]?.lastSize = Size(width: actual.width, height: actual.height)
        tracked[id]?.placement = .tiled(settled: actual)
        return limit(of: id, given: frame, took: actual)
    }

    /// True when the window has a known size from a prior placement or hide that already matches
    /// `frame`, so moving without resizing first is likely to land in one IPC round trip.
    private func hasMatchingSize(_ id: WindowID, for frame: Rect) -> Bool {
        guard let known = tracked[id] else { return false }
        switch known.placement {
        case .tiled(settled: .some), .hidden:
            let tolerance = AccessibleWindow.frameTolerance
            return abs(known.lastSize.width - frame.width) <= tolerance && abs(known.lastSize.height - frame.height) <= tolerance
        case .tiled(settled: nil), .floating:
            return false
        }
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
        let width = tracked[id]?.lastSize.width ?? 0
        let corner = configuration.display.hidingCorner.origin(forWindowWidth: width)
        // Before the message, because its result may never be known: an app that does not
        // answer in time can still make the move later.
        tracked[id]?.placement = .hidden
        _ = attempt(on: id) { window throws(AccessibilityFailure) in try window.move(to: corner) }
    }

    private func focus(_ id: WindowID) {
        guard let processID = tracked[id]?.processID,
              attempt(on: id, { window throws(AccessibilityFailure) in try window.raise() }) != nil
        else { return }
        NSRunningApplication(processIdentifier: processID)?.activate()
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
        step(apply(effects, raise: false), raise: false)
    }

    /// The model follows the window that has the keyboard, when it is one the model holds.
    private func followSystemFocus() {
        guard let processID = AccessibleApplication.focusedProcess(), let watched = applications[processID] else { return }
        let focused = attempt(processID) { () throws(AccessibilityFailure) in try watched.application.focusedWindow() } ?? nil
        guard let focused, let known = tracked[focused], known.placement != .floating, Presentation(of: state).focus != focused else { return }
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

    /// Puts back every tiled window of an app that is not where the run left it.
    private func settle(_ processID: pid_t) {
        let moved = windows(of: processID).filter { id in
            guard case let .tiled(settled) = tracked[id]?.placement,
                  let actual = attempt(on: id, { window throws(AccessibilityFailure) in try window.frame() })
            else { return false }
            tracked[id]?.lastSize = Size(width: actual.width, height: actual.height)
            return actual != settled
        }
        replace(moved)
    }

    func moveTo(_ display: Display) {
        configuration.display = display
        step([.event(.displayChanged(display.tilingArea))], raise: false)
        // The corner that hides windows may be somewhere else now.
        tracked.filter { $0.value.placement == .hidden }.keys.sorted().forEach(hide)
    }

    // MARK: - Answers

    func perform(_ command: Command) {
        step([.command(command)], raise: true)
    }

    func report() -> WindowEngine.Snapshot {
        let frames = Presentation(of: state).frameByWindow
        let rows = tracked.sorted { $0.key < $1.key }.filter { $0.value.placement != .floating }.map { id, known in
            WindowEngine.ManagedWindow(id: id, processID: known.processID, frame: frames[id],
                                       actual: attempt(on: id) { window throws(AccessibilityFailure) in try window.frame() })
        }
        return WindowEngine.Snapshot(state: state, windows: rows)
    }
}

private extension Presentation {
    /// The frame of each window in view, by window.
    var frameByWindow: [WindowID: Rect] {
        Dictionary(frames.map { ($0.window, $0.frame) }) { first, _ in first }
    }
}
