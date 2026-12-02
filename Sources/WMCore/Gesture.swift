// Pure multi-finger trackpad gesture recognizer, fixed gesture allowlist, and system-conflict model.
//
// Foundation only so `wm-sim` replays real MacBook trackpad recordings deterministically with no
// private framework, no trackpad hardware, and no permissions. The recognizer accepts 4-finger
// swipes and 4- or 5-finger pinches (real macOS pinches place thumb plus four fingers), ignores
// 1-, 2-, and 3-finger touches completely, and emits at most one gesture per placement of the hand.

import Foundation

/// Fixed allowlist of trackpad gestures accepted in `window-manager.toml` `[bindings]`.
///
/// Mirrors `KeyNames` so untrusted config files can only bind named gestures from this closed set.
public enum TrackpadGesture: String, CaseIterable, Hashable, Sendable {
    case swipeLeft = "swipe-left-4"
    case swipeRight = "swipe-right-4"
    case swipeUp = "swipe-up-4"
    case swipeDown = "swipe-down-4"
    case pinchIn = "pinch-in-4"
    case pinchOut = "pinch-out-4"

    /// Space-separated aliases accepted in config files so `"swipe left 4"` and `"swipe-left-4"`
    /// resolve to the same gesture for duplicate detection and dispatch.
    private static let aliases: [String: TrackpadGesture] = [
        "swipe left 4": .swipeLeft,
        "swipe right 4": .swipeRight,
        "swipe up 4": .swipeUp,
        "swipe down 4": .swipeDown,
        "pinch in 4": .pinchIn,
        "pinch out 4": .pinchOut,
    ]

    private static let lookup: [String: TrackpadGesture] = {
        var map = Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0) })
        for (alias, gesture) in aliases {
            map[alias] = gesture
        }
        return map
    }()

    /// Prefixes that distinguish an unknown gesture spelling from an unknown keyboard key name.
    private static let gesturePrefixes = ["swipe", "pinch", "gesture"]
    private static let chordSeparator: Character = "+"

    /// Canonical config and diagnostic spelling, e.g. `"swipe-left-4"`.
    public var displayName: String {
        rawValue
    }

    /// True for horizontal 4-finger swipes (used to detect conflicts with macOS Space swipes).
    public var isHorizontalSwipe: Bool {
        self == .swipeLeft || self == .swipeRight
    }

    /// True for vertical 4-finger swipes (used to detect conflicts with Mission Control / App Exposé).
    public var isVerticalSwipe: Bool {
        self == .swipeUp || self == .swipeDown
    }

    /// True for 4/5-finger pinches (used to detect conflicts with Launchpad / Show Desktop).
    public var isPinch: Bool {
        self == .pinchIn || self == .pinchOut
    }

    /// Looks up one gesture name (case-insensitive ASCII, collapsing runs of ASCII spaces).
    public static func named(_ raw: String) -> TrackpadGesture? {
        let normalized = normalizeLookupKey(raw)
        return lookup[normalized]
    }

    /// True when `raw` looks like an attempted gesture name rather than a keyboard chord, so config
    /// validation reports `"unknown gesture name"` instead of `"unknown key name"`.
    static func looksLikeGesture(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains(chordSeparator) else { return false }
        let lowered = trimmed.asciiLowercased
        return gesturePrefixes.contains { prefix in
            lowered == prefix
                || lowered.hasPrefix("\(prefix)-")
                || lowered.hasPrefix("\(prefix) ")
                || lowered.hasPrefix("\(prefix)_")
        }
    }

    private static func normalizeLookupKey(_ raw: String) -> String {
        let words = raw.trimmingCharacters(in: .whitespaces)
            .split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        return words.joined(separator: " ").asciiLowercased
    }
}

/// One finger contact sample in normalized trackpad coordinates (`x`, `y` in `0...1`, with `y`
/// growing away from the user toward the top edge of the trackpad).
public struct TouchFinger: Equatable, Codable, Sendable {
    public let id: Int32
    public let state: Int32
    public let x: Float
    public let y: Float

    public init(id: Int32, state: Int32, x: Float, y: Float) {
        self.id = id
        self.state = state
        self.x = x
        self.y = y
    }
}

/// One timestamped snapshot of every contact reported by a multitouch surface.
///
/// Field names match the JSONL recording format captured in the S1 trackpad spike so recorded
/// hardware captures replay directly without translation.
public struct TouchFrame: Equatable, Codable, Sendable {
    public let t: Double
    public let fingers: [TouchFinger]

    public init(t: Double, fingers: [TouchFinger]) {
        self.t = t
        self.fingers = fingers
    }
}

/// Pure, stateful stream recognizer turning `TouchFrame` values into at most one `TrackpadGesture`
/// per hand placement.
///
/// - Accepts 4-finger swipes and 4- or 5-finger pinches (re-anchoring the start snapshot whenever
///   touching finger count changes between 4 and 5 before firing).
/// - Never fires a swipe with 5 fingers so hand drift during a 5-finger pinch or palm rest cannot
///   misfire as a workspace switch.
/// - Ignores 1-, 2-, and 3-finger contacts completely so pointer motion, 2-finger scrolling/pinching,
///   and 3-finger dragging stay untouched.
/// - Latches after firing until a frame with zero touching fingers arrives.
public struct GestureRecognizer: Sendable {
    public enum Threshold {
        /// MultitouchSupport contact states representing skin actively on the trackpad glass
        /// (`4` = touching, `5` = breaking touch while still tracked).
        public static let touchingStates: ClosedRange<Int32> = 4 ... 5
        /// Minimum simultaneous touching fingers for any window manager gesture.
        public static let minimumFingers = 4
        /// Exact finger count required to trigger directional swipes.
        public static let swipeFingerCount = 4
        /// Maximum simultaneous touching fingers accepted for pinches (thumb + 4 fingers).
        public static let maximumPinchFingers = 5
        /// Share of trackpad width or height the centroid must travel to trigger a swipe.
        public static let swipeDistance: Float = 0.12
        /// Natural log of spread ratio required to trigger a pinch (~30% closer or wider).
        public static let pinchLogRatio: Float = 0.26
        /// Normalized score at or above which a swipe or pinch crosses its trigger threshold.
        public static let triggerScore: Float = 1.0
        /// Degenerate spread floor guarding `logf(spread / baseline.spread)` against division by zero.
        public static let minimumSpread: Float = 1e-5
        /// Defensive upper bound on contacts accepted in one frame (hardware caps near 11).
        public static let maximumContactsPerFrame = 32
    }

    private struct Baseline: Sendable {
        let fingerCount: Int
        let centerX: Float
        let centerY: Float
        let spread: Float
    }

    private struct FrameMetrics {
        let centerX: Float
        let centerY: Float
        let spread: Float
    }

    private var baseline: Baseline?
    private var fired = false

    public init() {}

    /// Clears any in-progress gesture and latch (used on sleep/wake or monitor stop/start).
    public mutating func reset() {
        baseline = nil
        fired = false
    }

    /// Feeds one contact frame and returns a gesture at most once until all fingers lift.
    public mutating func feed(_ frame: TouchFrame) -> TrackpadGesture? {
        guard frame.fingers.count <= Threshold.maximumContactsPerFrame else {
            if !fired {
                baseline = nil
            }
            return nil
        }
        let touching = frame.fingers.filter { Threshold.touchingStates.contains($0.state) }
        guard !touching.isEmpty else {
            reset()
            return nil
        }
        guard !fired else { return nil }

        let count = touching.count
        guard count >= Threshold.minimumFingers, count <= Threshold.maximumPinchFingers, let metrics = Self.measure(touching) else {
            baseline = nil
            return nil
        }
        guard let start = baseline, start.fingerCount == count else {
            baseline = Baseline(
                fingerCount: count,
                centerX: metrics.centerX,
                centerY: metrics.centerY,
                spread: metrics.spread
            )
            return nil
        }
        guard let gesture = Self.classify(metrics, against: start) else { return nil }
        fired = true
        return gesture
    }

    private static func measure(_ touching: [TouchFinger]) -> FrameMetrics? {
        var sumX: Float = 0
        var sumY: Float = 0
        for finger in touching {
            guard finger.x.isFinite, finger.y.isFinite else { return nil }
            sumX += finger.x
            sumY += finger.y
        }
        let count = Float(touching.count)
        let centerX = sumX / count
        let centerY = sumY / count
        guard centerX.isFinite, centerY.isFinite else { return nil }

        var sumDistance: Float = 0
        for finger in touching {
            sumDistance += hypotf(finger.x - centerX, finger.y - centerY)
        }
        let spread = sumDistance / count
        guard spread.isFinite, spread > Threshold.minimumSpread else { return nil }
        return FrameMetrics(centerX: centerX, centerY: centerY, spread: spread)
    }

    private static func classify(_ metrics: FrameMetrics, against start: Baseline) -> TrackpadGesture? {
        let dx = metrics.centerX - start.centerX
        let dy = metrics.centerY - start.centerY
        let swipeScore = max(abs(dx), abs(dy)) / Threshold.swipeDistance
        let logRatio = logf(metrics.spread / start.spread)
        let pinchScore = abs(logRatio) / Threshold.pinchLogRatio
        guard swipeScore.isFinite, logRatio.isFinite, pinchScore.isFinite else { return nil }

        // With 5 fingers (thumb + 4 fingers), only pinches may fire so a 5-finger slide or palm
        // drift never fires a workspace switch.
        if start.fingerCount == Threshold.maximumPinchFingers {
            guard pinchScore >= Threshold.triggerScore, pinchScore > swipeScore else { return nil }
            return logRatio < 0 ? .pinchIn : .pinchOut
        }
        guard max(swipeScore, pinchScore) >= Threshold.triggerScore else { return nil }
        if pinchScore > swipeScore {
            return logRatio < 0 ? .pinchIn : .pinchOut
        }
        if abs(dx) > abs(dy) {
            return dx < 0 ? .swipeLeft : .swipeRight
        }
        // Normalized y increases away from the user.
        return dy > 0 ? .swipeUp : .swipeDown
    }
}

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

/// One macOS System Settings → Trackpad → More Gestures option that conflicts with SweetMX's
/// currently bound 4/5-finger gestures.
public enum SystemGestureConflict: String, CaseIterable, Equatable, Sendable {
    case swipeBetweenFullScreenApps
    case missionControl
    case appExpose
    case launchpad
    case showDesktop

    /// Exact label shown in macOS System Settings → Trackpad → More Gestures.
    public var settingName: String {
        switch self {
        case .swipeBetweenFullScreenApps: "Swipe between full-screen applications"
        case .missionControl: "Mission Control"
        case .appExpose: "App Exposé"
        case .launchpad: "Launchpad"
        case .showDesktop: "Show Desktop"
        }
    }

    /// Plain-language instruction for disabling this specific macOS gesture conflict.
    public var guidance: String {
        switch self {
        case .swipeBetweenFullScreenApps, .missionControl, .appExpose:
            "\(settingName) — set to Off (or 3 fingers)"
        case .launchpad, .showDesktop:
            "\(settingName) — turn off"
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

    /// One-line summary suitable for a menu tooltip naming every active conflicting setting.
    public static func tooltipText(for conflicts: [SystemGestureConflict]) -> String {
        let names = conflicts.map(\.settingName).joined(separator: ", ")
        return "In System Settings → Trackpad → More Gestures, turn off or move to 3 fingers: \(names)."
    }

    /// Multi-line guidance list suitable for the first-enable notice panel.
    public static func noticeBody(for conflicts: [SystemGestureConflict]) -> String {
        let bullets = conflicts.map { "• \($0.guidance)" }.joined(separator: "\n")
        return "Open System Settings → Trackpad → More Gestures and disable these conflicting 4-finger gestures so macOS does not intercept SweetMX:\n\n\(bullets)"
    }
}
