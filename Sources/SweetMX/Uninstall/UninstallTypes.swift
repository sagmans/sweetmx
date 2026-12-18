// Core value types, policy limits, and request/result DTOs shared across the uninstall flow.
//
// Consolidates small leaf types (`RelatedItem`, `UninstallTarget`, `UninstallRefusal`,
// `UninstallPolicy`, `UninstallRequest`, `UninstallItemResult`) into one acyclic definition file
// so scanner, resolver, inspection, executor, and UI models depend downward on pure data.

import Foundation

/// One file or folder an app left in the user's Library, with the verdict on whether the person
/// may tick it for removal.
///
/// The scanner produces these and the confirmation step shows them; carrying the lock on the value
/// means the UI cannot offer a row the scan decided was unsafe.
nonisolated struct RelatedItem: Equatable, Identifiable, Sendable {
    /// Groups rows so the list can explain what each one is; `container` covers macOS-guarded folders.
    enum Kind: Sendable { case settings, cache, webData, logs, appData, container }

    /// How the scan tied the item to the app; it tells the person how sure the scan is.
    enum Match: Sendable { case bundleID, name, homebrew }

    /// Why a row cannot be ticked. One reason per row; the scanner picks it in a fixed order.
    enum Lock: Equatable, Sendable {
        /// Display name is too short or collides, or a Homebrew row does not tie uniquely to this app.
        case nameNotCertain
        /// Item sits in a macOS privacy-guarded folder (`Containers`, `Application Scripts`, `Group Containers`).
        case protectedByMacOS
        /// Bundle code signature did not confirm `CFBundleIdentifier`, locking every related row.
        case identityNotConfirmed
        /// Another copy sharing the bundle ID (or ambiguous unreadable ID) may rely on these files.
        case secondCopyInstalled
        /// The app index has not loaded, so the scan cannot rule out another app using the item. Its
        /// own reason, so the sheet does not claim a second copy it has not seen.
        case appListNotReady
    }

    let url: URL
    let kind: Kind
    let match: Match
    /// Nil when the size is not known: too large to scan cheaply, unreadable, or deliberately not read.
    let sizeBytes: Int64?
    /// Nil means the person may tick it.
    let lock: Lock?

    /// Uses `url.path` because the scanner deduplicates all candidate rows by path.
    var id: String {
        url.path
    }
}

/// The app a person asked to remove, after the resolver accepted it.
///
/// Later steps (finding related files, confirming, moving to the Trash) take this value instead of
/// a raw path, so every one of them works on an app that already passed the refusal rules.
nonisolated struct UninstallTarget: Equatable, Sendable {
    let bundleURL: URL
    let displayName: String
    let bundleID: String
    /// False when the signature does not confirm the bundle ID; all related items are then locked.
    let identityConfirmed: Bool
    /// The parent folder is not writable for this user, so only Finder can move the app.
    let needsFinder: Bool
}

/// Why an app may not be removed. Each case maps to one message for the person, so a refusal is
/// explained instead of silently ignored.
nonisolated enum UninstallRefusal: Error, Equatable, Sendable {
    /// Bundle resolves inside `/System/`, including sealed system apps.
    case systemApp
    /// `com.apple.*` bundle not listed in the removable Apple-installed allowlist.
    case requiredAppleApp
    /// Bundle ID matches the running SweetMX copy.
    case sweetMXItself
    /// Symbolic link found along the bundle path, `Contents`, or `Contents/Info.plist`.
    case symlinkedApp
    /// Info.plist was missing, oversized, unreadable, or carried a malformed bundle ID.
    case unreadableBundleID
    /// Not an absolute path to an `.app` folder (a preference pane, a plug-in, a stray folder).
    case notAnApplication
}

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

/// What the person confirmed: the app and only the related items they ticked.
///
/// The sheet builds it and the executor consumes it, so nothing outside the ticked rows can move.
nonisolated struct UninstallRequest: Sendable {
    /// App previously admitted by `UninstallTargetResolver`.
    let target: UninstallTarget
    /// Unlocked related items explicitly ticked by the user; never includes locked rows.
    let items: [RelatedItem]
}

/// What happened to one item, so the result screen can tell the person exactly what moved and what did not.
nonisolated struct UninstallItemResult: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// `nil` when the Trash location is unknown (Finder does not report it).
        case moved(to: URL?)
        case notMoved(Reason)
    }

    /// One case per message the person can act on; `other` keeps the system's error for the log.
    /// `protectedByMacOS` guards against a locked privacy-guarded row unexpectedly reaching the
    /// executor; `appDidNotMove` marks related items skipped because the app bundle itself stayed.
    enum Reason: Equatable, Sendable {
        case appStillRunning, targetChanged, becameSymlink, missing,
             permissionDenied, finderCancelled, finderConsentRefused,
             finderTimedOut, protectedByMacOS, appDidNotMove, other(domain: String, code: Int)
    }

    let url: URL
    let isApp: Bool
    let outcome: Outcome
}
