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
        public let isRunning: Bool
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
        /// before it puts the window back, and again while the mouse button is down.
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

    private struct Managed {
        let window: AccessibleWindow
        let processID: pid_t
        /// The frame the real window had after the engine last placed it. A report of the same
        /// frame is the engine's own move coming back, not the user's.
        var settled: Rect?
        var isHidden = false
    }

    private struct Watched {
        let application: AccessibleApplication
        var observer: ApplicationObserver?
        /// Fires when the process ends, however it ends. The workspace reports the end of an
        /// app late or, for a helper app, not at all, and the gap must close at once.
        var exit: DispatchSourceProcess?
        /// Set while the app does not answer; no message goes to it before this time.
        var silentUntil: DispatchTime?
        var failures = 0
    }

    private static let logCategory = "window-manager"

    /// One queue for every engine of the process. Tiling that is switched off and on again
    /// makes a new engine, and the new one must not look at the windows before the old one has
    /// given them back: it would take the tiled frames for the frames the windows had.
    private static let sharedQueue = DispatchQueue(label: "com.sagmans.sweetmx.window-engine", qos: .userInteractive)

    private let queue = WindowEngine.sharedQueue
    private let onStop: @Sendable (StopCause) -> Void
    private var logger = Logger(.disabled)

    private var configuration: Configuration?
    private var state: WMState?
    private var windows: [WindowID: Managed] = [:]
    private var applications: [pid_t: Watched] = [:]
    /// The frame each window had before the engine first moved it, kept while the window exists,
    /// so that switching tiling off gives every window back as it was.
    private var originalFrames: [WindowID: Rect] = [:]
    private var pendingReconcile: Set<pid_t> = []
    private var pendingSettle: Set<pid_t> = []
    private var trustTimer: DispatchSourceTimer?
    /// True while the windows are given back. A message that fails then must not start a
    /// second stop inside the first.
    private var isStopping = false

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
            guard self.isRunning, self.manages(application) else { return }
            self.attach(application.processID)
            self.reconcile([application.processID])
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
            guard self.isRunning else { return }
            self.reconcile(self.applications.keys.sorted())
            self.replace(self.windows.keys.sorted())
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

    private var isRunning: Bool {
        state != nil
    }

    private func manages(_ application: Application) -> Bool {
        guard let configuration, application.processID != configuration.ownProcessID else { return false }
        return configuration.scope?.contains(application.processID) ?? application.isRegular
    }

    private func begin(_ configuration: Configuration, _ running: [Application]) {
        guard !isRunning else { return }
        logger = Logger(subsystem: configuration.logSubsystem, category: Self.logCategory)
        self.configuration = configuration
        guard configuration.isTrusted() else {
            logger.error("Window tiling not started: operation=start cause=permission-missing")
            self.configuration = nil
            onStop(.permissionMissing)
            return
        }
        state = WMState(screen: configuration.display.tilingArea, gaps: configuration.gaps)
        let processes = running.filter(manages).map(\.processID)
        processes.forEach(attach)
        // One step for all windows, so each one moves once, to its final frame.
        reconcile(processes)
        CrashRescue.install()
        watchTrust(every: Timing.trustCheck)
        logger.info("Window tiling started: applications=\(processes.count, privacy: .public) windows=\(self.windows.count, privacy: .public)")
    }

    private func end() {
        guard isRunning, !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        var failed = 0
        for (id, managed) in windows.sorted(by: { $0.key < $1.key }) {
            guard let frame = originalFrames[id] else { continue }
            if attempt(managed.processID, { () throws(AccessibilityFailure) in try managed.window.setFrame(frame) }) == nil {
                failed += 1
            }
        }
        logger.info("Window tiling stopped: operation=stop windows=\(self.windows.count, privacy: .public) notRestored=\(failed, privacy: .public)")
        clear()
    }

    /// Drops everything without a message to any app.
    private func clear() {
        trustTimer?.cancel()
        trustTimer = nil
        for watched in applications.values {
            watched.observer?.invalidate()
            watched.exit?.cancel()
        }
        applications = [:]
        windows = [:]
        originalFrames = [:]
        pendingReconcile = []
        pendingSettle = []
        state = nil
        configuration = nil
        CrashRescue.uninstall()
    }

    private func watchTrust(every interval: DispatchTimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.checkTrust() }
        timer.resume()
        trustTimer = timer
    }

    /// Without the permission the engine stops and says why; the caller tells the user. It
    /// still asks every window to go back: the system refuses each message at once when the
    /// permission is really gone, and a window that can still be reached is not left hidden.
    private func checkTrust() {
        guard isRunning, !isStopping, let configuration, !configuration.isTrusted() else { return }
        logger.error("Window tiling stops: operation=trust-check cause=permission-missing windows=\(self.windows.count, privacy: .public)")
        end()
        onStop(.permissionMissing)
    }

    // MARK: - Apps

    private func attach(_ processID: pid_t) {
        guard applications[processID] == nil else { return }
        let exit = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.detach(processID) }
        exit.resume()
        applications[processID] = Watched(application: AccessibleApplication(processID: processID), exit: exit)
        observe(processID)
    }

    /// False when the process ended. A process ID with no process behind it gets no exit event,
    /// so a message that finds nobody asks this.
    private func isAlive(_ processID: pid_t) -> Bool {
        kill(processID, 0) == 0 || errno != ESRCH
    }

    /// A starting app often does not answer yet; `fail` then schedules the next try.
    private func observe(_ processID: pid_t) {
        guard let watched = applications[processID], watched.observer == nil else { return }
        let handler: ApplicationObserver.Handler = { [weak self] processID, change in
            guard let self else { return }
            queue.async { self.note(change, from: processID) }
        }
        let observer = attempt(processID) { () throws(AccessibilityFailure) in
            try ApplicationObserver(application: watched.application, handler: handler)
        }
        applications[processID]?.observer = observer
    }

    private func detach(_ processID: pid_t) {
        guard let watched = applications.removeValue(forKey: processID) else { return }
        watched.observer?.invalidate()
        watched.exit?.cancel()
        let gone = windows.filter { $0.value.processID == processID }.keys.sorted()
        gone.forEach(forget)
        // While the windows are given back nothing is tiled again.
        guard !isStopping else { return }
        step(gone.map { .event(.destroyed($0)) }, raise: false)
        followSystemFocus()
    }

    private func note(_ change: WindowChange, from processID: pid_t) {
        guard isRunning, applications[processID] != nil else { return }
        switch change {
        case .windows:
            guard pendingReconcile.insert(processID).inserted else { return }
            queue.asyncAfter(deadline: .now() + Timing.reconcileDelay) {
                guard self.pendingReconcile.remove(processID) != nil else { return }
                self.reconcile([processID])
            }
        case .geometry:
            guard pendingSettle.insert(processID).inserted else { return }
            settleLater(processID)
        }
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

    private func fail(_ failure: AccessibilityFailure, _ processID: pid_t) {
        switch failure {
        case .stalled:
            let failures = (applications[processID]?.failures ?? 0) + 1
            let wait = min(Timing.firstRetrySeconds * pow(2, Double(failures - 1)), Timing.longestRetrySeconds)
            applications[processID]?.failures = failures
            applications[processID]?.silentUntil = .now() + wait
            logger.notice("Application does not answer: pid=\(processID, privacy: .public) attempt=\(failures, privacy: .public) retryAfterSeconds=\(wait, privacy: .public)")
            queue.asyncAfter(deadline: .now() + wait) { self.retry(processID) }
        case .denied:
            checkTrust()
        case .gone:
            if isAlive(processID) {
                note(.windows, from: processID)
            } else {
                detach(processID)
            }
        case let .unsupported(code):
            logger.debug("Window refused a message: pid=\(processID, privacy: .public) code=\(code, privacy: .public)")
        }
    }

    /// The app may answer again: look at its windows, and give each one the frame it missed.
    private func retry(_ processID: pid_t) {
        guard isRunning, let watched = applications[processID], let until = watched.silentUntil, until <= .now() else { return }
        applications[processID]?.silentUntil = nil
        observe(processID)
        reconcile([processID])
        guard isAnswering(processID) else { return }
        replace(windows.filter { $0.value.processID == processID }.keys.sorted())
    }

    // MARK: - Windows

    /// Compares what the model holds with the windows the apps have now, and tells the model the
    /// difference. Windows are only taken out when it is known why: closed, or no longer a window
    /// to tile. A window that is merely not listed may be on another desktop.
    private func reconcile(_ processes: [pid_t]) {
        guard isRunning else { return }
        var inputs: [Input] = []
        var found: [(window: AccessibleWindow, processID: pid_t, frame: Rect)] = []
        for processID in processes {
            guard let watched = applications[processID], let listing = attempt(processID, { () throws(AccessibilityFailure) in
                try Listing(of: watched.application)
            }) else { continue }
            for id in windows.filter({ $0.value.processID == processID }).keys.sorted() where !listing.tileable.contains(where: { $0.id == id }) {
                guard listing.present.contains(id) || !WindowServer.holds(id) else { continue }
                forget(id, keepsOriginalFrame: listing.present.contains(id))
                inputs.append(.event(.destroyed(id)))
            }
            for window in listing.tileable where windows[window.id] == nil {
                guard let frame = attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) else { continue }
                found.append((window, processID, frame))
            }
        }
        // Left to right, then top to bottom: tiling keeps the order the windows already had.
        for (window, processID, frame) in found.sorted(by: { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) }) {
            windows[window.id] = Managed(window: window, processID: processID)
            originalFrames[window.id] = originalFrames[window.id] ?? frame
            _ = attempt(processID) { () throws(AccessibilityFailure) in try applications[processID]?.observer?.watch(window) }
            inputs.append(.event(.created(window.id)))
        }
        step(inputs, raise: false)
        followSystemFocus()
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

    private func forget(_ window: WindowID) {
        forget(window, keepsOriginalFrame: false)
    }

    private func forget(_ window: WindowID, keepsOriginalFrame: Bool) {
        guard let managed = windows.removeValue(forKey: window) else { return }
        if !keepsOriginalFrame {
            originalFrames[window] = nil
            applications[managed.processID]?.observer?.forget(window)
        }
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
        while let current = state, !inputs.isEmpty, round < Timing.layoutRounds {
            round += 1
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
        rememberHidden()
    }

    /// Returns what the windows said back: a window that took a larger size than it was given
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

    private func place(_ id: WindowID, at frame: Rect) -> Size? {
        guard let managed = windows[id], let state else { return nil }
        let actual = attempt(managed.processID) { () throws(AccessibilityFailure) in try managed.window.setFrame(frame) }
        windows[id]?.settled = actual
        windows[id]?.isHidden = false
        guard let actual else { return nil }
        let known = state.minimumSize(of: id)
        let tolerance = AccessibleWindow.frameTolerance
        let limit = Size(width: actual.width > frame.width + tolerance ? actual.width : known.width,
                         height: actual.height > frame.height + tolerance ? actual.height : known.height)
        return limit == known ? nil : limit
    }

    private func hide(_ id: WindowID) {
        guard let managed = windows[id], let point = configuration?.display.hidingPoint else { return }
        _ = attempt(managed.processID) { () throws(AccessibilityFailure) in try managed.window.move(to: point) }
        windows[id]?.settled = nil
        windows[id]?.isHidden = true
    }

    private func focus(_ id: WindowID) {
        guard let managed = windows[id], attempt(managed.processID, { () throws(AccessibilityFailure) in try managed.window.raise() }) != nil else { return }
        NSRunningApplication(processIdentifier: managed.processID)?.activate()
    }

    /// Gives windows the frame the model has for them now, whatever they have on the screen.
    private func replace(_ ids: [WindowID]) {
        guard let state else { return }
        let presentation = Presentation(of: state)
        let frames = Dictionary(presentation.frames.map { ($0.window, $0.frame) }) { first, _ in first }
        var limits: [Input] = []
        for id in ids {
            if let frame = frames[id] {
                if let limit = place(id, at: frame) {
                    limits.append(.event(.minimumSize(id, limit)))
                }
            } else if presentation.hidden.contains(id) {
                hide(id)
            }
        }
        step(limits, raise: false)
    }

    /// The model follows the window that has the keyboard, when it is one the model holds.
    private func followSystemFocus() {
        guard let state, let processID = AccessibleApplication.focusedProcess(), let watched = applications[processID] else { return }
        let focused = attempt(processID) { () throws(AccessibilityFailure) in try watched.application.focusedWindow() } ?? nil
        guard let focused, windows[focused] != nil, Presentation(of: state).focus != focused else { return }
        step([.event(.focused(focused))], raise: false)
    }

    // MARK: - Windows the user or an app moved

    private func settleLater(_ processID: pid_t) {
        queue.asyncAfter(deadline: .now() + Timing.settleDelay) {
            guard self.isRunning, self.pendingSettle.contains(processID) else { return }
            guard !WindowServer.isDragging else {
                self.settleLater(processID)
                return
            }
            self.pendingSettle.remove(processID)
            self.settle(processID)
        }
    }

    /// Puts back every tiled window of an app that is not where the engine left it.
    private func settle(_ processID: pid_t) {
        let moved = windows.filter { $0.value.processID == processID && !$0.value.isHidden }.compactMap { id, managed -> WindowID? in
            guard let actual = attempt(processID, { () throws(AccessibilityFailure) in try managed.window.frame() }) else { return nil }
            return actual == managed.settled ? nil : id
        }
        replace(moved.sorted())
    }

    private func moveTo(_ display: Display) {
        guard isRunning else { return }
        configuration?.display = display
        step([.event(.displayChanged(display.tilingArea))], raise: false)
        // The corner that hides windows may be somewhere else now.
        windows.filter(\.value.isHidden).keys.sorted().forEach(hide)
    }

    private func rememberHidden() {
        CrashRescue.remember(windows.compactMap { id, managed in
            guard managed.isHidden, let frame = originalFrames[id] else { return nil }
            return (managed.window, Point(x: frame.x, y: frame.y))
        })
    }

    // MARK: - Answers

    private func run(_ command: Command) -> Snapshot {
        step([.command(command)], raise: true)
        return report()
    }

    private func report() -> Snapshot {
        guard let state else { return Snapshot(isRunning: false, state: nil, windows: []) }
        let frames = Dictionary(Presentation(of: state).frames.map { ($0.window, $0.frame) }) { first, _ in first }
        let rows = windows.sorted { $0.key < $1.key }.map { id, managed in
            ManagedWindow(id: id, processID: managed.processID, frame: frames[id],
                          actual: attempt(managed.processID) { () throws(AccessibilityFailure) in try managed.window.frame() })
        }
        return Snapshot(isRunning: true, state: state, windows: rows)
    }
}
