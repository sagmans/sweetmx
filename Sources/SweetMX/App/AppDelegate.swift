// Application composition root coordinating phased startup, signal-safe exit flushing, and panel toggles.
//
// Delegates status-bar chrome and Global Shortcuts UI to `AppStatusMenuController` so startup phases,
// POSIX signal handling, and teardown stay concise and deterministic.

import AppKit
import OSLog
import WMCore

/// Composition root owning service startup order, graceful exit flushing, and floating panel toggles.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Shared OSLog category separating migration diagnostics from general launcher lifecycle logs.
    private static let migrationLogCategory = "migration"
    /// Process termination signals handled unconditionally so normal installs (`make install` /
    /// `pkill`) flush window layouts, app settings, clipboard history, and recent apps even when
    /// the window manager is off.
    private static let endSignals = [SIGTERM, SIGINT, SIGHUP]
    /// Fallback exit delay after flushing on a termination signal, in case AppKit menu tracking
    /// prevents `NSApp.terminate(nil)` from completing promptly.
    private static let forcedSignalExitDelay: DispatchTimeInterval = .seconds(1)

    /// Names the migration steps in the log so a filter can pick one.
    private enum MigrationStep: String {
        case staleTemps, folder, preferences
    }

    /// Linear lifecycle stages guarding graceful-exit flushing against duplicate runs or premature
    /// teardown when `RelaunchHandoff` aborts before services start.
    private enum LifecyclePhase {
        /// Awaiting `RelaunchHandoff`; services are not started and exit flushes are skipped.
        case launching
        /// Services are live and exit signal handlers are armed.
        case running
        /// Shutdown flush has begun so re-entrant termination signals or AppKit callbacks no-op.
        case terminating
    }

    private var hotkeyManager: HotkeyManager?
    private var appSettingsStore: AppSettingsStore?
    private var launcher: LauncherController?
    private var scratchpad: ScratchpadController?
    private var appIndexer: ApplicationIndexer?
    private var clipboardManager: ClipboardManager?
    private var statusMenuController: AppStatusMenuController?
    private var signalSources: [DispatchSourceSignal] = []
    private var lifecyclePhase: LifecyclePhase = .launching
    /// Created eagerly so status-menu items and debug hooks can bind before tiling or update checks start.
    private let windowManager = WindowManagerController()
    private let updateController = UpdateController()

    #if DEBUG
        /// Lets `wmctl` drive this build; see `DevelopmentControl`.
        private var developmentControl: DevelopmentControl?
    #endif

    private let logger = Logger(
        subsystem: LogSubsystem.name,
        category: "app"
    )

    func applicationDidFinishLaunching(_: Notification) {
        logger.info("SweetMX launched")
        // A relaunch starts this copy before the old one quits; setup waits so only one instance owns
        // the shortcuts and history files.
        Task {
            switch await RelaunchHandoff.waitForPreviousInstance(arguments: CommandLine.arguments) {
            case .ready: startServices()
            case .previousStillRunning: NSApp.terminate(nil)
            }
        }
    }

    func applicationWillTerminate(_: Notification) {
        logger.info("SweetMX terminating")
        flushAllStateForExit()
        tearDownEndSignalHandlers()
    }

    // MARK: - Startup Phases

    /// Runs ordered main-actor setup once any previous relaunched instance has exited.
    private func startServices() {
        // Covers setup on the main actor only; the scan and history load that it starts have their own intervals.
        let signpost = PerformanceSignposts.begin(PerformanceSignposts.Name.startup)
        defer { signpost.end() }

        let settings = bootstrapPersistenceAndLifecycle()
        let launcher = startLauncherServices()
        let hotkeyManager = startHotkeysAndStatusMenu(settings: settings, launcher: launcher)
        startWindowManager(launcher: launcher, hotkeyManager: hotkeyManager)
        // Starts last so launcher responsiveness is untouched and AppSettingsStore has replayed settings.
        updateController.start()
    }

    /// Runs legacy data migration, bootstraps durable settings, and arms POSIX exit signal handlers.
    private func bootstrapPersistenceAndLifecycle() -> AppSettingsStore {
        // Before any store loads, so none reads the new, still empty location first.
        logMigration(LegacyDataMigration().run())
        // Reconcile durable app settings right after migration and before services read defaults.
        let store = AppSettingsStore()
        store.bootstrap()
        appSettingsStore = store
        lifecyclePhase = .running
        installEndSignalHandlers()
        return store
    }

    /// Builds the launcher UI first so typing never waits on indexing or clipboard loading.
    private func startLauncherServices() -> LauncherController {
        let launcher = LauncherController(model: LauncherModel())
        launcher.setInProcessPasteTargetProvider { [weak self] in self?.scratchpad }
        self.launcher = launcher

        let indexer = ApplicationIndexer(scanSynchronously: false)
        appIndexer = indexer
        launcher.setSearchService(SearchService(indexer: indexer))
        launcher.setFocusRunningAppHandler { [weak self] bundlePath in
            await self?.windowManager.focusRunningApplication(atBundlePath: bundlePath) ?? false
        }

        let clipboard = ClipboardManager(capturePreferences: .standard, loadSynchronously: false)
        clipboardManager = clipboard
        launcher.setClipboardManager(clipboard)

        // Start watching before the scan so an install during startup queues a refresh.
        indexer.startMonitoring()
        indexer.scanForApplicationsAsync { [weak launcher] apps in
            launcher?.prewarmAppIcons(applications: apps)
        }
        return launcher
    }

    /// Wires global shortcuts, reconciles Launch at Login, and installs the menu bar status item.
    private func startHotkeysAndStatusMenu(
        settings: AppSettingsStore,
        launcher: LauncherController
    ) -> HotkeyManager {
        let manager = HotkeyManager { [weak self] mode in
            switch mode {
            case .application: self?.toggleWindow(mode: .applications)
            case .clipboard: self?.toggleWindow(mode: .clipboard)
            case .scratchpad: self?.toggleScratchpad()
            }
        }
        manager.externalConflict = { [weak self] chord in
            self?.windowManager.config.activeBindingDescription(for: chord)
        }
        hotkeyManager = manager
        windowManager.config.reservedShortcuts = { [weak manager] in
            manager?.reservedShortcuts() ?? ReservedShortcut.defaults
        }

        let menuController = AppStatusMenuController(
            windowManager: windowManager,
            hotkeyManager: manager,
            updateController: updateController,
            actions: makeMenuActions(launcher: launcher)
        )
        statusMenuController = menuController
        menuController.reconcileLoginItem(with: settings)
        // The menu must be available even if macOS rejects every global shortcut.
        menuController.install()
        manager.start()
        menuController.refreshShortcutMenu()
        return manager
    }

    /// Attaches debug control socket (if DEBUG) and starts window tiling / crash rescue last so it
    /// never delays app search or clipboard history.
    private func startWindowManager(launcher: LauncherController, hotkeyManager: HotkeyManager) {
        #if DEBUG
            developmentControl = DevelopmentControl(
                controller: windowManager,
                launcherShortcuts: { [weak hotkeyManager] in
                    Dictionary(uniqueKeysWithValues: HotkeyMode.allCases.compactMap { mode in
                        hotkeyManager?.activePreset(for: mode).map { (mode.rawValue, $0.keyChord.displayName) }
                    })
                },
                menuBarTitle: { [weak self] in self?.statusMenuController?.menuBarTitle },
                menuWorkspaceLine: { [weak self] in self?.statusMenuController?.menuWorkspaceLine },
                exerciseLauncher: { [weak launcher] in
                    launcher?.show(mode: .applications)
                    launcher?.hide()
                }
            )
        #endif
        // Coordinate crash rescue with window manager session replay: replays directly when
        // tiling is on and ready, or rescues hidden windows cleanly without touching the saved
        // session when tiling is off or waiting on permission/display.
        windowManager.startOnLaunch()
    }

    /// Decouples status-menu actions from `AppDelegate` so menu chrome never retains startup orchestration.
    private func makeMenuActions(launcher: LauncherController) -> AppStatusMenuController.Actions {
        AppStatusMenuController.Actions(
            openAppSearch: { [weak self] in
                self?.appIndexer?.refreshIfMonitoringUnavailable()
                self?.openFromMenu(mode: .applications)
            },
            openClipboard: { [weak self] in self?.openFromMenu(mode: .clipboard) },
            openScratchpad: { [weak self] in
                // Let AppKit finish tracking the menu before the scratchpad takes keyboard focus.
                DispatchQueue.main.async { self?.ensureScratchpadController().show() }
            },
            quit: { NSApp.terminate(nil) },
            updateSearchShortcutHelp: { [weak launcher] help in launcher?.setSearchShortcutHelp(help) }
        )
    }

    /// Logs step results only, never contents or preference values. The free-text cause may hold
    /// paths, so it stays private; the domain and code are stable and safe to share.
    private func logMigration(_ report: LegacyDataMigration.Report) {
        let logger = Logger(subsystem: LogSubsystem.name, category: Self.migrationLogCategory)
        let steps: [(MigrationStep, LegacyDataMigration.StepResult)] = [
            (.staleTemps, report.staleTemps), (.folder, report.folder), (.preferences, report.preferences),
        ]
        for (step, result) in steps {
            if case let .failed(failure) = result {
                logger.error("Legacy migration step failed: step=\(step.rawValue, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public) cause=\(failure.detail, privacy: .private)")
            } else {
                logger.debug("Legacy migration step finished: step=\(step.rawValue, privacy: .public) result=\(String(describing: result), privacy: .public)")
            }
        }
    }

    // MARK: - Shutdown & Signals

    /// Idempotent graceful-exit flush shared by `SIGTERM`/`SIGINT`/`SIGHUP` and normal menu quit.
    private func flushAllStateForExit() {
        guard lifecyclePhase == .running else { return }
        lifecyclePhase = .terminating
        // Before the stores flush: windows are what the user sees first if quitting is cut short.
        windowManager.stopForExit()
        updateController.stop()
        hotkeyManager?.stop()
        // Flush scratchpad frame + Markdown before syncing settings so a debounced resize lands in app-settings.json.
        scratchpad?.flushPendingPersistence()
        appSettingsStore?.syncFromDefaultsAndSave()
        clipboardManager?.flushPendingPersistence()
        launcher?.flushPendingPersistence()
    }

    /// Switches termination signals from default abrupt exit to a main-actor `DispatchSource` so
    /// graceful flushing runs safely outside POSIX signal-handler restrictions.
    private func installEndSignalHandlers() {
        guard signalSources.isEmpty else { return }
        for number in Self.endSignals {
            // Ignored for the default action only; the DispatchSource below still delivers it.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleTerminationSignal(number)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// Flushes state on termination signals and stops modal loops (such as shortcut conflict alerts)
    /// that would otherwise block `NSApp.terminate(nil)`.
    private func handleTerminationSignal(_ number: Int32) {
        guard lifecyclePhase == .running else { return }
        logger.notice("Ending on a signal: signal=\(number, privacy: .public)")
        flushAllStateForExit()
        if NSApp.modalWindow != nil {
            NSApp.stopModal()
        }
        NSApp.terminate(nil)
        // If menu tracking delays `NSApp.terminate`, exit once all state is already on disk.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.forcedSignalExitDelay) {
            Darwin.exit(EXIT_SUCCESS)
        }
    }

    /// Cancels signal sources and restores default dispositions so teardown leaves no dangling handlers.
    private func tearDownEndSignalHandlers() {
        signalSources.forEach { $0.cancel() }
        signalSources = []
        Self.endSignals.forEach { signal($0, SIG_DFL) }
    }

    // MARK: - Panel Toggles

    private func openFromMenu(mode: SearchMode) {
        // Let AppKit finish tracking the menu before the launcher takes keyboard focus.
        DispatchQueue.main.async { [weak self] in self?.launcher?.show(mode: mode) }
    }

    /// Toggles the launcher panel, retrying app-index discovery only when opening app search because
    /// clipboard mode does not read the application index.
    private func toggleWindow(mode: SearchMode? = nil) {
        if mode != .clipboard {
            appIndexer?.refreshIfMonitoringUnavailable()
        }
        launcher?.toggle(mode: mode)
    }

    private func toggleScratchpad() {
        ensureScratchpadController().toggle()
    }

    /// Lazily constructs `ScratchpadController` on first use so startup and idle budgets stay flat.
    private func ensureScratchpadController() -> ScratchpadController {
        if let scratchpad {
            return scratchpad
        }
        let created = ScratchpadController()
        scratchpad = created
        return created
    }
}
