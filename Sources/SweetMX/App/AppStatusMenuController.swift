// Menu bar status item, attention badge, Global Shortcuts submenu, and status-menu delegate.
//
// Keeps AppKit menu-bar chrome, submenu construction, badge rendering, and shortcut conflict alerts
// isolated from `AppDelegate` so startup orchestration and exit flushing stay minimal.

import AppKit
import OSLog
import WMCore

/// Owns the `NSStatusItem`, status button badge/workspace label, Global Shortcuts submenu, and
/// `NSMenuDelegate` refresh callbacks for SweetMX.
final class AppStatusMenuController: NSObject, NSMenuDelegate {
    /// Callbacks bridging status-menu actions back to `AppDelegate` without coupling to it.
    struct Actions {
        let openAppSearch: () -> Void
        let openClipboard: () -> Void
        let openScratchpad: () -> Void
        let openWorldClock: () -> Void
        let openAppRanking: () -> Void
        let quit: () -> Void
        let updateSearchShortcutHelp: (String) -> Void
    }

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

    /// Shared menu titles reused for submenu lookup (`refreshShortcutMenu`), conflict alerts, and spoken help.
    private enum MenuTitle {
        static let app = "SweetMX"
        /// Spoken and shown on hover while the badge is up, since the dot alone carries no words.
        static let appNeedsRelaunch = "SweetMX – relaunch to enable paste"
        static let search = "Search Applications"
        static let clipboard = "Clipboard History"
        static let scratchpad = "Quick Scratchpad"
        static let worldClock = "World Clock"
        static let appRanking = "App Ranking…"
        static let shortcuts = "Global Shortcuts"
        static let retry = "Retry Global Shortcuts"
        static let quit = "Quit SweetMX"
        static let unavailable = "Shortcut Unavailable"
        static let unavailableHelp = "Choose another shortcut. SweetMX kept any working shortcut for this mode."
        static let noActiveShortcut = "No active shortcut. Use the menu bar to open this mode."
        static let searchHelp = "Type to search applications or clipboard history."
    }

    /// Carries mode and preset on `NSMenuItem.representedObject` so one action handles every submenu item.
    private struct ShortcutChoice {
        let mode: HotkeyMode
        let preset: HotkeyPreset
    }

    private let windowManager: WindowManagerController
    private let hotkeyManager: HotkeyManager
    private let actions: Actions
    private let loginItemMenu = LoginItemMenu()
    private let pasteRelaunch = PasteRelaunchMenu()
    private let updateMenu: UpdateMenu
    private let statusBadge = StatusBadgeView()
    private lazy var windowManagerMenu = WindowManagerMenu(controller: windowManager) { [weak self] in
        self?.updateStatusButton()
    }

    private let logger = Logger(subsystem: LogSubsystem.name, category: "app")
    private var statusItem: NSStatusItem?
    private var needsPasteRelaunch = false

    /// Current menu bar button title exposed for debug inspection.
    var menuBarTitle: String? {
        statusItem?.button?.title
    }

    /// Active dropdown workspace status line when visible, or nil while hidden.
    var menuWorkspaceLine: String? {
        guard !windowManagerMenu.workspaceItem.isHidden else { return nil }
        return windowManagerMenu.workspaceItem.title
    }

    init(
        windowManager: WindowManagerController,
        hotkeyManager: HotkeyManager,
        updateController: UpdateController,
        actions: Actions
    ) {
        self.windowManager = windowManager
        self.hotkeyManager = hotkeyManager
        updateMenu = UpdateMenu(controller: updateController)
        self.actions = actions
        super.init()
    }

    /// Reconciles Launch at Login intent with `AppSettingsStore` before installing the menu.
    func reconcileLoginItem(with settings: AppSettingsStore) {
        loginItemMenu.reconcileWithSettings(settings)
    }

    /// Creates the system status bar item, wires submenu controllers, and performs the launch paste check.
    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button, let icon = statusIconImage() {
            button.image = icon
        }

        let menu = NSMenu(title: MenuTitle.app)
        addStatusAction(to: menu, title: MenuTitle.search, action: #selector(openAppSearchFromMenu))
        addStatusAction(to: menu, title: MenuTitle.clipboard, action: #selector(openClipboardFromMenu))
        addStatusAction(to: menu, title: MenuTitle.scratchpad, action: #selector(openScratchpadFromMenu))
        addStatusAction(to: menu, title: MenuTitle.worldClock, action: #selector(openWorldClockFromMenu))
        addStatusAction(to: menu, title: MenuTitle.appRanking, action: #selector(openAppRankingFromMenu))
        menu.addItem(pasteRelaunch.item)
        menu.addItem(updateMenu.noticeItem)
        // Refreshes paste permission, update settings, and live trackpad gesture conflicts on open.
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
        menu.addItem(updateMenu.menuItem)
        menu.addItem(loginItemMenu.item)
        addStatusAction(to: menu, title: MenuTitle.quit, action: #selector(quitFromMenu))
        item.menu = menu
        statusItem = item
        pasteRelaunch.onAttentionChange = { [weak self] needed in self?.showStatusBadge(needed) }
        pasteRelaunch.checkPermissionAtLaunch()
        updateStatusButton()
    }

    /// Refreshes permission, update, and gesture state lazily on menu open instead of polling continuously.
    func menuNeedsUpdate(_: NSMenu) {
        pasteRelaunch.refresh()
        updateMenu.refreshOnMenuOpen()
        windowManagerMenu.refreshOnMenuOpen()
    }

    /// Rebuilds the Global Shortcuts submenu and publishes the updated spoken shortcut help text.
    func refreshShortcutMenu() {
        guard let item = statusItem?.menu?.item(withTitle: MenuTitle.shortcuts) else { return }
        let menu = NSMenu(title: MenuTitle.shortcuts)
        for mode in HotkeyMode.allCases {
            let title: String = switch mode {
            case .application: MenuTitle.search
            case .clipboard: MenuTitle.clipboard
            case .scratchpad: MenuTitle.scratchpad
            case .worldClock: MenuTitle.worldClock
            }
            let modeItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            modeItem.submenu = shortcutOptions(for: mode, title: title)
            menu.addItem(modeItem)
        }
        item.submenu = menu

        let search = hotkeyManager.activePreset(for: .application)?.keyChord.symbolLabel ?? MenuTitle.noActiveShortcut
        let clipboard = hotkeyManager.activePreset(for: .clipboard)?.keyChord.symbolLabel ?? MenuTitle.noActiveShortcut
        let scratchpadShortcut = hotkeyManager.activePreset(for: .scratchpad)?.keyChord.symbolLabel ?? MenuTitle.noActiveShortcut
        let worldClockShortcut = hotkeyManager.activePreset(for: .worldClock)?.keyChord.symbolLabel ?? MenuTitle.noActiveShortcut
        actions.updateSearchShortcutHelp(
            "\(MenuTitle.searchHelp) \(MenuTitle.search) \(search). \(MenuTitle.clipboard) \(clipboard). \(MenuTitle.scratchpad) \(scratchpadShortcut). \(MenuTitle.worldClock) \(worldClockShortcut)."
        )
    }

    // MARK: - Status Button & Badge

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

    // MARK: - Menu Actions

    @objc private func openAppSearchFromMenu() {
        actions.openAppSearch()
    }

    @objc private func openClipboardFromMenu() {
        actions.openClipboard()
    }

    @objc private func openScratchpadFromMenu() {
        actions.openScratchpad()
    }

    @objc private func openWorldClockFromMenu() {
        actions.openWorldClock()
    }

    @objc private func openAppRankingFromMenu() {
        actions.openAppRanking()
    }

    @objc private func retryShortcutsFromMenu() {
        hotkeyManager.start()
        refreshShortcutMenu()
    }

    /// Builds the preset list for one mode, surfacing disabled status lines whenever the saved preference
    /// could not be registered or no shortcut is currently active.
    private func shortcutOptions(for mode: HotkeyMode, title: String) -> NSMenu {
        let menu = NSMenu(title: title)
        let preferred = hotkeyManager.preferredPreset(for: mode)
        let active = hotkeyManager.activePreset(for: mode)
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

    /// Applies a chosen preset and always rebuilds the menu so checkmarks reflect whichever working
    /// shortcut remained active after a conflict or registration failure.
    @objc private func chooseShortcutFromMenu(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? ShortcutChoice else { return }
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
        actions.quit()
    }
}

/// Small dot on the menu bar icon that says the menu holds an action the user still needs to take.
/// It is a separate layer-backed view rather than part of the icon, so the logo stays a template
/// image that AppKit tints for light, dark and highlighted menu bars.
final class StatusBadgeView: NSView {
    private enum Metrics {
        /// Large enough to see at a glance, small enough not to cover the logo.
        static let diameter: CGFloat = 6
        /// Pulls the dot into the button's top-right corner, where macOS places badges.
        static let inset: CGFloat = 2
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Metrics.diameter, height: Metrics.diameter))
        wantsLayer = true
        layer?.cornerRadius = Metrics.diameter / 2
        // The button's accessibility label carries the meaning, so the dot itself stays silent.
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("StatusBadgeView is built in code only")
    }

    /// A layer keeps a fixed color, so the dot is recolored for the menu bar's own appearance, which
    /// can differ from the app's and changes with the wallpaper and dark mode.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // The paste toast uses the same warning color, so the dot reads as the same pending task.
            layer?.backgroundColor = NSColor(DesignTokens.Palette.warning).cgColor
        }
    }

    /// Pins the dot to the top-right corner of `button`; autoresizing keeps it there if the item resizes.
    func attach(to button: NSView) {
        setFrameOrigin(NSPoint(
            x: button.bounds.maxX - Metrics.diameter - Metrics.inset,
            y: button.isFlipped ? Metrics.inset : button.bounds.maxY - Metrics.diameter - Metrics.inset
        ))
        autoresizingMask = button.isFlipped ? [.minXMargin, .maxYMargin] : [.minXMargin, .minYMargin]
        button.addSubview(self)
        viewDidChangeEffectiveAppearance()
    }
}
