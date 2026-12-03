import AppKit
import OSLog
import ServiceManagement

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

    private let service = SMAppService.mainApp
    /// Cached once because the running app bundle's location cannot change during process life.
    private let bundleDigest = AppSettingsSnapshot.bundlePathDigest(for: Bundle.main.bundleURL)
    private weak var settingsStore: AppSettingsStore?
    private let toggle = NSMenuItem(title: Title.toggle, action: #selector(toggleLoginItem), keyEquivalent: "")
    private let logger = Logger(subsystem: LogSubsystem.name, category: "login-item")
    let item = NSMenuItem(title: Title.menu, action: nil, keyEquivalent: "")

    override init() {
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
        guard let bundleDigest else {
            refresh()
            return
        }
        let saved = store.launchAtLoginIntent
        let liveStatus = service.status

        if saved.enabled == true,
           let previousDigest = saved.bundleDigest,
           previousDigest != bundleDigest,
           liveStatus == .notRegistered
        {
            do {
                try service.register()
                logger.info("Replayed Launch at Login after bundle relocation: operation=login-item-replay")
            } catch {
                let failure = error as NSError
                logger.error("Could not replay Launch at Login after bundle relocation: \(failure.domain, privacy: .public)/\(failure.code, privacy: .public)")
            }
            store.recordLaunchAtLogin(service.status.isActive, bundleDigest: bundleDigest)
        } else {
            syncLoginIntent(ifChangedOnly: false)
        }
        refresh()
    }

    func menuNeedsUpdate(_: NSMenu) {
        refresh()
        syncLoginIntent(ifChangedOnly: true)
    }

    private func syncLoginIntent(ifChangedOnly: Bool) {
        guard let store = settingsStore, let bundleDigest else { return }
        let liveEnabled = service.status.isActive
        let savedEnabled = store.launchAtLoginIntent.enabled
        guard savedEnabled != nil || liveEnabled else { return }
        if !ifChangedOnly || savedEnabled != liveEnabled {
            store.recordLaunchAtLogin(liveEnabled, bundleDigest: bundleDigest)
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
            if status.isActive {
                try service.unregister()
            } else {
                try service.register()
            }
            if let store = settingsStore, let bundleDigest {
                store.recordLaunchAtLogin(service.status.isActive, bundleDigest: bundleDigest)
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

private extension SMAppService.Status {
    var isActive: Bool {
        self == .enabled || self == .requiresApproval
    }
}
