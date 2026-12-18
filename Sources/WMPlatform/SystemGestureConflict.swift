// Read-only inspector and conflict detector for macOS Trackpad and Dock 4/5-finger gesture settings.
//
// Lives in `WMPlatform` (not `WMCore`) because these preference keys and System Settings options
// are macOS-specific. Reads Apple's preference domains strictly read-only via
// `UserDefaults.persistentDomain(forName:)` so SweetMX never mutates system preferences.

import Foundation
import WMCore

/// One macOS System Settings -> Trackpad -> More Gestures option that conflicts with SweetMX's
/// currently bound 4/5-finger gestures.
public enum SystemGestureConflict: String, CaseIterable, Equatable, Sendable {
    /// Horizontal 4-finger swipe switching between full-screen apps or Spaces.
    case swipeBetweenFullScreenApps
    /// Vertical 4-finger swipe opening Mission Control.
    case missionControl
    /// Vertical 4-finger swipe opening App Exposé.
    case appExpose
    /// 4/5-finger pinch closing to open Launchpad.
    case launchpad
    /// 4/5-finger spread revealing the desktop.
    case showDesktop

    /// macOS preference domains read strictly read-only to detect conflicting system gestures.
    private enum Domain {
        static let builtInTrackpad = "com.apple.AppleMultitouchTrackpad"
        static let bluetoothTrackpad = "com.apple.driver.AppleBluetoothMultitouch.trackpad"
        static let dock = "com.apple.dock"
    }

    /// Trackpad domain integer keys (0 disables the gesture; non-zero values enable it).
    private enum TrackpadKey {
        static let fourFingerHorizSwipe = "TrackpadFourFingerHorizSwipeGesture"
        static let fourFingerVertSwipe = "TrackpadFourFingerVertSwipeGesture"
        static let fourFingerPinch = "TrackpadFourFingerPinchGesture"
        static let fiveFingerPinch = "TrackpadFiveFingerPinchGesture"
    }

    /// Dock domain boolean flags controlling individual vertical-swipe and pinch actions.
    private enum DockKey {
        static let missionControl = "showMissionControlGestureEnabled"
        static let appExpose = "showAppExposeGestureEnabled"
        static let launchpad = "showLaunchpadGestureEnabled"
        static let showDesktop = "showDesktopGestureEnabled"
    }

    /// Exact label shown in macOS System Settings -> Trackpad -> More Gestures.
    public var settingName: String {
        switch self {
        case .swipeBetweenFullScreenApps: "Swipe between full-screen applications"
        case .missionControl: "Mission Control"
        case .appExpose: "App Exposé"
        case .launchpad: "Launchpad"
        case .showDesktop: "Show Desktop"
        }
    }

    /// True when macOS allows moving this gesture from 4 fingers to 3 fingers instead of turning off.
    public var supportsThreeFingerAlternative: Bool {
        switch self {
        case .swipeBetweenFullScreenApps, .missionControl, .appExpose: true
        case .launchpad, .showDesktop: false
        }
    }

    /// Reads the current user's macOS trackpad and Dock preferences (strictly read-only) and returns
    /// only the system gestures that are enabled AND collide with at least one binding in `bindings`.
    public static func detect(
        for bindings: BindingTable,
        defaults: UserDefaults = .standard
    ) -> [SystemGestureConflict] {
        guard !bindings.gestureEntries.isEmpty else { return [] }
        let trackpadDomains = [Domain.builtInTrackpad, Domain.bluetoothTrackpad]
            .compactMap { defaults.persistentDomain(forName: $0) }
        let dockDomain = defaults.persistentDomain(forName: Domain.dock)
        return detect(for: bindings, trackpadDomains: trackpadDomains, dockDomain: dockDomain)
    }

    /// Evaluates raw trackpad and Dock preference dictionaries against `bindings`.
    ///
    /// Separated from `UserDefaults` lookup so tests cover every preference combination without
    /// touching live macOS preferences.
    static func detect(
        for bindings: BindingTable,
        trackpadDomains: [[String: Any]],
        dockDomain: [String: Any]?
    ) -> [SystemGestureConflict] {
        let boundGestures = bindings.gestureEntries.map(\.gesture)
        guard !boundGestures.isEmpty else { return [] }

        var conflicts: [SystemGestureConflict] = []
        if boundGestures.contains(where: \.isHorizontalSwipe),
           isTrackpadGestureEnabled(keys: [TrackpadKey.fourFingerHorizSwipe], in: trackpadDomains)
        {
            conflicts.append(.swipeBetweenFullScreenApps)
        }
        if boundGestures.contains(where: \.isVerticalSwipe),
           isTrackpadGestureEnabled(keys: [TrackpadKey.fourFingerVertSwipe], in: trackpadDomains)
        {
            if boolValue(forKey: DockKey.missionControl, in: dockDomain, defaultValue: true) {
                conflicts.append(.missionControl)
            }
            if boolValue(forKey: DockKey.appExpose, in: dockDomain, defaultValue: false) {
                conflicts.append(.appExpose)
            }
        }
        if boundGestures.contains(where: \.isPinch),
           isTrackpadGestureEnabled(keys: [TrackpadKey.fourFingerPinch, TrackpadKey.fiveFingerPinch], in: trackpadDomains)
        {
            if boolValue(forKey: DockKey.launchpad, in: dockDomain, defaultValue: true) {
                conflicts.append(.launchpad)
            }
            if boolValue(forKey: DockKey.showDesktop, in: dockDomain, defaultValue: true) {
                conflicts.append(.showDesktop)
            }
        }
        return conflicts
    }

    /// Returns true if any trackpad plist explicitly enables one of `keys`, or when none of the
    /// plists set the key (macOS defaults enable 4/5-finger trackpad gestures out of the box).
    private static func isTrackpadGestureEnabled(keys: [String], in domains: [[String: Any]]) -> Bool {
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
        return !foundExplicit
    }

    /// Reads plist booleans and integer `0`/`1` flags via `NSNumber`, falling back to macOS defaults.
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
