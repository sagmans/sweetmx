// Main-actor window manager lifecycle controller composing config, system event, and gesture collaborators.
//
// Delegates `window-manager.toml` / Carbon hotkey ownership to `WMConfigController`, macOS system
// observers to `WMSystemEventBridge`, and trackpad recognition to `GestureCoordinator` while all
// Accessibility window operations execute off-main inside `WMPlatform.WindowEngine`.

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
    /// Distinguishes disabled intent from enabled intent blocked by missing Accessibility permission.
    enum Status: Equatable {
        case off
        case on
        /// The user wants tiling, but SweetMX may not control this Mac.
        case needsPermission
    }

    /// Formatted workspace status: compact label for the menu bar and full line for the dropdown menu.
    struct WorkspaceIndicator: Equatable {
        let menuBarLabel: String
        let menuStatusLine: String
    }

    /// A new key, not the one the first switch wrote: that switch did nothing, so a choice made
    /// with it was never a choice to have windows moved.
    static let preferenceKey = "WindowManager.tiling"

    private enum Timing {
        /// How long quitting waits for windows to go back. A hung app must not keep SweetMX alive.
        static let restoreLimit: DispatchTimeInterval = .seconds(2)
        /// Upper bound on waiting for the engine queue to focus an already-running app from
        /// App Search, so a slow window never stalls launcher selection.
        static let focusSwitchLimit: Duration = .milliseconds(500)
    }

    private(set) var status = Status.off {
        didSet {
            guard status != oldValue else { return }
            onStatusChange?(status)
        }
    }

    /// Active workspace indicator while tiling is on; nil while tiling is off.
    private(set) var workspaceIndicator: WorkspaceIndicator? {
        didSet {
            guard workspaceIndicator != oldValue else { return }
            onWorkspaceIndicatorChange?(workspaceIndicator)
        }
    }

    /// Called on every change of `status`, so the menu always shows what is true.
    var onStatusChange: ((Status) -> Void)?
    /// Called whenever the menu bar / dropdown workspace indicator changes or clears.
    var onWorkspaceIndicatorChange: ((WorkspaceIndicator?) -> Void)?

    /// Called immediately when a bound window manager hotkey fires, before any window movement begins.
    var onHotkeyDispatched: ((KeyChord, BindingAction) -> Void)?
    /// Called immediately when a bound trackpad gesture dispatches, carrying recognition uptime ns.
    var onGestureDispatched: ((TrackpadGesture, BindingAction, UInt64) -> Void)?

    /// Exposed read-only so `WindowManagerMenu`, `DevelopmentControl`, and `AppDelegate` read and
    /// observe config state and Carbon hotkey bindings directly without pass-through relays.
    let config: WMConfigController
    /// Exposed read-only so `WindowManagerMenu` and `DevelopmentControl` read and observe gesture
    /// status and conflict notices directly without pass-through relays.
    let gestures: GestureCoordinator
    /// Read by the development control, which asks the engine for its state.
    private(set) var engine: WindowEngine?

    private let preferences: UserDefaults
    private let logger = Logger(subsystem: LogSubsystem.name, category: "window-manager")
    private let eventBridge = WMSystemEventBridge()
    /// Active engine configuration while tiling is on; shares the exact app-management predicate.
    private var activeEngineConfiguration: WindowEngine.Configuration?
    /// Latest grid cell and zoom depth reported by the running engine.
    private var currentWorkspaceSummary: WorkspaceSummary?
    /// Counts the engines made, so a late message from an old one is not taken for the new one.
    private var engineCount = 0

    /// What a check may change about the next start. A value with release defaults, so this
    /// type holds no code that exists in development builds only.
    struct Overrides {
        /// Only these processes are managed, so a live check never moves a window that holds
        /// someone's work. Nil: every app in the Dock.
        var scope: Set<pid_t>?
        /// True while a check acts out a withdrawn permission. The real one is not touched.
        var permissionWithdrawn: @Sendable () -> Bool = { false }
        /// True while a check acts out a locked screen. The real session lock state is unchanged.
        var screenLocked: @Sendable () -> Bool = { false }
    }

    var overrides = Overrides()

    init(preferences: UserDefaults = .standard, fileManager: FileManager = .default) {
        self.preferences = preferences
        config = WMConfigController(fileManager: fileManager)
        gestures = GestureCoordinator(preferences: preferences, logSubsystem: LogSubsystem.name)
    }

    /// Re-inspects macOS trackpad preferences (read-only) so the menu guidance item disappears
    /// immediately once the user disables conflicting system gestures in System Settings.
    func refreshGestureConflicts() {
        guard status == .on else { return }
        gestures.refreshConflicts()
    }

    /// Reloads `window-manager.toml` and atomically swaps active bindings, gaps, and per-app rules.
    ///
    /// On any parse, validation, conflict, or Carbon registration error, the previously active
    /// bindings, gaps, and rules remain untouched and one error is recorded and returned.
    @discardableResult
    func reloadConfig() -> WMConfigController.ReloadOutcome {
        guard let engine else {
            return .failed("the window manager is off")
        }
        let previousGaps = config.activeGaps
        let previousRules = config.activeRules
        let outcome = config.applyFromDisk(operation: .reload)
        if case let .applied(loaded) = outcome {
            if loaded.gaps != previousGaps {
                engine.setGaps(loaded.gaps)
            }
            if loaded.rules != previousRules {
                engine.setRules(loaded.rules)
            }
            gestures.apply(loaded.bindings, interactiveEnable: false)
            refreshWorkspaceIndicator()
        }
        return outcome
    }

    /// Switches to the workspace holding a managed window of a running app at `bundlePath`.
    /// Returns `false` when tiling is off, the app owns no managed window, or the engine queue
    /// does not answer within `Timing.focusSwitchLimit`, so App Search falls back cleanly.
    func focusRunningApplication(atBundlePath bundlePath: String) async -> Bool {
        guard status == .on, let engine, let engineConfig = activeEngineConfiguration else { return false }
        let processIDs = WMSystemEventBridge.matchingProcessIDs(bundlePath: bundlePath) { engineConfig.manages($0) }
        guard !processIDs.isEmpty else { return false }
        return await focusWithTimeout(engine: engine, processIDs: processIDs)
    }

    /// Restores any windows left hidden on disk by an earlier crash or `SIGKILL` before tiling
    /// starts, regardless of whether the window manager preference is currently on or off.
    func rescueCrashedWindowsOnLaunch() {
        WindowEngine.rescueOnLaunch(
            rescueFileURL: config.rescueFileURL(),
            display: Display.current(),
            logSubsystem: LogSubsystem.name,
            isTrusted: trustCheck(),
            isScreenLocked: screenLockCheck()
        )
    }

    /// Coordinates crash rescue and tiling startup at launch.
    ///
    /// When the user chose tiling and Accessibility plus a display are ready, `start(interactive:)`
    /// starts `WindowEngine` directly so deferred crash-rescue records are adopted during session
    /// replay without flashing hidden windows onto Workspace 1. Otherwise runs standalone crash
    /// rescue without touching `wm-session.json`.
    func startOnLaunch() {
        if preferences.bool(forKey: Self.preferenceKey) {
            start(interactive: false)
        }
        if engine == nil {
            rescueCrashedWindowsOnLaunch()
        }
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

    // MARK: - Engine Lifecycle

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
        _ = config.applyFromDisk(operation: .start)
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
        let engineConfig = config.makeEngineConfiguration(
            display: display,
            scope: overrides.scope,
            isTrusted: trustCheck(),
            isScreenLocked: screenLockCheck()
        )
        self.engine = engine
        activeEngineConfiguration = engineConfig
        config.onAction = { [weak self] chord, action in
            self?.handleHotkey(chord: chord, action: action)
        }
        gestures.onAction = { [weak self] gesture, action, recognizedAtNs in
            self?.handleGesture(gesture: gesture, action: action, recognizedAtNs: recognizedAtNs)
        }
        // Register sleep/lock/unlock observers before enqueuing `engine.start` so an unlock
        // arriving right after a locked-at-launch defer is never missed.
        eventBridge.start(engine: engine, gestureCoordinator: gestures)
        engine.start(engineConfig, applications: NSWorkspace.shared.runningApplications.map(WMSystemEventBridge.application))
        // Seed origin immediately so the menu bar shows a label before the engine's first callback.
        currentWorkspaceSummary = WorkspaceSummary(coord: .origin, zoomDepth: 0)
        status = .on
        if let bindings = config.activeConfig?.bindings {
            gestures.apply(bindings, interactiveEnable: interactive)
        }
        refreshWorkspaceIndicator()
    }

    /// Tears down hotkeys, gestures, and observers immediately while window restoration runs asynchronously.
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
        let workspaces = config.activeWorkspaces
        workspaceIndicator = WorkspaceIndicator(
            menuBarLabel: workspaces.menuBarLabel(for: summary),
            menuStatusLine: workspaces.menuStatusLine(for: summary)
        )
    }

    private func tearDown(forExit: Bool = false) {
        config.stop()
        gestures.onAction = nil
        gestures.stop(forExit: forExit)
        currentWorkspaceSummary = nil
        workspaceIndicator = nil
        eventBridge.stop()
        activeEngineConfiguration = nil
        engine = nil
    }

    // MARK: - Helpers

    /// Runs `engine.focusApplication` under `Timing.focusSwitchLimit` and cancels queued work on timeout
    /// so a delayed switch never hijacks focus after App Search already fell back.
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

    /// Evaluated off-main by the engine on each action so mid-session permission revocations take effect.
    private func trustCheck() -> @Sendable () -> Bool {
        let withdrawn = overrides.permissionWithdrawn
        return { AXIsProcessTrusted() && !withdrawn() }
    }

    /// Evaluated off-main by the engine so live lock transitions and simulated lock faults both pause AX work.
    private func screenLockCheck() -> @Sendable () -> Bool {
        let forcedLock = overrides.screenLocked
        return { forcedLock() || WindowEngine.isScreenLocked }
    }

    /// Records dispatch telemetry before running the action so timings exclude AX execution.
    private func handleHotkey(chord: KeyChord, action: BindingAction) {
        onHotkeyDispatched?(chord, action)
        dispatchBindingAction(action)
    }

    /// Guards `status == .on` because an already-queued gesture callback can arrive right after disable.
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

    /// Checks simulated withdrawal first so automated fault checks never trigger a real system prompt.
    private func isTrusted(prompt: Bool) -> Bool {
        guard !overrides.permissionWithdrawn() else { return false }
        // The system shows its own request, which names SweetMX and opens the right settings.
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }
}
