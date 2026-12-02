import Foundation

/// Switches and time limits that govern the uninstall flow.
nonisolated enum UninstallPolicy {
    /// On by default: when the current account cannot move an app directly to Trash, SweetMX
    /// re-checks the target path (including every ancestor for symbolic links) and bundle identity
    /// right before asking Finder to move it, so Finder owns any administrator password prompt.
    /// `UninstallExecutor` takes the value through its initializer so tests cover both settings.
    static let finderHandOffEnabled = true

    /// How long an app gets to quit after a polite request; a document with unsaved changes may
    /// keep it open, and the flow must stop waiting instead of forcing it closed. Policy, not a
    /// design token: it decides when uninstall gives up, not how anything looks.
    static let quitTimeout: Duration = .seconds(10)
    /// How often the flow looks again, short enough that a quick quit does not feel slow.
    static let quitPollInterval: Duration = .milliseconds(100)
    /// How long Finder gets to move one item, including time for a person to type a password.
    static let finderTrashTimeout: Duration = .seconds(120)
}
