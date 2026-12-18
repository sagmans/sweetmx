// Opt-out `UserDefaults` preference gating app uninstall entry points across the launcher.
//
// Read live without caching so `defaults write` takes effect immediately; reconciled with
// `app-settings.json` through `AppSettingsReconciler`.

import Foundation

/// The person's choice to use app uninstall.
///
/// On by default so `⌘U`, the row context menu, and the footer hint work out of the box, while an
/// explicit `false` preference still turns uninstall off everywhere. The launcher model holds one
/// value, so the key handler, the row menu, the footer and the prompt all follow the same answer,
/// and tests inject their own preferences like `HotkeyManager` and `WindowManagerMenu` do.
struct UninstallSettings {
    /// Same naming as `WindowManagerMenu.preferenceKey`; `docs/UNINSTALL.md` quotes it.
    static let preferenceKey = "Uninstall.enabled"

    private let preferences: UserDefaults

    /// Injected so tests isolate preference reads from the standard defaults domain.
    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
    }

    /// Read on each use, never cached, so `defaults write` takes effect without a relaunch. A missing
    /// value reads as on; any present value follows `UserDefaults.bool(forKey:)` so `-bool false`,
    /// string `"false"`/`"NO"`/`"0"`, launch arguments, and malformed values all disable uninstall.
    var isEnabled: Bool {
        guard preferences.object(forKey: Self.preferenceKey) != nil else { return true }
        return preferences.bool(forKey: Self.preferenceKey)
    }
}
