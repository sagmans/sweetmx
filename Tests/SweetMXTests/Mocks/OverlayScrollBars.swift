// In-process scroll bar override keeping snapshot layouts independent of attached pointing devices.

import Foundation

/// Pins macOS scroll views in the test process to overlay style before AppKit initializes its first
/// scroll view.
///
/// With macOS's default "Automatically based on mouse or trackpad" setting, plugging in a wheel
/// mouse switches AppKit to legacy scrollbars and reserves a 17 pt gutter inside SwiftUI
/// `ScrollView`s, causing snapshot references recorded on a trackpad to fail. Writing only to the
/// volatile argument domain keeps the setting strictly in-memory for the test process without
/// touching the user's preferences.
enum OverlayScrollBars {
    private static let preferenceKey = "AppleShowScrollBars"
    private static let overlayValue = "WhenScrolling"

    static func pin() {
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        guard arguments[preferenceKey] as? String != overlayValue else { return }
        arguments[preferenceKey] = overlayValue
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}
