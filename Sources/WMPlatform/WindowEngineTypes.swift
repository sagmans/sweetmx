// Leaf public configuration, application, stop-cause, and snapshot value types for `WindowEngine`.
//
// Kept separate from `WindowEngine.swift` so `LaunchRescue`, `TilingRun`, and its collaborators
// reference these DTOs without forming an intra-target cycle back to the engine facade.

import ApplicationServices
import Foundation
import WMCore

/// Runtime parameters governing one `WindowEngine` tiling session.
public struct WindowEngineConfiguration: Sendable {
    /// Connected monitor geometry in Accessibility coordinates at run start (updated on topology changes).
    public var display: Display
    /// Inner and outer spacing between tiled windows in points.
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
    /// `OSLog` subsystem scoping structured window-manager diagnostics for the caller or test host.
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
        isScreenLocked: @escaping @Sendable () -> Bool = { WindowServer.isScreenLocked },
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
    /// `ownProcessID` is always excluded, even when an explicit `scope` is supplied.
    public func manages(_ application: WindowEngineApplication) -> Bool {
        guard application.processID != ownProcessID else { return false }
        return scope?.contains(application.processID) ?? application.isRegular
    }
}

/// Why `WindowEngine` stopped by itself.
public enum WindowEngineStopCause: Sendable {
    /// SweetMX may not control this Mac: the permission was never given or was taken away.
    case permissionMissing
}

/// One running app, as the main actor knows it.
public struct WindowEngineApplication: Sendable {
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
public struct WindowEngineSnapshot: Sendable {
    /// Nil while tiling is off.
    public let state: WMState?
    /// Managed in-tree windows ordered by ascending `WindowID`.
    public let windows: [WindowEngineManagedWindow]
}

/// One window of a `WindowEngineSnapshot`: where the model puts it and where it is.
public struct WindowEngineManagedWindow: Sendable {
    public let id: WindowID
    public let processID: pid_t
    /// The frame the model gives the window; nil while the model hides it.
    public let frame: Rect?
    /// The frame the real window has now; nil when its app did not answer.
    public let actual: Rect?
}
