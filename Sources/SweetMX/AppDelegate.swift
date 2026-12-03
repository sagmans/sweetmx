import AppKit
import OSLog
import WMCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// Menu bar artwork drawn from the SweetMX logo, so the status item reads as
    /// this app instead of a generic placeholder glyph.
    private enum StatusIcon {
        /// Base name of the bundled PNGs; AppKit picks the @2x file on Retina screens.
        static let resourceName = "MenuBarIconTemplate"
        /// Apple's menu bar extra guideline height. Pinned so replacement artwork drawn
        /// at another pixel size still fills the same slot as the system icons.
        static let pointSize = NSSize(width: 18, height: 18)
        /// SF Symbol used when the logo is not bundled, such as in `swift run` builds.
        static let fallbackSymbol = "square.grid.2x2"
    }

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

    private enum MenuTitle {
        static let app = "SweetMX"
        /// Spoken and shown on hover while the badge is up, since the dot alone carries no words.
        static let appNeedsRelaunch = "SweetMX – relaunch to enable paste"
        static let search = "Search Applications"
        static let clipboard = "Clipboard History"
        static let scratchpad = "Quick Scratchpad"
        static let shortcuts = "Global Shortcuts"
        static let retry = "Retry Global Shortcuts"
        static let quit = "Quit SweetMX"
        static let unavailable = "Shortcut Unavailable"
        static let unavailableHelp = "Choose another shortcut. SweetMX kept any working shortcut for this mode."
        static let noActiveShortcut = "No active shortcut. Use the menu bar to open this mode."
        static let searchHelp = "Type to search applications or clipboard history."
    }

    /// Linear lifecycle stages guarding graceful-exit flushing against duplicate runs or premature
    /// teardown when `RelaunchHandoff` aborts before services start.
    private enum LifecyclePhase {
        case launching
        case running
        case terminating
    }

    private var hotkeyManager: HotkeyManager?
    private var appSettingsStore: AppSettingsStore?
    private var launcher: LauncherController?
    private var scratchpad: ScratchpadController?
    private var appIndexer: ApplicationIndexer?
    private var clipboardManager: ClipboardManager?
    private var statusItem: NSStatusItem?
    private var signalSources: [DispatchSourceSignal] = []
    private var lifecyclePhase: LifecyclePhase = .launching
    private let loginItemMenu = LoginItemMenu()
    private let windowManager = WindowManagerController()
    private lazy var windowManagerMenu = WindowManagerMenu(controller: windowManager) { [weak self] in
        self?.updateStatusButton()
    }

    #if DEBUG
        /// Lets `wmctl` drive this build; see `DevelopmentControl`.
        private var developmentControl: DevelopmentControl?
    #endif
    private let pasteRelaunch = PasteRelaunchMenu()
    private let statusBadge = StatusBadgeView()
    private var needsPasteRelaunch = false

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

    private func startServices() {
        // Covers setup on the main actor only; the scan and history load that it starts have their own intervals.
        let signpost = PerformanceSignposts.begin(PerformanceSignposts.Name.startup)
        defer { signpost.end() }
        // Before any store loads, so none reads the new, still empty location first.
        logMigration(LegacyDataMigration().run())
        // Reconcile durable app settings right after migration and before services read defaults.
        let appSettingsStore = AppSettingsStore()
        appSettingsStore.bootstrap()
        self.appSettingsStore = appSettingsStore
        lifecyclePhase = .running
        installEndSignalHandlers()

        // UI first: show/typing must never wait on indexing/persistence.
        // The model owns launcher state; the controller presents it and forwards input.
        let launcherModel = LauncherModel()
        let launcher = LauncherController(model: launcherModel)
        launcher.setInProcessPasteTargetProvider { [weak self] in self?.scratchpad }
        self.launcher = launcher

        // Start indexing asynchronously.
        let appIndexer = ApplicationIndexer(scanSynchronously: false)
        self.appIndexer = appIndexer
        let searchService = SearchService(indexer: appIndexer)
        launcher.setSearchService(searchService)
        launcher.setFocusRunningAppHandler { [weak self] bundlePath in
            await self?.windowManager.focusRunningApplication(atBundlePath: bundlePath) ?? false
        }

        // Load clipboard history asynchronously and start monitoring.
        let clipboardManager = ClipboardManager(capturePreferences: .standard, loadSynchronously: false)
        self.clipboardManager = clipboardManager
        launcher.setClipboardManager(clipboardManager)

        // Start watching before the scan so an install during startup queues a refresh.
        appIndexer.startMonitoring()
        appIndexer.scanForApplicationsAsync { [weak launcher] apps in
            launcher?.prewarmAppIcons(applications: apps)
        }

        // Initialize hotkey manager and share shortcut conflict ownership with the window manager.
        let hotkeyManager = HotkeyManager { [weak self] mode in
            switch mode {
            case .application:
                self?.toggleWindow(mode: .applications)
            case .clipboard:
                self?.toggleWindow(mode: .clipboard)
            case .scratchpad:
                self?.toggleScratchpad()
            }
        }
        hotkeyManager.externalConflict = { [weak self] chord in
            self?.windowManager.activeBindingDescription(for: chord)
        }
        self.hotkeyManager = hotkeyManager
        windowManager.reservedShortcuts = { [weak hotkeyManager] in
            hotkeyManager?.reservedShortcuts() ?? ReservedShortcut.defaults
        }
        loginItemMenu.reconcileWithSettings(appSettingsStore)

        // The menu must be available even if macOS rejects every global shortcut.
        installStatusMenu()
        hotkeyManager.start()
        refreshShortcutMenu()

        // Last, and after the menu exists: tiling is the one service that can fail for a reason
        // the user must see there, and it must never delay app search or the clipboard history.
        #if DEBUG
            developmentControl = DevelopmentControl(
                controller: windowManager,
                launcherShortcuts: { [weak hotkeyManager] in
                    Dictionary(uniqueKeysWithValues: HotkeyMode.allCases.compactMap { mode in
                        hotkeyManager?.activePreset(for: mode).map { (mode.rawValue, $0.keyChord.displayName) }
                    })
                },
                menuBarTitle: { [weak self] in
                    self?.statusItem?.button?.title
                },
                menuWorkspaceLine: { [weak self] in
                    guard let self, !windowManagerMenu.workspaceItem.isHidden else { return nil }
                    return windowManagerMenu.workspaceItem.title
                },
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

    func applicationWillTerminate(_: Notification) {
        logger.info("SweetMX terminating")
        flushAllStateForExit()
        tearDownEndSignalHandlers()
    }

    /// Idempotent graceful-exit flush shared by `SIGTERM`/`SIGINT`/`SIGHUP` and normal menu quit.
    private func flushAllStateForExit() {
        guard lifecyclePhase == .running else { return }
        lifecyclePhase = .terminating
        // Before the stores flush: windows are what the user sees first if quitting is cut short.
        windowManager.stopForExit()
        hotkeyManager?.stop()
        // Flush scratchpad frame + Markdown before syncing settings so a debounced resize lands in app-settings.json.
        scratchpad?.flushPendingPersistence()
        appSettingsStore?.syncFromDefaultsAndSave()
        clipboardManager?.flushPendingPersistence()
        launcher?.flushPendingPersistence()
    }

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

    private func tearDownEndSignalHandlers() {
        signalSources.forEach { $0.cancel() }
        signalSources = []
        Self.endSignals.forEach { signal($0, SIG_DFL) }
    }

    private func installStatusMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button, let icon = statusIconImage() {
            button.image = icon
        }

        let menu = NSMenu(title: MenuTitle.app)
        addStatusAction(to: menu, title: MenuTitle.search, action: #selector(openAppSearchFromMenu))
        addStatusAction(to: menu, title: MenuTitle.clipboard, action: #selector(openClipboardFromMenu))
        addStatusAction(to: menu, title: MenuTitle.scratchpad, action: #selector(openScratchpadFromMenu))
        menu.addItem(pasteRelaunch.item)
        // Refreshes paste permission and live trackpad gesture conflicts each time the menu opens.
        menu.delegate = self
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: MenuTitle.shortcuts, action: nil, keyEquivalent: ""))
        addStatusAction(to: menu, title: MenuTitle.retry, action: #selector(retryShortcutsFromMenu))
        menu.addItem(.separator())
        // Its own group: it is a third function beside app search and the clipboard history, not
        // a setting of either.
        menu.addItem(windowManagerMenu.item)
        menu.addItem(windowManagerMenu.workspaceItem)
        menu.addItem(windowManagerMenu.reloadItem)
        menu.addItem(windowManagerMenu.configErrorItem)
        menu.addItem(windowManagerMenu.gestureGuidanceItem)
        menu.addItem(windowManagerMenu.gestureUnavailableItem)
        menu.addItem(windowManagerMenu.permissionItem)
        menu.addItem(.separator())
        menu.addItem(loginItemMenu.item)
        addStatusAction(to: menu, title: MenuTitle.quit, action: #selector(quitFromMenu))
        item.menu = menu
        statusItem = item
        pasteRelaunch.onAttentionChange = { [weak self] needed in self?.showStatusBadge(needed) }
        pasteRelaunch.checkPermissionAtLaunch()
        updateStatusButton()
    }

    func menuNeedsUpdate(_: NSMenu) {
        pasteRelaunch.refresh()
        windowManagerMenu.refreshOnMenuOpen()
    }

    /// Keeps the pending relaunch visible after the paste toast fades. A relaunch starts a fresh
    /// process, so the badge clears by itself once paste works.
    private func showStatusBadge(_ visible: Bool) {
        needsPasteRelaunch = visible
        guard let button = statusItem?.button else { return }
        if visible, statusBadge.superview == nil {
            statusBadge.attach(to: button)
        } else if !visible {
            statusBadge.removeFromSuperview()
        }
        updateStatusButton()
    }

    /// Renders either the icon-only launcher mark (WM off) or icon plus crisp workspace label (WM on).
    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }
        let indicator = windowManager.workspaceIndicator
        if button.image != nil {
            button.imagePosition = indicator == nil ? .imageOnly : .imageLeading
            button.title = indicator?.menuBarLabel ?? ""
        } else {
            button.title = indicator.map { "\(MenuTitle.app) \($0.menuBarLabel)" } ?? MenuTitle.app
        }
        let base = needsPasteRelaunch ? MenuTitle.appNeedsRelaunch : MenuTitle.app
        let label = indicator.map { "\(base) — \($0.menuStatusLine)" } ?? base
        button.setAccessibilityLabel(label)
        button.toolTip = label
    }

    /// Prefers the bundled logo artwork and falls back to an SF Symbol, so the menu
    /// stays reachable even when the bundle lacks the image.
    private func statusIconImage() -> NSImage? {
        guard let logo = Bundle.main.image(forResource: StatusIcon.resourceName) else {
            // Notice, not error: unbundled dev builds reach this path on purpose.
            logger.notice("Status icon not bundled, using fallback: \(StatusIcon.resourceName, privacy: .public)")
            let symbol = NSImage(systemSymbolName: StatusIcon.fallbackSymbol, accessibilityDescription: MenuTitle.app)
            symbol?.isTemplate = true
            return symbol
        }
        logo.size = StatusIcon.pointSize
        // Template mode lets AppKit tint the artwork for light, dark and highlighted states.
        logo.isTemplate = true
        logo.accessibilityDescription = MenuTitle.app
        return logo
    }

    private func addStatusAction(to menu: NSMenu, title: String, action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc private func openAppSearchFromMenu() {
        appIndexer?.refreshIfMonitoringUnavailable()
        openFromMenu(mode: .applications)
    }

    @objc private func openClipboardFromMenu() {
        openFromMenu(mode: .clipboard)
    }

    @objc private func openScratchpadFromMenu() {
        // Let AppKit finish tracking the menu before the scratchpad takes keyboard focus.
        DispatchQueue.main.async { [weak self] in self?.ensureScratchpadController().show() }
    }

    private func openFromMenu(mode: SearchMode) {
        // Let AppKit finish tracking the menu before the launcher takes keyboard focus.
        DispatchQueue.main.async { [weak self] in self?.launcher?.show(mode: mode) }
    }

    @objc private func retryShortcutsFromMenu() {
        hotkeyManager?.start()
        refreshShortcutMenu()
    }

    private struct ShortcutChoice {
        let mode: HotkeyMode
        let preset: HotkeyPreset
    }

    private func refreshShortcutMenu() {
        guard let hotkeyManager, let item = statusItem?.menu?.item(withTitle: MenuTitle.shortcuts) else { return }
        let menu = NSMenu(title: MenuTitle.shortcuts)
        for mode in HotkeyMode.allCases {
            let title: String = switch mode {
            case .application: MenuTitle.search
            case .clipboard: MenuTitle.clipboard
            case .scratchpad: MenuTitle.scratchpad
            }
            let modeItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            modeItem.submenu = shortcutOptions(for: mode, title: title, manager: hotkeyManager)
            menu.addItem(modeItem)
        }
        item.submenu = menu

        let search = hotkeyManager.activePreset(for: .application)?.keyChord.symbolLabel ?? MenuTitle.noActiveShortcut
        let clipboard = hotkeyManager.activePreset(for: .clipboard)?.keyChord.symbolLabel ?? MenuTitle.noActiveShortcut
        let scratchpadShortcut = hotkeyManager.activePreset(for: .scratchpad)?.keyChord.symbolLabel ?? MenuTitle.noActiveShortcut
        launcher?.setSearchShortcutHelp(
            "\(MenuTitle.searchHelp) \(MenuTitle.search) \(search). \(MenuTitle.clipboard) \(clipboard). \(MenuTitle.scratchpad) \(scratchpadShortcut)."
        )
    }

    private func shortcutOptions(for mode: HotkeyMode, title: String, manager: HotkeyManager) -> NSMenu {
        let menu = NSMenu(title: title)
        let preferred = manager.preferredPreset(for: mode)
        let active = manager.activePreset(for: mode)
        if active != preferred {
            menu.addItem(NSMenuItem(title: "\(preferred.keyChord.symbolLabel) unavailable", action: nil, keyEquivalent: ""))
        }
        if active == nil {
            menu.addItem(NSMenuItem(title: MenuTitle.noActiveShortcut, action: nil, keyEquivalent: ""))
        }
        for preset in HotkeyPreset.allCases {
            let option = NSMenuItem(title: preset.keyChord.symbolLabel, action: #selector(chooseShortcutFromMenu(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = ShortcutChoice(mode: mode, preset: preset)
            option.state = preset == active ? .on : .off
            menu.addItem(option)
        }
        return menu
    }

    @objc private func chooseShortcutFromMenu(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? ShortcutChoice, let hotkeyManager else { return }
        let outcome = hotkeyManager.choose(choice.preset, for: choice.mode)
        refreshShortcutMenu()
        let detail: String
        switch outcome {
        case .chosen:
            return
        case let .conflict(owner):
            detail = "Conflicts with \(owner). \(MenuTitle.unavailableHelp)"
        case .unavailable:
            detail = MenuTitle.unavailableHelp
        }

        // Present the conflict only after AppKit releases the menu's event tracking.
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "\(MenuTitle.unavailable) — \(choice.preset.keyChord.symbolLabel)"
            alert.informativeText = detail
            NSApp.activate()
            alert.runModal()
        }
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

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
