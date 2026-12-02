// Read-only inspector and conflict detector for macOS Trackpad and Dock 4/5-finger gesture settings.
//
// Lives in `WMPlatform` (not `WMCore`) because these preference keys and System Settings options
// are macOS-specific. Reads Apple's preference domains strictly read-only via
// `UserDefaults.persistentDomain(forName:)` so SweetMX never mutates system preferences.

import Foundation
import WMCore

/// Read-only snapshot of macOS Trackpad and Dock gesture settings used to detect conflicts with
/// SweetMX's active 4/5-finger trackpad bindings.
public struct SystemGesturePreferences: Equatable, Sendable {
    public let fourFingerHorizSwipe: Bool
    public let fourFingerVertSwipe: Bool
    public let fourOrFiveFingerPinch: Bool
    public let missionControlEnabled: Bool
    public let appExposeEnabled: Bool
    public let launchpadEnabled: Bool
    public let showDesktopEnabled: Bool

    public init(
        fourFingerHorizSwipe: Bool,
        fourFingerVertSwipe: Bool,
        fourOrFiveFingerPinch: Bool,
        missionControlEnabled: Bool,
        appExposeEnabled: Bool,
        launchpadEnabled: Bool,
        showDesktopEnabled: Bool
    ) {
        self.fourFingerHorizSwipe = fourFingerHorizSwipe
        self.fourFingerVertSwipe = fourFingerVertSwipe
        self.fourOrFiveFingerPinch = fourOrFiveFingerPinch
        self.missionControlEnabled = missionControlEnabled
        self.appExposeEnabled = appExposeEnabled
        self.launchpadEnabled = launchpadEnabled
        self.showDesktopEnabled = showDesktopEnabled
    }
}

/// One macOS System Settings -> Trackpad -> More Gestures option that conflicts with SweetMX's
/// currently bound 4/5-finger gestures.
public enum SystemGestureConflict: String, CaseIterable, Equatable, Sendable {
    case swipeBetweenFullScreenApps
    case missionControl
    case appExpose
    case launchpad
    case showDesktop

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

    /// Returns only the macOS system gestures that are currently enabled AND collide with at least
    /// one active gesture binding in `bindings`.
    public static func detect(
        preferences: SystemGesturePreferences,
        bindings: BindingTable
    ) -> [SystemGestureConflict] {
        let boundGestures = bindings.gestureEntries.map(\.gesture)
        guard !boundGestures.isEmpty else { return [] }

        let hasHorizSwipe = boundGestures.contains(where: \.isHorizontalSwipe)
        let hasVertSwipe = boundGestures.contains(where: \.isVerticalSwipe)
        let hasPinch = boundGestures.contains(where: \.isPinch)

        var conflicts: [SystemGestureConflict] = []
        if hasHorizSwipe, preferences.fourFingerHorizSwipe {
            conflicts.append(.swipeBetweenFullScreenApps)
        }
        if hasVertSwipe, preferences.fourFingerVertSwipe {
            if preferences.missionControlEnabled {
                conflicts.append(.missionControl)
            }
            if preferences.appExposeEnabled {
                conflicts.append(.appExpose)
            }
        }
        if hasPinch, preferences.fourOrFiveFingerPinch {
            if preferences.launchpadEnabled {
                conflicts.append(.launchpad)
            }
            if preferences.showDesktopEnabled {
                conflicts.append(.showDesktop)
            }
        }
        return conflicts
    }
}

/// Reads macOS built-in/Bluetooth trackpad and Dock preference plists (read-only) into a pure
/// `SystemGesturePreferences` snapshot.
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
        SystemGesturePreferences(
            fourFingerHorizSwipe: isTrackpadGestureEnabled(keys: [TrackpadKey.fourFingerHorizSwipe], in: trackpadDomains),
            fourFingerVertSwipe: isTrackpadGestureEnabled(keys: [TrackpadKey.fourFingerVertSwipe], in: trackpadDomains),
            fourOrFiveFingerPinch: isTrackpadGestureEnabled(
                keys: [TrackpadKey.fourFingerPinch, TrackpadKey.fiveFingerPinch],
                in: trackpadDomains
            ),
            missionControlEnabled: boolValue(forKey: DockKey.missionControl, in: dockDomain, defaultValue: true),
            appExposeEnabled: boolValue(forKey: DockKey.appExpose, in: dockDomain, defaultValue: false),
            launchpadEnabled: boolValue(forKey: DockKey.launchpad, in: dockDomain, defaultValue: true),
            showDesktopEnabled: boolValue(forKey: DockKey.showDesktop, in: dockDomain, defaultValue: true)
        )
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
