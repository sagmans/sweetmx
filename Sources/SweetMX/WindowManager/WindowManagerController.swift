import AppKit
import OSLog
import WMCore
import WMPlatform

/// Owns the window manager inside the app: it starts and stops the engine, tells it which apps
/// run and where the display is, and keeps the user's choice.
///
/// The engine does all work with windows on its own queue. This type only passes news to it, so
/// nothing here can make app search or the clipboard history wait for a window.
final class WindowManagerController {
    enum Status: Equatable {
        case off
        case on
        /// The user wants tiling, but SweetMX may not control this Mac.
        case needsPermission
    }

    /// Outcome of a config load or reload attempt.
    enum ConfigReloadOutcome: Equatable {
        case applied(WMConfig)
        case failed(String)
    }

    /// Formatted workspace status rendered in the macOS menu bar and SweetMX dropdown menu.
    struct WorkspaceIndicator: Equatable {
        let menuBarLabel: String
        let menuStatusLine: String
    }

    /// A new key, not the one the first switch wrote: that switch did nothing, so a choice made
    /// with it was never a choice to have windows moved.
    static let preferenceKey = "WindowManager.tiling"
    static let configFileName = "window-manager.toml"
    static let rescueFileName = "wm-rescue.json"

    private enum ConfigOperation: String {
        case start
        case reload
    }

    private enum Timing {
        /// How long quitting waits for windows to go back. A hung app must not keep SweetMX alive.
        static let restoreLimit: DispatchTimeInterval = .seconds(2)
        /// Upper bound on waiting for the engine queue to focus an already-running app from
        /// App Search, so a slow window never stalls launcher selection.
        static let focusSwitchLimit: Duration = .milliseconds(500)
    }

    /// The signals that ask a process to end. The default action ends it at once, with hidden
    /// windows still hidden, so they are handled: windows go back first.
    private static let endSignals = [SIGTERM, SIGINT, SIGHUP]
    /// Posted by the system when the user unlocks the screen. While it is locked no app answers
    /// for its windows, so what changed in that time is found afterward.
    private static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    private(set) var status = Status.off {
        didSet {
            guard status != oldValue else { return }
            onStatusChange?(status)
        }
    }

    /// The last config load or reload failure while tiling is on; nil when the active config is clean.
    private(set) var lastConfigError: String? {
        didSet {
            guard lastConfigError != oldValue else { return }
            onConfigErrorChange?(lastConfigError)
        }
    }

    /// Active workspace indicator while tiling is on; nil while tiling is off.
    private(set) var workspaceIndicator: WorkspaceIndicator? {
        didSet {
            guard workspaceIndicator != oldValue else { return }
            onWorkspaceIndicatorChange?(workspaceIndicator)
        }
    }

    /// Mutually exclusive trackpad gesture notice surfaced in the status menu while tiling is on.
    var gestureNotice: GestureNotice {
        gestureCoordinator.notice
    }

    /// Called on every change of `status`, so the menu always shows what is true.
    var onStatusChange: ((Status) -> Void)?
    /// Called when a config error appears or clears, so the menu shows or hides the error line.
    var onConfigErrorChange: ((String?) -> Void)?
    /// Called whenever the menu bar / dropdown workspace indicator changes or clears.
    var onWorkspaceIndicatorChange: ((WorkspaceIndicator?) -> Void)?
    /// Called whenever trackpad gesture conflict or unavailability state changes.
    var onGestureNoticeChange: ((GestureNotice) -> Void)?
    /// Supplies SweetMX's active launcher shortcuts so colliding bindings are rejected with the owner name.
    var reservedShortcuts: () -> [ReservedShortcut] = { ReservedShortcut.defaults }
    /// Called immediately when a bound window manager hotkey fires, before any window movement begins.
    var onHotkeyDispatched: ((KeyChord, BindingAction) -> Void)?
    /// Called immediately when a bound trackpad gesture dispatches, carrying recognition uptime ns.
    var onGestureDispatched: ((TrackpadGesture, BindingAction, UInt64) -> Void)?

    private let preferences: UserDefaults
    private let fileManager: FileManager
    private let logger = Logger(subsystem: LogSubsystem.name, category: "window-manager")
    private let keyRegistry = KeyRegistry(logSubsystem: LogSubsystem.name)
    private let gestureCoordinator: GestureCoordinator
    /// Read by the development control, which asks the engine for its state.
    private(set) var engine: WindowEngine?
    /// Active engine configuration while tiling is on; shares the exact app-management predicate.
    private var activeEngineConfiguration: WindowEngine.Configuration?
    /// Active validated config while tiling is on; nil while off or after a failed initial load.
    private(set) var activeConfig: WMConfig?
    /// Latest grid cell and zoom depth reported by the running engine.
    private var currentWorkspaceSummary: WorkspaceSummary?
    /// Counts the engines made, so a late message from an old one is not taken for the new one.
    private var engineCount = 0
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var signalSources: [DispatchSourceSignal] = []

    /// Number of window manager hotkeys currently registered with Carbon.
    var activeBindingsCount: Int {
        keyRegistry.activeTable.keyEntries.count
    }

    /// Number of trackpad gestures currently bound from `window-manager.toml`.
    var activeGestureBindingsCount: Int {
        gestureCoordinator.activeBindingsCount
    }

    /// Current runtime status of the multitouch gesture monitor.
    var touchStatus: TouchMonitor.Status {
        gestureCoordinator.touchStatus
    }

    /// Number of validated per-app rules currently active from `window-manager.toml`.
    var activeRulesCount: Int {
        activeConfig?.rules.count ?? 0
    }

    /// Active workspace name/coordinate mapping, falling back to built-in defaults before load.
    var activeWorkspaces: WorkspaceMap {
        activeConfig?.workspaces ?? .defaults
    }

    /// What a check may change about the next start. A value with release defaults, so this
    /// type holds no code that exists in development builds only.
    struct Overrides {
        /// Only these processes are managed, so a live check never moves a window that holds
        /// someone's work. Nil: every app in the Dock.
        var scope: Set<pid_t>?
        /// True while a check acts out a withdrawn permission. The real one is not touched.
        var permissionWithdrawn: @Sendable () -> Bool = { false }
    }

    var overrides = Overrides()

    init(preferences: UserDefaults = .standard, fileManager: FileManager = .default) {
        self.preferences = preferences
        self.fileManager = fileManager
        gestureCoordinator = GestureCoordinator(preferences: preferences, logSubsystem: LogSubsystem.name)
        gestureCoordinator.onNoticeChange = { [weak self] notice in
            self?.onGestureNoticeChange?(notice)
        }
    }

    /// Re-inspects macOS trackpad preferences (read-only) so the menu guidance item disappears
    /// immediately once the user disables conflicting system gestures in System Settings.
    func refreshGestureConflicts() {
        guard status == .on else { return }
        gestureCoordinator.refreshConflicts()
    }

    /// Description of an active window manager binding for `chord`, or nil if unbound.
    func activeBindingDescription(for chord: KeyChord) -> String? {
        guard let action = keyRegistry.activeTable.action(for: chord) else { return nil }
        return "Window Manager (\(action.canonicalText))"
    }

    /// Reloads `window-manager.toml` and atomically swaps active bindings, gaps, and per-app rules.
    ///
    /// On any parse, validation, conflict, or Carbon registration error, the previously active
    /// bindings, gaps, and rules remain untouched and one error is recorded and returned.
    @discardableResult
    func reloadConfig() -> ConfigReloadOutcome {
        guard let engine else {
            return .failed("the window manager is off")
        }
        let previousGaps = activeConfig?.gaps ?? .none
        let previousRules = activeConfig?.rules ?? .empty
        let outcome = applyConfigFromDisk(operation: .reload)
        if case let .applied(loaded) = outcome {
            if loaded.gaps != previousGaps {
                engine.setGaps(loaded.gaps)
            }
            if loaded.rules != previousRules {
                engine.setRules(loaded.rules)
            }
            gestureCoordinator.apply(loaded.bindings, interactiveEnable: false)
            refreshWorkspaceIndicator()
        }
        return outcome
    }

    /// Switches to the workspace holding a managed window of a running app at `bundlePath`.
    /// Returns `false` when tiling is off, the app owns no managed window, or the engine queue
    /// does not answer within `Timing.focusSwitchLimit`, so App Search falls back cleanly.
    func focusRunningApplication(atBundlePath bundlePath: String) async -> Bool {
        guard status == .on, let engine, let engineConfig = activeEngineConfiguration else { return false }
        // Compare normalized resolved paths (not URLs): symlinked bundles like Safari differ in
        // `hasDirectoryPath` between `URL(fileURLWithPath:)` and `NSRunningApplication.bundleURL`.
        let wantedPath = Self.normalizedPath(URL(fileURLWithPath: bundlePath, isDirectory: true))
        let processIDs = Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            guard !app.isTerminated,
                  engineConfig.manages(Self.application(app)),
                  let bundleURL = app.bundleURL,
                  Self.normalizedPath(bundleURL) == wantedPath
            else { return nil }
            return app.processIdentifier
        })
        guard !processIDs.isEmpty else { return false }
        return await focusWithTimeout(engine: engine, processIDs: processIDs)
    }

    private static func normalizedPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func focusWithTimeout(engine: WindowEngine, processIDs: Set<pid_t>) async -> Bool {
        let cancelToken = TimeoutCancelToken()
        return await withCallbackTimeout(
            for: Timing.focusSwitchLimit,
            onTimeout: false,
            onCancel: { cancelToken.cancel() },
            start: { resolve in
                engine.focusApplication(
                    processIDs: processIDs,
                    isCancelled: { cancelToken.isCancelled },
                    completion: { handled in
                        DispatchQueue.main.async { MainActor.assumeIsolated { resolve(handled) } }
                    }
                )
            }
        )
    }

    /// Restores any windows left hidden on disk by an earlier crash or `SIGKILL` before tiling
    /// starts, regardless of whether the window manager preference is currently on or off.
    func rescueCrashedWindowsOnLaunch() {
        WindowEngine.rescueOnLaunch(
            rescueFileURL: rescueFileURL(),
            display: Display.current(),
            logSubsystem: LogSubsystem.name,
            isTrusted: trustCheck()
        )
    }

    /// Starts tiling at launch when the user chose it earlier. It never asks for the permission:
    /// a prompt at launch would come from nothing the user did.
    func startIfChosen() {
        guard preferences.bool(forKey: Self.preferenceKey) else { return }
        enable(interactive: false)
    }

    /// Turns tiling on. `interactive` is true only when the user clicked the menu switch directly,
    /// allowing macOS to prompt for Accessibility permission and surfacing one-time trackpad
    /// conflict guidance. `remember` is false for a change that must not outlive this run.
    func enable(interactive: Bool, remember: Bool = true) {
        if remember {
            preferences.set(true, forKey: Self.preferenceKey)
        }
        start(interactive: interactive)
    }

    /// Turns tiling off and gives every tiled window back. `whenStopped` runs after the windows
    /// went back, or at once when nothing was tiled.
    func disable(remember: Bool = true, whenStopped: @escaping @Sendable () -> Void = {}) {
        if remember {
            preferences.set(false, forKey: Self.preferenceKey)
        }
        stop(whenStopped: whenStopped)
    }

    /// Gives every window back before the process ends. It waits, for a bounded time, also
    /// for a stop that was asked for a moment ago and whose windows are still on their way.
    func stopForExit() {
        let restored = engine?.stopAndWait(timeout: Timing.restoreLimit) ?? WindowEngine.waitForStops(timeout: Timing.restoreLimit)
        if !restored {
            logger.error("Windows not restored in time: operation=stop-for-exit")
        }
        tearDown(forExit: true)
        status = .off
    }

    private func start(interactive: Bool) {
        guard engine == nil else { return }
        guard isTrusted(prompt: interactive) else {
            logger.error("Window tiling not started: operation=start cause=permission-missing")
            status = .needsPermission
            return
        }
        guard let display = Display.current() else {
            logger.error("Window tiling not started: operation=start cause=no-display")
            status = .off
            return
        }
        engineCount += 1
        let number = engineCount
        let initialConfig: (gaps: Gaps, rules: AppRuleTable) = if case let .applied(loaded) = applyConfigFromDisk(operation: .start) {
            (loaded.gaps, loaded.rules)
        } else {
            (.none, .empty)
        }
        // Dispatch onto DispatchQueue.main directly so rapid workspace switches always deliver in
        // strict FIFO order without reordering stale indicators.
        let engine = WindowEngine(
            onStop: { [weak self] cause in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.engineStopped(cause, number: number) } }
            },
            onWorkspaceChange: { [weak self] summary in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.workspaceSummaryChanged(summary, number: number) } }
            }
        )
        let engineConfig = configuration(display: display, gaps: initialConfig.gaps, rules: initialConfig.rules)
        self.engine = engine
        activeEngineConfiguration = engineConfig
        keyRegistry.onAction = { [weak self] chord, action in
            self?.handleHotkey(chord: chord, action: action)
        }
        gestureCoordinator.onAction = { [weak self] gesture, action, recognizedAtNs in
            self?.handleGesture(gesture: gesture, action: action, recognizedAtNs: recognizedAtNs)
        }
        engine.start(engineConfig, applications: NSWorkspace.shared.runningApplications.map(Self.application))
        observeSystemEvents(engine)
        observeEndSignals()
        currentWorkspaceSummary = WorkspaceSummary(coord: .origin, zoomDepth: 0)
        status = .on
        if let bindings = activeConfig?.bindings {
            gestureCoordinator.apply(bindings, interactiveEnable: interactive)
        }
        refreshWorkspaceIndicator()
    }

    private func stop(whenStopped: @escaping @Sendable () -> Void) {
        if let engine {
            engine.stop(completion: whenStopped)
        } else {
            whenStopped()
        }
        tearDown()
        status = .off
    }

    /// The engine stopped by itself. It asked every window to go back first; with the
    /// permission really gone the system refused, and the windows stay where they were.
    private func engineStopped(_ cause: WindowEngine.StopCause, number: Int) {
        guard engine != nil, number == engineCount else { return }
        tearDown()
        switch cause {
        case .permissionMissing: status = .needsPermission
        }
    }

    private func workspaceSummaryChanged(_ summary: WorkspaceSummary, number: Int) {
        guard engine != nil, number == engineCount else { return }
        currentWorkspaceSummary = summary
        refreshWorkspaceIndicator()
    }

    private func refreshWorkspaceIndicator() {
        guard status == .on, let summary = currentWorkspaceSummary else {
            workspaceIndicator = nil
            return
        }
        let workspaces = activeWorkspaces
        workspaceIndicator = WorkspaceIndicator(
            menuBarLabel: workspaces.menuBarLabel(for: summary),
            menuStatusLine: workspaces.menuStatusLine(for: summary)
        )
    }

    private func tearDown(forExit: Bool = false) {
        keyRegistry.onAction = nil
        keyRegistry.stop()
        gestureCoordinator.onAction = nil
        gestureCoordinator.stop(forExit: forExit)
        activeConfig = nil
        lastConfigError = nil
        currentWorkspaceSummary = nil
        workspaceIndicator = nil
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        signalSources.forEach { $0.cancel() }
        signalSources = []
        Self.endSignals.forEach { signal($0, SIG_DFL) }
        activeEngineConfiguration = nil
        engine = nil
    }

    private func trustCheck() -> @Sendable () -> Bool {
        let withdrawn = overrides.permissionWithdrawn
        return { AXIsProcessTrusted() && !withdrawn() }
    }

    private func configuration(display: Display, gaps: Gaps, rules: AppRuleTable) -> WindowEngine.Configuration {
        WindowEngine.Configuration(
            display: display,
            gaps: gaps,
            rules: rules,
            ownProcessID: ProcessInfo.processInfo.processIdentifier,
            scope: overrides.scope,
            rescueFileURL: rescueFileURL(),
            isTrusted: trustCheck(),
            logSubsystem: LogSubsystem.name
        )
    }

    private func applyConfigFromDisk(operation: ConfigOperation) -> ConfigReloadOutcome {
        let loaded: WMConfig
        do {
            loaded = try loadConfigFromDisk()
        } catch {
            let message = error.formatted(file: Self.configFileName)
            reportConfigError(message, operation: operation)
            return .failed(message)
        }
        do {
            try keyRegistry.apply(loaded.bindings)
        } catch {
            reportConfigError(error.description, operation: operation)
            return .failed(error.description)
        }
        activeConfig = loaded
        lastConfigError = nil
        logger.info("Window manager config applied: operation=\(operation.rawValue, privacy: .public) bindings=\(loaded.bindings.count, privacy: .public)")
        return .applied(loaded)
    }

    private func handleHotkey(chord: KeyChord, action: BindingAction) {
        onHotkeyDispatched?(chord, action)
        dispatchBindingAction(action)
    }

    private func handleGesture(gesture: TrackpadGesture, action: BindingAction, recognizedAtNs: UInt64) {
        guard status == .on else { return }
        onGestureDispatched?(gesture, action, recognizedAtNs)
        dispatchBindingAction(action)
    }

    private func dispatchBindingAction(_ action: BindingAction) {
        switch action {
        case let .command(command):
            engine?.perform(command)
        case .reloadConfig:
            // Defer disk read and Carbon re-registration off the active input callback.
            DispatchQueue.main.async { [weak self] in _ = self?.reloadConfig() }
        }
    }

    private func loadConfigFromDisk() throws(ConfigError) -> WMConfig {
        let reserved = reservedShortcuts()
        let url = configURL()
        if let text = try ConfigFile.read(atPath: url.path) {
            return try WMConfig.parse(text, reserved: reserved)
        }
        return try WMConfig.defaults(reserved: reserved)
    }

    private func dataDirectoryURL() -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
        return appSupport.appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
    }

    private func configURL() -> URL {
        dataDirectoryURL().appendingPathComponent(Self.configFileName)
    }

    private func rescueFileURL() -> URL {
        dataDirectoryURL().appendingPathComponent(Self.rescueFileName)
    }

    private func reportConfigError(_ message: String, operation: ConfigOperation) {
        lastConfigError = message
        logger.error("Window manager config failed: operation=\(operation.rawValue, privacy: .public) error=\(message, privacy: .private)")
    }

    private func isTrusted(prompt: Bool) -> Bool {
        guard !overrides.permissionWithdrawn() else { return false }
        // The system shows its own request, which names SweetMX and opens the right settings.
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    private nonisolated static func application(_ running: NSRunningApplication) -> WindowEngine.Application {
        WindowEngine.Application(
            processID: running.processIdentifier,
            isRegular: running.activationPolicy == .regular,
            bundleIdentifier: running.bundleIdentifier
        )
    }

    // MARK: - News for the engine

    private func observeSystemEvents(_ engine: WindowEngine) {
        let workspace = NSWorkspace.shared.notificationCenter
        let changes = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
        ]
        for name in changes {
            let activated = name == NSWorkspace.didActivateApplicationNotification
            observe(name, in: workspace) { notification in
                guard let running = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                engine.applicationChanged(Self.application(running), activated: activated)
            }
        }
        observe(NSWorkspace.didTerminateApplicationNotification, in: workspace) { notification in
            guard let running = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            engine.applicationTerminated(running.processIdentifier)
        }
        observe(NSWorkspace.willSleepNotification, in: workspace) { [weak self] _ in
            engine.willSleep()
            MainActor.assumeIsolated { self?.gestureCoordinator.pauseForSleep() }
        }
        observe(NSWorkspace.screensDidSleepNotification, in: workspace) { [weak self] _ in
            engine.willSleep()
            MainActor.assumeIsolated { self?.gestureCoordinator.resetRecognizer() }
        }
        observe(NSWorkspace.didWakeNotification, in: workspace) { [weak self] _ in
            MainActor.assumeIsolated {
                engine.didWake(display: Display.current())
                self?.gestureCoordinator.resumeAfterWake()
            }
        }
        observe(NSWorkspace.screensDidWakeNotification, in: workspace) { [weak self] _ in
            MainActor.assumeIsolated {
                engine.didWake(display: Display.current())
                self?.gestureCoordinator.resetRecognizer()
            }
        }
        observe(NSWorkspace.activeSpaceDidChangeNotification, in: workspace) { _ in
            engine.activeSpaceChanged()
        }
        observe(Self.screenUnlocked, in: DistributedNotificationCenter.default()) { [weak self] _ in
            MainActor.assumeIsolated {
                engine.didWake(display: Display.current())
                self?.gestureCoordinator.resetRecognizer()
            }
        }
        observe(NSApplication.didChangeScreenParametersNotification, in: .default) { _ in
            MainActor.assumeIsolated {
                guard let display = Display.current() else { return }
                engine.displayChanged(display)
            }
        }
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter, _ handler: @escaping @Sendable (Notification) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: handler)))
    }

    private func observeEndSignals() {
        for number in Self.endSignals {
            // Ignored for the default action only; the source below still sees the signal.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.logger.notice("Ending on a signal: signal=\(number, privacy: .public)")
                    // Windows first, in case the normal way to quit is held up; then quit as
                    // the menu does, so the clipboard history is saved too.
                    self?.stopForExit()
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }
}
