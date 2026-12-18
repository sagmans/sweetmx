// Pure multi-finger trackpad gesture recognizer and fixed gesture allowlist.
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

    private static let asciiSpace: Character = " "
    private static let chordSeparator: Character = "+"
    /// Prefixes that distinguish an unknown gesture spelling from an unknown keyboard key name.
    private static let gesturePrefixes = ["swipe", "pinch", "gesture"]

    /// Derived lookup accepting both canonical hyphenated names (`"swipe-left-4"`) and their
    /// single-space equivalents (`"swipe left 4"`), so aliases never drift from `allCases`.
    private static let lookup: [String: TrackpadGesture] = {
        var map: [String: TrackpadGesture] = [:]
        map.reserveCapacity(allCases.count * 2)
        for gesture in allCases {
            map[gesture.rawValue] = gesture
            map[gesture.rawValue.replacingOccurrences(of: "-", with: " ")] = gesture
        }
        return map
    }()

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

    /// Looks up one gesture name (case-insensitive ASCII, collapsing runs of ASCII spaces only).
    ///
    /// Rejects tabs, newlines, and Unicode whitespace so untrusted config keys cannot smuggle
    /// non-ASCII separators into gesture names.
    public static func named(_ raw: String) -> TrackpadGesture? {
        guard !raw.contains(where: { $0 != asciiSpace && $0.isWhitespace }) else { return nil }
        let normalized = raw.split(separator: asciiSpace, omittingEmptySubsequences: true)
            .joined(separator: String(asciiSpace))
            .asciiLowercased
        return normalized.isEmpty ? nil : lookup[normalized]
    }

    /// True when `raw` looks like an attempted gesture name rather than a keyboard chord, so config
    /// validation reports `"unknown gesture name"` instead of `"unknown key name"`.
    static func looksLikeGesture(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(chordSeparator) else { return false }
        let lowered = trimmed.asciiLowercased
        return gesturePrefixes.contains { prefix in
            guard lowered.hasPrefix(prefix) else { return false }
            guard let next = lowered.dropFirst(prefix.count).first else { return true }
            return next == "-" || next == "_" || next.isWhitespace
        }
    }
}

/// One finger contact sample in normalized trackpad coordinates (`x`, `y` in `0...1`, with `y`
/// growing away from the user toward the top edge of the trackpad).
public struct TouchFinger: Equatable, Codable, Sendable {
    /// Stable contact identifier across frames so finger-set changes can trigger re-anchoring.
    public let id: Int32
    /// Raw `MultitouchSupport` contact state (`4` = touching, `5` = breaking touch).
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
/// Field names match the JSONL recording format captured from real MacBook trackpad hardware so
/// recorded captures replay directly in `wm-sim` without translation.
public struct TouchFrame: Equatable, Codable, Sendable {
    /// Monotonic sample timestamp in seconds from the multitouch callback or recording.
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
/// - Accepts 4-finger swipes and 4- or 5-finger pinches (re-anchoring whenever active touching
///   finger IDs change before firing).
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
        /// Degenerate spread floor guarding `logf(spread / start.spread)` against division by zero.
        public static let minimumSpread: Float = 1e-5
        /// Defensive upper bound on contacts accepted in one frame (hardware caps near 11).
        public static let maximumContactsPerFrame = 32
    }

    private struct FrameMetrics: Sendable {
        /// Sorted so active finger-set comparisons do not depend on callback array order.
        let fingerIDs: [Int32]
        let centerX: Float
        let centerY: Float
        let spread: Float

        var fingerCount: Int {
            fingerIDs.count
        }
    }

    private enum Phase: Sendable {
        case idle
        case tracking(FrameMetrics)
        /// Absorbs subsequent frames until all fingers lift so one gesture cannot repeat continuously.
        case latched
    }

    private var phase: Phase = .idle

    public init() {}

    /// True when no placement is active or latched (used to prune per-device recognizer entries).
    public var isIdle: Bool {
        if case .idle = phase {
            return true
        }
        return false
    }

    /// Clears any in-progress gesture and latch (used on sleep/wake or monitor stop/start).
    public mutating func reset() {
        phase = .idle
    }

    /// Feeds one contact frame and returns a gesture at most once until all fingers lift.
    public mutating func feed(_ frame: TouchFrame) -> TrackpadGesture? {
        guard frame.fingers.count <= Threshold.maximumContactsPerFrame else {
            // Leave `.latched` intact so an anomalous contact burst cannot unlatch and refire.
            if case .tracking = phase {
                phase = .idle
            }
            return nil
        }
        let touching = frame.fingers.filter { Threshold.touchingStates.contains($0.state) }
        guard !touching.isEmpty else {
            phase = .idle
            return nil
        }
        if case .latched = phase {
            return nil
        }

        let count = touching.count
        guard count >= Threshold.minimumFingers,
              count <= Threshold.maximumPinchFingers,
              let metrics = Self.measure(touching)
        else {
            phase = .idle
            return nil
        }
        // Re-anchor whenever the set of active finger IDs changes (including 4 <-> 5 transitions or
        // a simultaneous lift+land swap) so centroid/spread deltas never compare different contacts.
        guard case let .tracking(start) = phase, start.fingerIDs == metrics.fingerIDs else {
            phase = .tracking(metrics)
            return nil
        }
        guard let gesture = Self.classify(metrics, against: start) else { return nil }
        phase = .latched
        return gesture
    }

    /// Fails closed on non-finite coordinates or near-zero spread so `logf` ratios never yield NaN.
    private static func measure(_ touching: [TouchFinger]) -> FrameMetrics? {
        var sumX: Float = 0
        var sumY: Float = 0
        var ids: [Int32] = []
        ids.reserveCapacity(touching.count)
        for finger in touching {
            guard finger.x.isFinite, finger.y.isFinite else { return nil }
            sumX += finger.x
            sumY += finger.y
            ids.append(finger.id)
        }
        ids.sort()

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
        return FrameMetrics(fingerIDs: ids, centerX: centerX, centerY: centerY, spread: spread)
    }

    private static func classify(_ metrics: FrameMetrics, against start: FrameMetrics) -> TrackpadGesture? {
        let dx = metrics.centerX - start.centerX
        let dy = metrics.centerY - start.centerY
        let swipeScore = max(abs(dx), abs(dy)) / Threshold.swipeDistance
        let logRatio = logf(metrics.spread / start.spread)
        let pinchScore = abs(logRatio) / Threshold.pinchLogRatio
        guard swipeScore.isFinite, logRatio.isFinite, pinchScore.isFinite else { return nil }

        // Pinch wins only when strictly stronger than swipe so clear pinches override incidental
        // drift while ambiguous 4-finger motion favors directional swipes.
        if pinchScore >= Threshold.triggerScore, pinchScore > swipeScore {
            return logRatio < 0 ? .pinchIn : .pinchOut
        }
        // Only 4-finger contacts trigger swipes so 5-finger palm drift never switches workspaces.
        guard start.fingerCount == Threshold.swipeFingerCount, swipeScore >= Threshold.triggerScore else {
            return nil
        }
        if abs(dx) > abs(dy) {
            return dx < 0 ? .swipeLeft : .swipeRight
        }
        // Normalized y increases away from the user.
        return dy > 0 ? .swipeUp : .swipeDown
    }
}
