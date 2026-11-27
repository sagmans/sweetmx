import AppKit
import OSLog
import WMCore

/// Joins the model to real windows: it turns what apps report into inputs for `reduce`, and the
/// effects that `reduce` returns into frames of real windows.
///
/// Everything it holds lives on one serial queue, and every message to an app is sent from that
/// queue. A hung app can make this queue wait, for a bounded time, and nothing else: the main
/// actor only posts work here, so app search and the clipboard history never wait for a window.
public final class WindowEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var display: Display
        public var gaps: Gaps
        /// SweetMX itself. Its launcher panel floats, so its windows are never looked at.
        public var ownProcessID: pid_t
        /// When set, only these processes are managed, whatever kind of app they are. For the
        /// live checks, which must never move a window that holds someone's work.
        public var scope: Set<pid_t>?
        /// Answers whether SweetMX may still control this Mac. A parameter so a development
        /// build can act out a withdrawn permission without touching the real one.
        public var isTrusted: @Sendable () -> Bool
        public var logSubsystem: String

        public init(display: Display, gaps: Gaps = .none, ownProcessID: pid_t, scope: Set<pid_t>? = nil,
                    isTrusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() }, logSubsystem: String)
        {
            self.display = display
            self.gaps = gaps
            self.ownProcessID = ownProcessID
            self.scope = scope
            self.isTrusted = isTrusted
            self.logSubsystem = logSubsystem
        }
    }

    /// Why the engine stopped by itself.
    public enum StopCause: Sendable {
        /// SweetMX may not control this Mac: the permission was never given or was taken away.
        case permissionMissing
    }

    /// One running app, as the main actor knows it.
    public struct Application: Sendable {
        public let processID: pid_t
        /// True for an app with a Dock icon and windows of its own. Helpers and menu bar apps
        /// are left alone.
        public let isRegular: Bool

        public init(processID: pid_t, isRegular: Bool) {
            self.processID = processID
            self.isRegular = isRegular
        }
    }

    /// What the engine holds at one moment, for the control socket and the timing gate.
    public struct Snapshot: Sendable {
        /// Nil while tiling is off.
        public let state: WMState?
        public let windows: [ManagedWindow]
    }

    /// One window of a `Snapshot`: where the model puts it and where it is.
    public struct ManagedWindow: Sendable {
        public let id: WindowID
        public let processID: pid_t
        /// The frame the model gives the window; nil while the model hides it.
        public let frame: Rect?
        /// The frame the real window has now; nil when its app did not answer.
        public let actual: Rect?
    }

    private enum Timing {
        /// Several notifications arrive for one change (a new window also takes the focus), so
        /// the engine waits this long and then looks once.
        static let reconcileDelay: DispatchTimeInterval = .milliseconds(10)
        /// A drag sends a notification for each step. The engine waits for a pause this long
        /// before it puts the window back, and again while the mouse button is down. An app that
        /// applies a new size late gets the same time before its answer counts as a refusal.
        static let settleDelay: DispatchTimeInterval = .milliseconds(150)
        /// An app that did not answer is left alone for this long, then twice as long after each
        /// further failure, up to the limit: a stopped app must not cost a timeout on every step.
        static let firstRetrySeconds = 0.5
        static let longestRetrySeconds = 5.0
        static let trustCheck: DispatchTimeInterval = .seconds(2)
        /// A window that took a larger size changes the layout, which can make another window
        /// refuse its new size. Three rounds settle every case seen; a window that still differs
        /// keeps the size it has.
        static let layoutRounds = 3
    }

    /// Where the engine last put a window.
    private enum Placement: Equatable {
        /// On the screen, in the model's frame. `settled` is the frame the real window had after
        /// the move; a report of the same frame is the engine's own move coming back, not the
        /// user's. Nil when the app did not answer.
        case tiled(settled: Rect?)
        /// At the corner of the display, with one point showing.
        case hidden
        /// Not in the model now, and where the app or the user left it: minimized, full screen,
        /// or its app is hidden. It is still known, so it returns to the layout later and gets
        /// its first frame back at the end.
        case floating
    }

    /// One window the engine has moved, from the first move until the window closes. The only
    /// record of it, so no window can be in the layout and missing from the list to give back.
    private struct Tracked {
        let window: AccessibleWindow
        let processID: pid_t
        /// The frame before the engine first moved the window.
        let original: Rect
        var placement: Placement
        /// True after the window kept a larger size than it was given, once. The size counts as
        /// its limit only when it does so again after `Timing.settleDelay`.
        var refusedSize = false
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

    /// Everything one run of tiling holds, from start to stop. The engine has one or none, so
    /// "is it running" and "what does it hold" cannot disagree, and work that was scheduled for
    /// a run that ended finds no run and does nothing.
    private final class Session {
        /// Tells this run from a later one, for work that was scheduled earlier.
        let generation: UInt64
        var configuration: Configuration
        var state: WMState
        var tracked: [WindowID: Tracked] = [:]
        var applications: [pid_t: Watched] = [:]
        var pendingReconcile: Set<pid_t> = []
        var pendingSettle: Set<pid_t> = []
        var trustTimer: DispatchSourceTimer?

        init(generation: UInt64, configuration: Configuration) {
            self.generation = generation
            self.configuration = configuration
            state = WMState(screen: configuration.display.tilingArea, gaps: configuration.gaps)
        }

        func windows(of processID: pid_t) -> [WindowID] {
            tracked.filter { $0.value.processID == processID }.keys.sorted()
        }

        func isAnswering(_ processID: pid_t) -> Bool {
            guard let watched = applications[processID] else { return false }
            return watched.silentUntil.map { $0 <= .now() } ?? true
        }

        /// Stops every source of news. No message goes to any app.
        func invalidate() {
            trustTimer?.cancel()
            for watched in applications.values {
                watched.observer?.invalidate()
                watched.exit.cancel()
            }
        }
    }

    private static let logCategory = "window-manager"
    /// One queue for every engine of the process. Tiling that is switched off and on again
    /// makes a new engine, and the new one must not look at the windows before the old one has
    /// given them back: it would take the tiled frames for the frames the windows had.
    private static let sharedQueue = DispatchQueue(label: "com.sagmans.sweetmx.window-engine", qos: .userInteractive)

    private let queue = WindowEngine.sharedQueue
    private let onStop: @Sendable (StopCause) -> Void
    private var logger = Logger(.disabled)
    private var session: Session?
    private var generations: UInt64 = 0

    /// `onStop` runs on the engine's queue when the engine stops by itself; it must not block.
    public init(onStop: @escaping @Sendable (StopCause) -> Void) {
        self.onStop = onStop
    }

    // MARK: - Calls from outside, safe from any thread

    /// Starts tiling the windows of `applications`. A second start while running does nothing.
    public func start(_ configuration: Configuration, applications: [Application]) {
        queue.async { self.begin(configuration, applications) }
    }

    /// Gives every window back as it was and stops. `completion` runs on the engine's queue.
    public func stop(completion: @escaping @Sendable () -> Void = {}) {
        queue.async {
            self.end()
            completion()
        }
    }

    /// `stop` for a process that is about to exit: it waits, but no longer than `timeout`, so a
    /// hung app cannot keep SweetMX from quitting. False when the time ran out.
    public func stopAndWait(timeout: DispatchTimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        stop { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// An app started, came to the front, or was hidden or shown.
    public func applicationChanged(_ application: Application) {
        queue.async {
            guard let session = self.session, Self.manages(application, session.configuration) else { return }
            self.attach(application.processID, session)
            self.reconcile([application.processID], session)
        }
    }

    public func applicationTerminated(_ processID: pid_t) {
        queue.async { self.detach(processID) }
    }

    public func displayChanged(_ display: Display) {
        queue.async { self.moveTo(display) }
    }

    /// Looks at every app again and gives every window its frame again. For the moments when
    /// apps could not be asked and sent no news: while the screen is locked, the system answers
    /// for no window.
    public func refresh() {
        queue.async {
            guard let session = self.session else { return }
            self.reconcile(session.applications.keys.sorted(), session)
            self.replace(session.tracked.keys.sorted(), session)
        }
    }

    public func perform(_ command: Command, completion: @escaping @Sendable (Snapshot) -> Void) {
        queue.async { completion(self.run(command)) }
    }

    /// `perform` that returns when the last frame is applied. Never call it on the main actor.
    public func performAndWait(_ command: Command) -> Snapshot {
        queue.sync { run(command) }
    }

    public func snapshot(completion: @escaping @Sendable (Snapshot) -> Void) {
        queue.async { completion(self.report()) }
    }

    /// `snapshot` that waits for the answer. Never call it on the main actor.
    public func snapshotAndWait() -> Snapshot {
        queue.sync { report() }
    }

    // MARK: - Start and stop

    private static func manages(_ application: Application, _ configuration: Configuration) -> Bool {
        guard application.processID != configuration.ownProcessID else { return false }
        return configuration.scope?.contains(application.processID) ?? application.isRegular
    }

    private func begin(_ configuration: Configuration, _ running: [Application]) {
        guard session == nil else { return }
        logger = Logger(subsystem: configuration.logSubsystem, category: Self.logCategory)
        guard configuration.isTrusted() else {
            logger.error("Window tiling not started: operation=start cause=permission-missing")
            onStop(.permissionMissing)
            return
        }
        Accessibility.limitMessageTime()
        generations += 1
        let session = Session(generation: generations, configuration: configuration)
        self.session = session
        let processes = running.filter { Self.manages($0, configuration) }.map(\.processID)
        for processID in processes {
            attach(processID, session)
        }
        // One step for all windows, so each one moves once, to its final frame.
        reconcile(processes, session)
        CrashRescue.install()
        watchTrust(session)
        logger.info("Window tiling started: applications=\(processes.count, privacy: .public) windows=\(session.tracked.count, privacy: .public)")
    }

    /// The run ends first and the windows go back after: a message that fails on the way, or
    /// news that arrives, finds no run and can start nothing.
    private func end() {
        guard let session else { return }
        self.session = nil
        session.invalidate()
        let lost = giveBack(session)
        logger.info("Window tiling stopped: operation=stop windows=\(session.tracked.count, privacy: .public) leftHidden=\(lost.count, privacy: .public)")
        if lost.isEmpty {
            CrashRescue.uninstall()
        } else {
            // Still at the corner: the rescue keeps them, in case their app answers before the end.
            CrashRescue.remember(lost)
        }
    }

    /// Asks every window to take its first frame again, hidden windows first: they are the ones
    /// a user cannot get back by hand. It does not use the wait that keeps a slow app from
    /// costing time on every step: this is the last chance, each message has its own time limit,
    /// and an app is left out only after it failed to answer in this pass. Returns the hidden
    /// windows that could not be moved.
    private func giveBack(_ session: Session) -> [(window: AccessibleWindow, origin: Point)] {
        var silent: Set<pid_t> = []
        func send(_ tracked: Tracked, _ message: () throws(AccessibilityFailure) -> Void) -> Bool {
            guard !silent.contains(tracked.processID) else { return false }
            do {
                try message()
                return true
            } catch .stalled {
                silent.insert(tracked.processID)
                return false
            } catch {
                // Closed, or refused: nothing more can be done for this window.
                return false
            }
        }
        let all = session.tracked.sorted { $0.key < $1.key }.map(\.value)
        var lost: [(window: AccessibleWindow, origin: Point)] = []
        for tracked in all where tracked.placement == .hidden {
            let origin = Point(x: tracked.original.x, y: tracked.original.y)
            if !send(tracked, { () throws(AccessibilityFailure) in try tracked.window.move(to: origin) }) {
                lost.append((tracked.window, origin))
            }
        }
        for tracked in all {
            _ = send(tracked) { () throws(AccessibilityFailure) in _ = try tracked.window.setFrame(tracked.original) }
        }
        return lost
    }

    private func watchTrust(_ session: Session) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Timing.trustCheck, repeating: Timing.trustCheck)
        timer.setEventHandler { [weak self] in self?.checkTrust() }
        timer.resume()
        session.trustTimer = timer
    }

    /// Without the permission the engine stops and says why; the caller tells the user. It
    /// still asks every window to go back: the system refuses each message at once when the
    /// permission is really gone, and a window that can still be reached is not left hidden.
    private func checkTrust() {
        guard let session, !session.configuration.isTrusted() else { return }
        logger.error("Window tiling stops: operation=trust-check cause=permission-missing windows=\(session.tracked.count, privacy: .public)")
        end()
        onStop(.permissionMissing)
    }

    /// Runs `work` on the queue later, and only when the run that asked for it is still the one
    /// that is on.
    private func later(_ deadline: DispatchTime, _ session: Session, _ work: @escaping @Sendable (WindowEngine, Session) -> Void) {
        let generation = session.generation
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, let session = self.session, session.generation == generation else { return }
            work(self, session)
        }
    }

    // MARK: - Apps

    private func attach(_ processID: pid_t, _ session: Session) {
        guard session.applications[processID] == nil else { return }
        let exit = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.detach(processID) }
        exit.resume()
        session.applications[processID] = Watched(application: AccessibleApplication(processID: processID), exit: exit)
        observe(processID, session)
    }

    /// A starting app often does not answer yet; `fail` then schedules the next try.
    private func observe(_ processID: pid_t, _ session: Session) {
        guard let watched = session.applications[processID], watched.observer == nil else { return }
        let handler: ApplicationObserver.Handler = { [weak self] processID, change in
            guard let self else { return }
            queue.async { self.note(change, from: processID) }
        }
        let observer = attempt(processID, session) { () throws(AccessibilityFailure) in
            try ApplicationObserver(application: watched.application, handler: handler)
        }
        session.applications[processID]?.observer = observer
    }

    /// The app is gone: its windows leave the layout and the others take the room.
    private func detach(_ processID: pid_t) {
        guard let session, let watched = session.applications.removeValue(forKey: processID) else { return }
        watched.observer?.invalidate()
        watched.exit.cancel()
        let inputs = session.windows(of: processID).compactMap { drop($0, session) }
        step(inputs, raise: false, session)
        followSystemFocus(session)
    }

    private func note(_ change: WindowChange, from processID: pid_t) {
        guard let session, session.applications[processID] != nil else { return }
        switch change {
        case .windows:
            guard session.pendingReconcile.insert(processID).inserted else { return }
            later(.now() + Timing.reconcileDelay, session) { engine, session in
                guard session.pendingReconcile.remove(processID) != nil else { return }
                engine.reconcile([processID], session)
            }
        case .geometry:
            guard session.pendingSettle.insert(processID).inserted else { return }
            settleLater(processID, session)
        }
    }

    // MARK: - Messages to apps

    /// Sends one message, or a few, to an app. Nil when the app is being left alone or the
    /// message failed; the failure is handled here, once, so no caller can forget a case.
    private func attempt<Value>(_ processID: pid_t, _ session: Session, _ body: () throws(AccessibilityFailure) -> Value) -> Value? {
        guard session.isAnswering(processID) else { return nil }
        do {
            let value = try body()
            session.applications[processID]?.failures = 0
            return value
        } catch {
            fail(error, processID, session)
            return nil
        }
    }

    /// `attempt` for a window the engine holds.
    private func attempt<Value>(on id: WindowID, _ session: Session, _ body: (AccessibleWindow) throws(AccessibilityFailure) -> Value) -> Value? {
        guard let tracked = session.tracked[id] else { return nil }
        return attempt(tracked.processID, session) { () throws(AccessibilityFailure) in try body(tracked.window) }
    }

    /// Decides what a failed message means. Whatever ends the run or removes an app is done
    /// later, on the queue: the caller is in the middle of a step, and the windows it still
    /// holds must not change under it.
    private func fail(_ failure: AccessibilityFailure, _ processID: pid_t, _ session: Session) {
        switch failure {
        case .stalled:
            let failures = (session.applications[processID]?.failures ?? 0) + 1
            let wait = min(Timing.firstRetrySeconds * pow(2, Double(failures - 1)), Timing.longestRetrySeconds)
            session.applications[processID]?.failures = failures
            session.applications[processID]?.silentUntil = .now() + wait
            logger.notice("Application does not answer: pid=\(processID, privacy: .public) attempt=\(failures, privacy: .public) retryAfterSeconds=\(wait, privacy: .public)")
            later(.now() + wait, session) { engine, session in engine.retry(processID, session) }
        case .denied:
            later(.now(), session) { engine, _ in engine.checkTrust() }
        case .gone:
            if kill(processID, 0) == 0 || errno != ESRCH {
                note(.windows, from: processID)
            } else {
                // A process ID with no process behind it sends no exit event.
                later(.now(), session) { engine, _ in engine.detach(processID) }
            }
        case let .unsupported(code):
            logger.debug("Window refused a message: pid=\(processID, privacy: .public) code=\(code, privacy: .public)")
        }
    }

    /// The app may answer again: look at its windows, and give each one the frame it missed.
    private func retry(_ processID: pid_t, _ session: Session) {
        guard let until = session.applications[processID]?.silentUntil, until <= .now() else { return }
        session.applications[processID]?.silentUntil = nil
        observe(processID, session)
        reconcile([processID], session)
        guard session.isAnswering(processID) else { return }
        replace(session.windows(of: processID), session)
    }

    // MARK: - Windows

    /// Compares what the engine holds with the windows the apps have now, and tells the model
    /// the difference. A window leaves only when it is known why: closed, or no longer a window
    /// to tile. A window that is merely not listed may be on another desktop.
    private func reconcile(_ processes: [pid_t], _ session: Session) {
        var inputs: [Input] = []
        var found: [(window: AccessibleWindow, processID: pid_t, frame: Rect)] = []
        for processID in processes {
            guard let watched = session.applications[processID], let listing = attempt(processID, session, { () throws(AccessibilityFailure) in
                try Listing(of: watched.application)
            }) else { continue }
            let tileable = Set(listing.tileable.map(\.id))
            for id in session.windows(of: processID) where !tileable.contains(id) {
                if listing.present.contains(id) {
                    inputs += float(id, session)
                } else if !WindowServer.holds(id), let input = drop(id, session) {
                    inputs.append(input)
                }
            }
            for window in listing.tileable {
                if let tracked = session.tracked[window.id] {
                    if tracked.placement == .floating {
                        session.tracked[window.id]?.placement = .tiled(settled: nil)
                        inputs.append(.event(.created(window.id)))
                    }
                } else if let frame = attempt(processID, session, { () throws(AccessibilityFailure) in try window.frame() }) {
                    found.append((window, processID, frame))
                }
            }
        }
        // Left to right, then top to bottom: tiling keeps the order the windows already had.
        for (window, processID, frame) in found.sorted(by: { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) })
            // A failed call above can end an app's watch; a window of it must not come in after.
            where session.applications[processID] != nil
        {
            session.tracked[window.id] = Tracked(window: window, processID: processID, original: frame, placement: .tiled(settled: nil))
            _ = attempt(processID, session) { () throws(AccessibilityFailure) in try session.applications[processID]?.observer?.watch(window) }
            inputs.append(.event(.created(window.id)))
        }
        step(inputs, raise: false, session)
        followSystemFocus(session)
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

    /// A window that is still there but not one to tile now leaves the model and stays known.
    /// One that sits at the corner goes back to where it was first: nobody could find it there,
    /// and the model no longer says it is hidden. When that move fails the window stays as it
    /// is, and the next look at its app tries again.
    private func float(_ id: WindowID, _ session: Session) -> [Input] {
        guard let tracked = session.tracked[id], tracked.placement != .floating else { return [] }
        if tracked.placement == .hidden {
            let origin = Point(x: tracked.original.x, y: tracked.original.y)
            guard attempt(on: id, session, { window throws(AccessibilityFailure) in try window.move(to: origin) }) != nil else { return [] }
        }
        session.tracked[id]?.placement = .floating
        return [.event(.destroyed(id))]
    }

    /// The window closed. Returns the news for the model, when the model held the window.
    private func drop(_ id: WindowID, _ session: Session) -> Input? {
        guard let tracked = session.tracked.removeValue(forKey: id) else { return nil }
        session.applications[tracked.processID]?.observer?.forget(id)
        return tracked.placement == .floating ? nil : .event(.destroyed(id))
    }

    // MARK: - The model

    /// Sends inputs through the model and applies what comes back.
    ///
    /// `raise` is true only for a command. After an event the system has already chosen where
    /// the keyboard goes, and the model follows it; raising a window then would take the
    /// keyboard away from whatever the user is typing in.
    private func step(_ inputs: [Input], raise: Bool, _ session: Session) {
        var inputs = inputs
        var round = 0
        while !inputs.isEmpty, round < Timing.layoutRounds {
            round += 1
            let current = session.state
            var next = current
            var reportedFocus: WindowID?
            for input in inputs {
                next = reduce(next, input).state
                if case let .event(.focused(window)) = input {
                    reportedFocus = window
                }
            }
            session.state = next
            // One difference for the whole batch, so a window moves once and not once per input.
            let effects = Presentation(of: current).effects(to: Presentation(of: next), reportedFocus: reportedFocus)
            inputs = apply(effects, raise: raise, session)
        }
        rememberHidden(session)
    }

    /// Returns what the windows said back: a window that kept a larger size than it was given
    /// has a smallest size, which the model must know before the layout is right.
    private func apply(_ effects: [Effect], raise: Bool, _ session: Session) -> [Input] {
        var limits: [Input] = []
        for effect in effects {
            switch effect {
            case let .hide(window):
                hide(window, session)
            case let .setFrame(window, frame):
                if let limit = place(window, at: frame, session) {
                    limits.append(.event(.minimumSize(window, limit)))
                }
            case let .raiseAndFocus(window):
                if raise {
                    focus(window, session)
                }
            }
        }
        return limits
    }

    private func place(_ id: WindowID, at frame: Rect, _ session: Session) -> Size? {
        guard session.tracked[id] != nil else { return nil }
        let actual = attempt(on: id, session) { window throws(AccessibilityFailure) in try window.setFrame(frame) }
        session.tracked[id]?.placement = .tiled(settled: actual)
        guard let actual else { return nil }
        return limit(of: id, given: frame, took: actual, session)
    }

    /// What a placement says about the smallest size of a window; nil when it says nothing new.
    ///
    /// A larger size counts only the second time. Some apps apply a new size a moment late and
    /// answer with the old one; taking that for a limit would keep the window large for good.
    /// So the first time the engine only asks again after a pause. A window that takes a frame
    /// below the limit on record proves the record wrong, and the limit comes down.
    private func limit(of id: WindowID, given frame: Rect, took actual: Rect, _ session: Session) -> Size? {
        let known = session.state.minimumSize(of: id)
        let tolerance = AccessibleWindow.frameTolerance
        let wider = actual.width > frame.width + tolerance
        let taller = actual.height > frame.height + tolerance
        guard wider || taller else {
            session.tracked[id]?.refusedSize = false
            let proven = Size(width: min(known.width, frame.width), height: min(known.height, frame.height))
            return proven == known ? nil : proven
        }
        guard session.tracked[id]?.refusedSize == true else {
            session.tracked[id]?.refusedSize = true
            later(.now() + Timing.settleDelay, session) { engine, session in engine.replace([id], session) }
            return nil
        }
        let limit = Size(width: wider ? actual.width : known.width, height: taller ? actual.height : known.height)
        return limit == known ? nil : limit
    }

    private func hide(_ id: WindowID, _ session: Session) {
        guard session.tracked[id] != nil else { return }
        let corner = session.configuration.display.hidingPoint
        _ = attempt(on: id, session) { window throws(AccessibilityFailure) in try window.move(to: corner) }
        session.tracked[id]?.placement = .hidden
    }

    private func focus(_ id: WindowID, _ session: Session) {
        guard let processID = session.tracked[id]?.processID,
              attempt(on: id, session, { window throws(AccessibilityFailure) in try window.raise() }) != nil
        else { return }
        NSRunningApplication(processIdentifier: processID)?.activate()
    }

    /// Gives windows the place the model has for them now, whatever they have on the screen.
    private func replace(_ ids: [WindowID], _ session: Session) {
        let presentation = Presentation(of: session.state)
        let frames = presentation.frameByWindow
        let hidden = Set(presentation.hidden)
        let effects = ids.compactMap { id -> Effect? in
            if let frame = frames[id] {
                return .setFrame(id, frame)
            }
            return hidden.contains(id) ? .hide(id) : nil
        }
        step(apply(effects, raise: false, session), raise: false, session)
    }

    /// The model follows the window that has the keyboard, when it is one the model holds.
    private func followSystemFocus(_ session: Session) {
        guard let processID = AccessibleApplication.focusedProcess(), let watched = session.applications[processID] else { return }
        let focused = attempt(processID, session) { () throws(AccessibilityFailure) in try watched.application.focusedWindow() } ?? nil
        guard let focused, let tracked = session.tracked[focused], tracked.placement != .floating,
              Presentation(of: session.state).focus != focused
        else { return }
        step([.event(.focused(focused))], raise: false, session)
    }

    // MARK: - Windows the user or an app moved

    private func settleLater(_ processID: pid_t, _ session: Session) {
        later(.now() + Timing.settleDelay, session) { engine, session in
            guard session.pendingSettle.contains(processID) else { return }
            guard !WindowServer.isDragging else {
                engine.settleLater(processID, session)
                return
            }
            session.pendingSettle.remove(processID)
            engine.settle(processID, session)
        }
    }

    /// Puts back every tiled window of an app that is not where the engine left it.
    private func settle(_ processID: pid_t, _ session: Session) {
        let moved = session.windows(of: processID).filter { id in
            guard case let .tiled(settled) = session.tracked[id]?.placement,
                  let actual = attempt(on: id, session, { window throws(AccessibilityFailure) in try window.frame() })
            else { return false }
            return actual != settled
        }
        replace(moved, session)
    }

    private func moveTo(_ display: Display) {
        guard let session else { return }
        session.configuration.display = display
        step([.event(.displayChanged(display.tilingArea))], raise: false, session)
        // The corner that hides windows may be somewhere else now.
        for id in session.tracked.filter({ $0.value.placement == .hidden }).keys.sorted() {
            hide(id, session)
        }
    }

    private func rememberHidden(_ session: Session) {
        CrashRescue.remember(session.tracked.values.filter { $0.placement == .hidden }.map {
            ($0.window, Point(x: $0.original.x, y: $0.original.y))
        })
    }

    // MARK: - Answers

    private func run(_ command: Command) -> Snapshot {
        guard let session else { return report() }
        step([.command(command)], raise: true, session)
        return report()
    }

    private func report() -> Snapshot {
        guard let session else { return Snapshot(state: nil, windows: []) }
        let frames = Presentation(of: session.state).frameByWindow
        let rows = session.tracked.sorted { $0.key < $1.key }.filter { $0.value.placement != .floating }.map { id, tracked in
            ManagedWindow(id: id, processID: tracked.processID, frame: frames[id],
                          actual: attempt(on: id, session) { window throws(AccessibilityFailure) in try window.frame() })
        }
        return Snapshot(state: session.state, windows: rows)
    }
}

private extension Presentation {
    /// The frame of each window in view, by window.
    var frameByWindow: [WindowID: Rect] {
        Dictionary(frames.map { ($0.window, $0.frame) }) { first, _ in first }
    }
}
