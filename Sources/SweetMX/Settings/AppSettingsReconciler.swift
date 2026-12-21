// Bidirectional `UserDefaults` reconciliation, shortcut distinctness, and launch-argument deferral.
//
// Keeps preference-merging rules pure and decoupled from `PrivateFileStore` I/O and notification
// observation owned by `AppSettingsStore`.

import Foundation

/// Reconciles `AppSettingsSnapshot` values against `UserDefaults` while honoring launch-argument
/// overrides and enforcing pairwise-distinct global shortcut bindings.
struct AppSettingsReconciler {
    /// Result of reconciling a base snapshot against `UserDefaults`.
    struct Result: Equatable {
        let snapshot: AppSettingsSnapshot
        /// True when an unsynced bootstrap skipped replaying at least one saved disk setting due to
        /// a command-line argument override, deferring the synced marker until a normal launch.
        let deferredReplay: Bool
    }

    /// References owning subsystem key constants directly so key names cannot drift across features.
    private enum DefaultsKey {
        static let applicationShortcut = HotkeyManager.preferenceKey(for: .application)
        static let clipboardShortcut = HotkeyManager.preferenceKey(for: .clipboard)
        static let scratchpadShortcut = HotkeyManager.preferenceKey(for: .scratchpad)
        static let scratchpadFrame = ScratchpadFrame.preferenceKey
        static let clipboardCapturePaused = ClipboardManager.capturePausedKey
        static let uninstallEnabled = UninstallSettings.preferenceKey
        static let windowManagerTiling = WindowManagerController.preferenceKey
        static let gestureGuidanceShown = GestureCoordinator.guidanceShownKey
        static let updateCheckEnabled = UpdateController.enabledPreferenceKey
        static let rankingTrackingPaused = AppUsageStore.trackingPausedKey
    }

    /// Threads replay eligibility and whether any argument override forced deferral across slot helpers.
    private struct SyncContext {
        let replayFromDisk: Bool
        var deferredReplay = false
    }

    let preferences: UserDefaults

    /// Merges non-argument-overridden `UserDefaults` keys with `base`, replaying missing keys from
    /// `base` into `preferences` only when `replayFromDisk` is true.
    func reconcile(base: AppSettingsSnapshot, replayFromDisk: Bool) -> Result {
        var context = SyncContext(replayFromDisk: replayFromDisk)
        var next = AppSettingsSnapshot.empty
        next.launchAtLogin = base.launchAtLogin
        next.launchAtLoginBundleDigest = base.launchAtLoginBundleDigest

        let shortcuts = syncShortcuts(base: base, context: &context)
        next.applicationShortcut = shortcuts.application
        next.clipboardShortcut = shortcuts.clipboard
        next.scratchpadShortcut = shortcuts.scratchpad

        next.scratchpadFrame = syncValue(
            key: DefaultsKey.scratchpadFrame,
            fromDisk: base.scratchpadFrame,
            context: &context,
            read: persistentScratchpadFrame(forKey:),
            write: { frame, key in
                if let data = frame.encodedData() {
                    preferences.set(data, forKey: key)
                }
            }
        )

        next.clipboardCapturePaused = syncBool(
            key: DefaultsKey.clipboardCapturePaused,
            fromDisk: base.clipboardCapturePaused,
            context: &context
        )
        next.uninstallEnabled = syncBool(
            key: DefaultsKey.uninstallEnabled,
            fromDisk: base.uninstallEnabled,
            context: &context
        )
        next.windowManagerTiling = syncBool(
            key: DefaultsKey.windowManagerTiling,
            fromDisk: base.windowManagerTiling,
            context: &context
        )
        next.gestureGuidanceShown = syncBool(
            key: DefaultsKey.gestureGuidanceShown,
            fromDisk: base.gestureGuidanceShown,
            context: &context
        )
        next.updateCheckEnabled = syncBool(
            key: DefaultsKey.updateCheckEnabled,
            fromDisk: base.updateCheckEnabled,
            context: &context
        )
        next.rankingTrackingPaused = syncBool(
            key: DefaultsKey.rankingTrackingPaused,
            fromDisk: base.rankingTrackingPaused,
            context: &context
        )
        return Result(snapshot: next, deferredReplay: context.deferredReplay)
    }

    /// Reconciles all three global shortcut slots while preserving argument-overridden disk
    /// bindings and guaranteeing pairwise distinctness so saves never fail snapshot validation.
    private func syncShortcuts(
        base: AppSettingsSnapshot,
        context: inout SyncContext
    ) -> (application: String?, clipboard: String?, scratchpad: String?) {
        let slots: [(key: String, disk: String?)] = [
            (DefaultsKey.applicationShortcut, base.applicationShortcut),
            (DefaultsKey.clipboardShortcut, base.clipboardShortcut),
            (DefaultsKey.scratchpadShortcut, base.scratchpadShortcut),
        ]
        var resolved = [String?](repeating: nil, count: slots.count)
        var claimed = Set<String>()
        var argClaimed = Set<String>()

        // Pass 1 reserves disk bindings for argument-overridden slots first so Pass 2 cannot let a
        // non-overridden slot steal the same shortcut and fail snapshot validation.
        for (index, slot) in slots.enumerated() where isOverriddenByArguments(slot.key) {
            if context.replayFromDisk, slot.disk != nil {
                context.deferredReplay = true
            }
            if let disk = slot.disk, claimed.insert(disk).inserted {
                resolved[index] = disk
                argClaimed.insert(disk)
            }
        }

        for (index, slot) in slots.enumerated() where !isOverriddenByArguments(slot.key) {
            let disk = slot.disk.flatMap { claimed.contains($0) ? nil : $0 }
            let value = syncValue(
                key: slot.key,
                fromDisk: disk,
                context: &context,
                read: persistentHotkey(forKey:),
                write: { preferences.set($0, forKey: $1) }
            )
            if let value, claimed.insert(value).inserted {
                resolved[index] = value
            } else if let value, argClaimed.contains(value), let disk, claimed.insert(disk).inserted {
                // Keep the displaced disk binding when defaults collided with an argument-reserved slot.
                resolved[index] = disk
            }
        }
        return (resolved[0], resolved[1], resolved[2])
    }

    private func syncBool(
        key: String,
        fromDisk: Bool?,
        context: inout SyncContext
    ) -> Bool? {
        syncValue(
            key: key,
            fromDisk: fromDisk,
            context: &context,
            read: persistentBool(forKey:),
            write: { preferences.set($0, forKey: $1) }
        )
    }

    private func syncValue<Value>(
        key: String,
        fromDisk: Value?,
        context: inout SyncContext,
        read: (String) -> Value?,
        write: (Value, String) -> Void
    ) -> Value? {
        if isOverriddenByArguments(key) {
            if context.replayFromDisk, fromDisk != nil {
                context.deferredReplay = true
            }
            return fromDisk
        }
        if let existing = read(key) {
            return existing
        }
        if context.replayFromDisk, let fromDisk {
            write(fromDisk, key)
            return fromDisk
        }
        return nil
    }

    /// Detects volatile CLI overrides (`-Key value`) so temporary launches never persist over disk state.
    private func isOverriddenByArguments(_ key: String) -> Bool {
        preferences.volatileDomain(forName: UserDefaults.argumentDomain)[key] != nil
    }

    private func persistentHotkey(forKey key: String) -> String? {
        guard let raw = preferences.string(forKey: key),
              HotkeyPreset(rawValue: raw) != nil
        else { return nil }
        return raw
    }

    private func persistentScratchpadFrame(forKey key: String) -> ScratchpadFrame? {
        guard let data = preferences.data(forKey: key) else { return nil }
        return ScratchpadFrame.decode(from: data)
    }

    /// Checks key presence first because `UserDefaults.bool(forKey:)` collapses unset keys to `false`.
    private func persistentBool(forKey key: String) -> Bool? {
        guard preferences.object(forKey: key) != nil else { return nil }
        return preferences.bool(forKey: key)
    }
}
