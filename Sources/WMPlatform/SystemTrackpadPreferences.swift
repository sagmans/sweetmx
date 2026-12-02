// Read-only inspector for macOS Trackpad and Dock 4/5-finger gesture preferences.
//
// Reads Apple's preference domains strictly read-only via `UserDefaults.persistentDomain(forName:)`
// so SweetMX can tell the user which System Settings -> Trackpad -> More Gestures options conflict
// with active window manager gesture bindings without ever mutating system preferences.

import Foundation
import WMCore

/// Reads macOS built-in/Bluetooth trackpad and Dock preference plists (read-only) into a pure
/// `WMCore.SystemGesturePreferences` snapshot.
public enum SystemTrackpadPreferences {
    private enum Domain {
        static let builtInTrackpad = "com.apple.AppleMultitouchTrackpad"
        static let bluetoothTrackpad = "com.apple.driver.AppleBluetoothMultitouch.trackpad"
        static let dock = "com.apple.dock"
    }

    private enum TrackpadKey {
        static let fourFingerHorizSwipe = "TrackpadFourFingerHorizSwipeGesture"
        static let fourFingerVertSwipe = "TrackpadFourFingerVertSwipeGesture"
        static let fourFingerPinch = "TrackpadFourFingerPinchGesture"
        static let fiveFingerPinch = "TrackpadFiveFingerPinchGesture"
    }

    private enum DockKey {
        static let missionControl = "showMissionControlGestureEnabled"
        static let appExpose = "showAppExposeGestureEnabled"
        static let launchpad = "showLaunchpadGestureEnabled"
        static let showDesktop = "showDesktopGestureEnabled"
    }

    /// Reads the live macOS preference domains for the current user (strictly read-only).
    public static func current(defaults: UserDefaults = .standard) -> SystemGesturePreferences {
        let trackpadDomains = [Domain.builtInTrackpad, Domain.bluetoothTrackpad]
            .compactMap { defaults.persistentDomain(forName: $0) }
        let dockDomain = defaults.persistentDomain(forName: Domain.dock)
        return parse(trackpadDomains: trackpadDomains, dockDomain: dockDomain)
    }

    /// Evaluates raw trackpad and Dock preference dictionaries into a pure `SystemGesturePreferences`.
    ///
    /// Separated from `UserDefaults` lookup so tests can cover every preference combination without
    /// touching real macOS preferences.
    public static func parse(
        trackpadDomains: [[String: Any]],
        dockDomain: [String: Any]?
    ) -> SystemGesturePreferences {
        let fourHoriz = isTrackpadGestureEnabled(
            keys: [TrackpadKey.fourFingerHorizSwipe],
            in: trackpadDomains,
            defaultEnabled: true
        )
        let fourVert = isTrackpadGestureEnabled(
            keys: [TrackpadKey.fourFingerVertSwipe],
            in: trackpadDomains,
            defaultEnabled: true
        )
        let pinch = isTrackpadGestureEnabled(
            keys: [TrackpadKey.fourFingerPinch, TrackpadKey.fiveFingerPinch],
            in: trackpadDomains,
            defaultEnabled: true
        )
        return SystemGesturePreferences(
            fourFingerHorizSwipe: fourHoriz,
            fourFingerVertSwipe: fourVert,
            fourOrFiveFingerPinch: pinch,
            missionControlEnabled: boolValue(forKey: DockKey.missionControl, in: dockDomain, defaultValue: true),
            appExposeEnabled: boolValue(forKey: DockKey.appExpose, in: dockDomain, defaultValue: false),
            launchpadEnabled: boolValue(forKey: DockKey.launchpad, in: dockDomain, defaultValue: true),
            showDesktopEnabled: boolValue(forKey: DockKey.showDesktop, in: dockDomain, defaultValue: true)
        )
    }

    private static func isTrackpadGestureEnabled(
        keys: [String],
        in domains: [[String: Any]],
        defaultEnabled: Bool
    ) -> Bool {
        var foundExplicit = false
        for domain in domains {
            for key in keys {
                guard let number = domain[key] as? NSNumber else { continue }
                foundExplicit = true
                if number.intValue != 0 {
                    return true
                }
            }
        }
        return foundExplicit ? false : defaultEnabled
    }

    private static func boolValue(
        forKey key: String,
        in domain: [String: Any]?,
        defaultValue: Bool
    ) -> Bool {
        guard let number = domain?[key] as? NSNumber else {
            return defaultValue
        }
        return number.boolValue
    }
}
