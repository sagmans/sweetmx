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

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
    }

    /// Read on each use, never cached, so `defaults write` takes effect without a relaunch. A missing
    /// or non-boolean value reads as on; an explicit `false` disables uninstall.
    var isEnabled: Bool {
        preferences.object(forKey: Self.preferenceKey) as? Bool ?? true
    }
}
