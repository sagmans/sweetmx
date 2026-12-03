import AppKit
import OSLog
import ServiceManagement

/// Seam around `SMAppService.mainApp` so tests and isolated runs can verify login-item replay
/// without mutating the user's real macOS Login Items.
protocol LoginItemServiceProtocol {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

struct SystemLoginItemService: LoginItemServiceProtocol {
    private let service = SMAppService.mainApp

    var status: SMAppService.Status {
        service.status
    }

    func register() throws {
        try service.register()
    }

    func unregister() throws {
        try service.unregister()
    }
}

/// Use macOS as the source of truth so changes in System Settings appear in the menu, while
/// recording intent in `AppSettingsStore` so bundle relocation between `~/Applications` and
/// `/Applications` replays Launch at Login cleanly without fighting System Settings.
final class LoginItemMenu: NSObject, NSMenuDelegate {
    private enum Title {
        static let menu = "Launch at Login"
        static let toggle = "Start SweetMX Automatically"
        static let pending = "Start SweetMX Automatically (Approval Required)"
        static let settings = "Open Login Items Settings"
        static let failed = "Could Not Change Launch at Login"
        static let recovery = "You can manage SweetMX under Open at Login in System Settings."
        static let dismiss = "OK"
    }

    private let service: LoginItemServiceProtocol
    private let bundleURL: URL
    private weak var settingsStore: AppSettingsStore?
    private let toggle = NSMenuItem(title: Title.toggle, action: #selector(toggleLoginItem), keyEquivalent: "")
    private let logger = Logger(subsystem: LogSubsystem.name, category: "login-item")
    let item = NSMenuItem(title: Title.menu, action: nil, keyEquivalent: "")

    init(
        service: LoginItemServiceProtocol = SystemLoginItemService(),
        bundleURL: URL = Bundle.main.bundleURL,
        settingsStore: AppSettingsStore? = nil
    ) {
        self.service = service
        self.bundleURL = bundleURL
        self.settingsStore = settingsStore
        super.init()
        let menu = NSMenu(title: Title.menu)
        menu.delegate = self
        toggle.target = self
        menu.addItem(toggle)
        let settings = NSMenuItem(title: Title.settings, action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        item.submenu = menu
        refresh()
    }

    /// Reconciles persisted Launch at Login intent on launch: replays registration only when the
    /// `.app` bundle relocated to a new path and macOS reports `.notRegistered`, while keeping
    /// System Settings authoritative on the same bundle. Skips unbundled dev/test executables.
    func reconcileWithSettings(_ store: AppSettingsStore) {
        settingsStore = store
        guard let currentDigest = AppSettingsSnapshot.bundlePathDigest(for: bundleURL) else {
            refresh()
            return
        }
        let saved = store.launchAtLoginIntent
        let liveStatus = service.status
        let liveEnabled = liveStatus == .enabled || liveStatus == .requiresApproval

        if saved.enabled == true,
           let previousDigest = saved.bundleDigest,
           previousDigest != currentDigest,
           liveStatus == .notRegistered
        {
            do {
                try service.register()
                logger.info("Replayed Launch at Login after bundle relocation: operation=login-item-replay")
            } catch {
                let failure = error as NSError
                logger.error("Could not replay Launch at Login after bundle relocation: \(failure.domain, privacy: .public)/\(failure.code, privacy: .public)")
            }
            let updatedStatus = service.status
            let updatedEnabled = updatedStatus == .enabled || updatedStatus == .requiresApproval
            store.recordLaunchAtLogin(updatedEnabled, bundleDigest: currentDigest)
        } else if saved.enabled != nil || liveEnabled {
            store.recordLaunchAtLogin(liveEnabled, bundleDigest: currentDigest)
        }
        refresh()
    }

    func menuNeedsUpdate(_: NSMenu) {
        refresh()
        if let store = settingsStore,
           let currentDigest = AppSettingsSnapshot.bundlePathDigest(for: bundleURL)
        {
            let status = service.status
            let liveEnabled = status == .enabled || status == .requiresApproval
            if store.launchAtLoginIntent.enabled != liveEnabled,
               store.launchAtLoginIntent.enabled != nil || liveEnabled
            {
                store.recordLaunchAtLogin(liveEnabled, bundleDigest: currentDigest)
            }
        }
    }

    private func refresh() {
        let status = service.status
        toggle.title = status == .requiresApproval ? Title.pending : Title.toggle
        toggle.state = status == .enabled ? .on : status == .requiresApproval ? .mixed : .off
    }

    @objc private func toggleLoginItem() {
        let status = service.status
        do {
            if status == .enabled || status == .requiresApproval {
                try service.unregister()
            } else {
                try service.register()
            }
            if let store = settingsStore,
               let currentDigest = AppSettingsSnapshot.bundlePathDigest(for: bundleURL)
            {
                let updated = service.status
                store.recordLaunchAtLogin(updated == .enabled || updated == .requiresApproval, bundleDigest: currentDigest)
            }
        } catch {
            let failure = error as NSError
            logger.error("Could not change login item at status \(status.rawValue, privacy: .public): \(failure.domain, privacy: .public)/\(failure.code, privacy: .public)")
            // Wait for menu tracking to finish before showing the recovery action.
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = Title.failed
                alert.informativeText = Title.recovery
                alert.addButton(withTitle: Title.settings)
                alert.addButton(withTitle: Title.dismiss)
                NSApp.activate()
                if alert.runModal() == .alertFirstButtonReturn {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        }
        refresh()
    }

    @objc private func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
