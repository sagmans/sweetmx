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
        /// Validated per-app placement and floating rules from `window-manager.toml`.
        public var rules: AppRuleTable
        /// SweetMX itself. Its launcher panel floats, so its windows are never looked at.
        public var ownProcessID: pid_t
        /// When set, only these processes are managed, whatever kind of app they are. For the
        /// live checks, which must never move a window that holds someone's work.
        public var scope: Set<pid_t>?
        /// Optional on-disk crash rescue snapshot path; nil disables disk persistence (e.g. benchmarks).
        public var rescueFileURL: URL?
        /// Optional on-disk layout session snapshot path; nil disables session persistence (e.g. benchmarks).
        public var sessionFileURL: URL?
        /// Answers whether SweetMX may still control this Mac. A parameter so a development
        /// build can act out a withdrawn permission without touching the real one.
        public var isTrusted: @Sendable () -> Bool
        /// Answers whether the macOS lock screen or an off-console user switch is currently active.
        public var isScreenLocked: @Sendable () -> Bool
        public var logSubsystem: String

        public init(
            display: Display,
            gaps: Gaps = .none,
            rules: AppRuleTable = .empty,
            ownProcessID: pid_t,
            scope: Set<pid_t>? = nil,
            rescueFileURL: URL? = nil,
            sessionFileURL: URL? = nil,
            isTrusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
            isScreenLocked: @escaping @Sendable () -> Bool = { WindowEngine.isScreenLocked },
            logSubsystem: String
        ) {
            self.display = display
            self.gaps = gaps
            self.rules = rules
            self.ownProcessID = ownProcessID
            self.scope = scope
            self.rescueFileURL = rescueFileURL
            self.sessionFileURL = sessionFileURL
            self.isTrusted = isTrusted
            self.isScreenLocked = isScreenLocked
            self.logSubsystem = logSubsystem
        }

        /// True when tiling should manage `application` under this configuration.
        public func manages(_ application: Application) -> Bool {
            guard application.processID != ownProcessID else { return false }
            return scope?.contains(application.processID) ?? application.isRegular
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
        /// App bundle identifier used to evaluate per-app `[[rules]]` in `window-manager.toml`.
        public let bundleIdentifier: String?

        public init(processID: pid_t, isRegular: Bool, bundleIdentifier: String? = nil) {
            self.processID = processID
            self.isRegular = isRegular
            self.bundleIdentifier = bundleIdentifier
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
        static let trustCheck: DispatchTimeInterval = .seconds(2)
    }

    private static let logCategory = "window-manager"
    /// One queue for every engine of the process. Tiling that is switched off and on again
    /// makes a new engine, and the new one must not look at the windows before the old one has
    /// given them back: it would take the tiled frames for the frames the windows had.
    private static let sharedQueue = DispatchQueue(label: "com.sagmans.sweetmx.window-engine", qos: .userInteractive)

    private let queue = WindowEngine.sharedQueue
    private let onStop: @Sendable (StopCause) -> Void
    private let onWorkspaceChange: @Sendable (WorkspaceSummary) -> Void
    private var logger = Logger(.disabled)
    /// The run of tiling that is on; nil while tiling is off.
    private var run: TilingRun?
    private var trustTimer: DispatchSourceTimer?
    /// The answer of the run that is on to "may SweetMX still control this Mac".
    private var isTrusted: @Sendable () -> Bool = { false }

    /// True while macOS holds the lock screen active or switched off the active console session.
    public static var isScreenLocked: Bool {
        WindowServer.isScreenLocked
    }

    /// `onStop` and `onWorkspaceChange` run on the engine's queue and must not block.
    public init(
        onStop: @escaping @Sendable (StopCause) -> Void,
        onWorkspaceChange: @escaping @Sendable (WorkspaceSummary) -> Void = { _ in }
    ) {
        self.onStop = onStop
        self.onWorkspaceChange = onWorkspaceChange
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

    /// Runs crash rescue on `sharedQueue` at launch before any tiling run can start, restoring
    /// windows left hidden by an earlier crash or `SIGKILL` even if tiling starts off.
    public static func rescueOnLaunch(
        rescueFileURL: URL,
        display: Display?,
        logSubsystem: String,
        isTrusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
        isScreenLocked: @escaping @Sendable () -> Bool = { WindowEngine.isScreenLocked }
    ) {
        sharedQueue.async {
            let logger = Logger(subsystem: logSubsystem, category: Self.logCategory)
            let context = LaunchRescue.Context(
                rescueFileURL: rescueFileURL,
                isTrusted: isTrusted,
                isScreenLocked: isScreenLocked,
                queue: sharedQueue,
                logger: logger
            )
            LaunchRescue.restoreOnLaunch(context: context, display: display)
        }
    }

    /// Waits until every stop or launch rescue queued on `sharedQueue` is done, up to `timeout`.
    public static func waitForStops(timeout: DispatchTimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        sharedQueue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// An app started, was hidden, was shown, or (when `activated` is true) became frontmost.
    public func applicationChanged(_ application: Application, activated: Bool = false) {
        queue.async { self.run?.applicationChanged(application, activated: activated) }
    }

    /// Switches to the workspace holding a managed window of `processIDs` and focuses it.
    /// Skips work when `isCancelled()` is true (for example after a caller-side timeout).
    /// `completion` runs on the engine's queue with `true` when a managed window was focused.
    public func focusApplication(
        processIDs: Set<pid_t>,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        queue.async {
            guard !isCancelled() else {
                completion(false)
                return
            }
            completion(self.run?.focusApplication(processIDs: processIDs) ?? false)
        }
    }

    public func applicationTerminated(_ processID: pid_t) {
        queue.async { self.run?.detach(processID) }
    }

    public func displayChanged(_ display: Display) {
        queue.async { self.run?.moveTo(display) }
    }

    /// Pauses tiling reconciliation while the Mac sleeps, its displays sleep, the screen is
    /// locked, or Fast User Switching resigns the active console session.
    public func willSleep() {
        queue.async { self.run?.willSleep() }
    }

    /// Resumes tiling reconciliation after system wake, screen unlock, or console reactivation and
    /// applies any updated display topology once the session is unlocked.
    public func didWake(display: Display?) {
        queue.async { self.run?.didWake(display: display) }
    }

    /// Notifies the engine that macOS switched active Spaces (for native full-screen transitions).
    public func activeSpaceChanged() {
        queue.async { self.run?.activeSpaceChanged() }
    }

    /// Updates gaps after a live config reload and re-tiles visible windows to match.
    public func setGaps(_ gaps: Gaps) {
        queue.async { self.run?.setGaps(gaps) }
    }

    /// Updates per-app rules after a live config reload.
    public func setRules(_ rules: AppRuleTable) {
        queue.async { self.run?.setRules(rules) }
    }

    /// Runs `command` asynchronously without reading every window's frame back afterward.
    ///
    /// Used by production hotkey dispatch so keypresses never pay cross-process AX frame reads
    /// for a snapshot nobody inspects.
    public func perform(_ command: Command) {
        queue.async { self.run?.perform(command) }
    }

    public func perform(_ command: Command, completion: @escaping @Sendable (Snapshot) -> Void) {
        queue.async { completion(self.answer(to: command)) }
    }

    /// `perform` that returns when the last frame is applied. Never call it on the main actor.
    public func performAndWait(_ command: Command) -> Snapshot {
        queue.sync { answer(to: command) }
    }

    public func snapshot(completion: @escaping @Sendable (Snapshot) -> Void) {
        queue.async { completion(self.answer(to: nil)) }
    }

    /// `snapshot` that waits for the answer. Never call it on the main actor.
    public func snapshotAndWait() -> Snapshot {
        queue.sync { answer(to: nil) }
    }

    // MARK: - On the queue

    private func begin(_ configuration: Configuration, _ running: [Application]) {
        guard run == nil else { return }
        logger = Logger(subsystem: configuration.logSubsystem, category: Self.logCategory)
        guard configuration.isTrusted() else {
            logger.error("Window tiling not started: operation=start cause=permission-missing")
            onStop(.permissionMissing)
            return
        }
        Accessibility.limitMessageTime()
        // Seed deferred crash-rescue records without flashing hidden windows onto screen yet, so
        // `TilingRun` can adopt true pre-tiling frames directly during session replay.
        let rescueContext = LaunchRescue.Context(configuration: configuration, queue: queue, logger: logger)
        if let rescueContext {
            LaunchRescue.prepareForTiling(context: rescueContext)
        }
        CrashRescue.configure(fileURL: configuration.rescueFileURL)
        CrashRescue.install()

        let (initialSession, sessionWriter) = prepareSession(for: configuration.sessionFileURL)
        let run = TilingRun(
            configuration,
            queue: queue,
            logger: logger,
            sessionWriter: sessionWriter,
            onPermissionDoubt: { [weak self] in self?.checkTrust() },
            onWorkspaceChange: onWorkspaceChange
        )
        self.run = run
        run.start(with: running, session: initialSession)
        watchTrust(configuration.isTrusted)
    }

    private func prepareSession(for url: URL?) -> (WMSessionSnapshot?, SessionWriter?) {
        guard let url else { return (nil, nil) }
        let initialSession: WMSessionSnapshot?
        let initiallyUnsafe: Bool
        switch SessionStore.load(from: url) {
        case .missing:
            initialSession = nil
            initiallyUnsafe = false
        case let .valid(snapshot):
            initialSession = snapshot
            initiallyUnsafe = false
        case .corrupt:
            logger.error("Ignoring corrupt window session snapshot: operation=session-load")
            initialSession = nil
            initiallyUnsafe = false
        case .unsafe:
            logger.error("Refused unsafe window session snapshot: operation=session-load")
            initialSession = nil
            initiallyUnsafe = true
        }
        let writer = SessionWriter(fileURL: url, initiallyUnsafe: initiallyUnsafe, logger: logger)
        return (initialSession, writer)
    }

    private func end() {
        guard let run else { return }
        self.run = nil
        trustTimer?.cancel()
        trustTimer = nil
        let stranded = run.end()
        // In this order, so no window is off both lists of the crash rescue for a moment.
        StrandedWindows.add(stranded, display: run.currentDisplay, retryOn: queue)
        CrashRescue.remember([], slot: .hidden, clampTo: run.currentDisplay)
        logger.info("Window tiling stopped: operation=stop windows=\(run.windowCount, privacy: .public) stranded=\(stranded.count, privacy: .public)")
    }

    private func watchTrust(_ isTrusted: @escaping @Sendable () -> Bool) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Timing.trustCheck, repeating: Timing.trustCheck)
        timer.setEventHandler { [weak self] in self?.checkTrust() }
        timer.resume()
        trustTimer = timer
        self.isTrusted = isTrusted
    }

    /// Without the permission the engine stops and says why; the caller tells the user. It
    /// still asks every window to go back: the system refuses each message at once when the
    /// permission is really gone, and a window that can still be reached is not left hidden.
    private func checkTrust() {
        guard let run, !isTrusted() else { return }
        logger.error("Window tiling stops: operation=trust-check cause=permission-missing windows=\(run.windowCount, privacy: .public)")
        end()
        onStop(.permissionMissing)
    }

    /// Runs a command, when there is one and tiling is on, and says what the engine holds then.
    private func answer(to command: Command?) -> Snapshot {
        guard let run else { return Snapshot(state: nil, windows: []) }
        if let command {
            run.perform(command)
        }
        return run.report()
    }
}
