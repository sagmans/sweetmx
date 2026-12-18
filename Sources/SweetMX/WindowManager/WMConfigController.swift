// Atomic TOML config loading, Carbon hotkey registration, and data file paths for the window manager.
//
// Extracted from `WindowManagerController` so `window-manager.toml` parsing, reserved-shortcut
// conflict checking, `KeyRegistry` ownership, and error reporting stay isolated behind one cohesive
// collaborator with no cycle back to the controller.

import Foundation
import OSLog
import WMCore
import WMPlatform

/// Owns `window-manager.toml` disk loading, validated `WMConfig` state, and Carbon `KeyRegistry`
/// bindings for `WindowManagerController`.
final class WMConfigController {
    /// Distinguishes initial launch loading from live hot-reloads in structured logs.
    enum Operation: String {
        case start
        case reload
    }

    /// Outcome of a config load or reload attempt.
    enum ReloadOutcome: Equatable {
        case applied(WMConfig)
        case failed(String)
    }

    /// User-editable TOML configuration file loaded on start and hot-reload.
    static let configFileName = "window-manager.toml"
    /// Crash-recovery record written while windows are hidden so relaunch restores them.
    static let rescueFileName = "wm-rescue.json"
    /// Persisted workspace and tiling snapshot replayed when tiling restarts.
    static let sessionFileName = "wm-session.json"

    /// Active validated config while tiling is on; nil while off or after a failed initial load.
    private(set) var activeConfig: WMConfig?

    /// The last config load or reload failure while tiling is on; nil when the active config is clean.
    private(set) var lastConfigError: String? {
        didSet {
            guard lastConfigError != oldValue else { return }
            onConfigErrorChange?(lastConfigError)
        }
    }

    /// Called when a config error appears or clears so the status menu stays synchronized.
    var onConfigErrorChange: ((String?) -> Void)?
    /// Supplies SweetMX's active launcher shortcuts so colliding bindings are rejected with the owner name.
    var reservedShortcuts: () -> [ReservedShortcut] = { ReservedShortcut.defaults }
    /// Called on the main actor whenever a registered window manager Carbon hotkey fires.
    var onAction: ((KeyChord, BindingAction) -> Void)? {
        get { keyRegistry.onAction }
        set { keyRegistry.onAction = newValue }
    }

    /// Number of window manager hotkeys currently registered with Carbon.
    var activeBindingsCount: Int {
        keyRegistry.activeTable.keyEntries.count
    }

    /// Number of validated per-app rules currently active from `window-manager.toml`.
    var activeRulesCount: Int {
        activeRules.count
    }

    /// Active workspace name/coordinate mapping, falling back to built-in defaults before load.
    var activeWorkspaces: WorkspaceMap {
        activeConfig?.workspaces ?? .defaults
    }

    /// Active window gaps, falling back to built-in defaults when startup config load fails.
    var activeGaps: Gaps {
        activeConfig?.gaps ?? .defaults
    }

    /// Active per-app placement/floating rules, falling back to empty when startup config load fails.
    var activeRules: AppRuleTable {
        activeConfig?.rules ?? .empty
    }

    private let fileManager: FileManager
    private let logger = Logger(subsystem: LogSubsystem.name, category: "window-manager")
    private let keyRegistry = KeyRegistry(logSubsystem: LogSubsystem.name)

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    /// Description of an active window manager binding for `chord`, or nil if unbound.
    func activeBindingDescription(for chord: KeyChord) -> String? {
        guard let action = keyRegistry.activeTable.action(for: chord) else { return nil }
        return "Window Manager (\(action.canonicalText))"
    }

    /// Reads `window-manager.toml` (falling back to defaults if absent), validates against reserved
    /// launcher shortcuts, and atomically swaps active Carbon hotkeys and config state. Parse,
    /// validation, or Carbon registration failures leave the previously active state untouched.
    @discardableResult
    func applyFromDisk(operation: Operation) -> ReloadOutcome {
        let loaded: WMConfig
        do {
            loaded = try loadFromDisk()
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

    /// Unregisters all Carbon hotkeys and clears active config/error state when tiling stops.
    func stop() {
        keyRegistry.onAction = nil
        keyRegistry.stop()
        activeConfig = nil
        lastConfigError = nil
    }

    /// Returns the URL under the resolved app data directory so tests and runtime share one location.
    func configURL() -> URL {
        dataDirectoryURL().appendingPathComponent(Self.configFileName)
    }

    /// Returns the crash-rescue file URL alongside `configURL()` under the resolved app data directory.
    func rescueFileURL() -> URL {
        dataDirectoryURL().appendingPathComponent(Self.rescueFileName)
    }

    /// Returns the session snapshot URL alongside `configURL()` under the resolved app data directory.
    func sessionFileURL() -> URL {
        dataDirectoryURL().appendingPathComponent(Self.sessionFileName)
    }

    /// Builds the `WindowEngine.Configuration` combining active gaps/rules with data file paths.
    func makeEngineConfiguration(
        display: Display,
        scope: Set<pid_t>?,
        isTrusted: @escaping @Sendable () -> Bool,
        isScreenLocked: @escaping @Sendable () -> Bool
    ) -> WindowEngine.Configuration {
        WindowEngine.Configuration(
            display: display,
            gaps: activeGaps,
            rules: activeRules,
            ownProcessID: ProcessInfo.processInfo.processIdentifier,
            scope: scope,
            rescueFileURL: rescueFileURL(),
            sessionFileURL: sessionFileURL(),
            isTrusted: isTrusted,
            isScreenLocked: isScreenLocked,
            logSubsystem: LogSubsystem.name
        )
    }

    /// Falls back to built-in defaults only when the file is absent; unreadable or invalid files throw.
    private func loadFromDisk() throws(ConfigError) -> WMConfig {
        let reserved = reservedShortcuts()
        let url = configURL()
        if let text = try ConfigFile.read(atPath: url.path) {
            return try WMConfig.parse(text, reserved: reserved)
        }
        return try WMConfig.defaults(reserved: reserved)
    }

    private func dataDirectoryURL() -> URL {
        AppDataLocation.directoryURL(fileManager: fileManager)
    }

    /// Logs the error as `.private` because TOML diagnostics can quote user config contents.
    private func reportConfigError(_ message: String, operation: Operation) {
        lastConfigError = message
        logger.error("Window manager config failed: operation=\(operation.rawValue, privacy: .public) error=\(message, privacy: .private)")
    }
}
