// Multi-display geometry, AppKit-to-Accessibility coordinate conversion, hiding-corner selection,
// and safe visible-area clamping for window placement and crash rescue.

import AppKit
import WMCore

/// An unobstructed outer bottom corner where hidden windows rest.
///
/// Hiding off the right edge leaves a window's left edge 1 pt on screen regardless of width;
/// hiding off the left edge shifts the origin left by the window's width so its right edge
/// keeps that 1 pt strip on screen without macOS snapping the window back in.
struct HidingCorner: Equatable, Sendable {
    /// Outer vertical edge of a monitor chosen so hidden windows spill off-screen rather than onto neighbors.
    enum Edge: Equatable, Sendable {
        /// Shifts origin left by the floored window width so the right 1 pt strip stays on screen.
        case left
        /// Places origin 1 pt inside the monitor's right edge regardless of window width.
        case right
    }

    let screen: Rect
    let edge: Edge

    private var anchorX: Double {
        edge == .right ? screen.maxX - Display.hiddenInset : screen.x + Display.hiddenInset
    }

    private var anchorY: Double {
        screen.maxY - Display.hiddenInset
    }

    /// Where to move a window of `windowWidth` so only a 1 pt strip remains on screen.
    /// Flooring the width avoids rounding a fractional point to zero visibility, which causes
    /// macOS to snap the window back onto the display.
    func origin(forWindowWidth windowWidth: Double) -> Point {
        switch edge {
        case .right:
            return Point(x: anchorX, y: anchorY)
        case .left:
            let span = windowWidth.isFinite && windowWidth > 0 ? floor(windowWidth) : 0
            return Point(x: anchorX - span, y: anchorY)
        }
    }

    /// True when `frame` is parked at this corner, even when macOS clamps the vertical
    /// position upward to keep the title bar above the bottom of the display. Checking
    /// `screen.y` keeps windows on a display strictly above this one from matching.
    func holds(_ frame: Rect, tolerance: Double) -> Bool {
        guard frame.y >= screen.y - tolerance else { return false }
        switch edge {
        case .right:
            return frame.x >= anchorX - tolerance
        case .left:
            return frame.maxX <= anchorX + tolerance
        }
    }

    /// True when `other` sits across the outer edge or below this corner, so a hidden window
    /// parked here would spill onto `other`.
    func isBlocked(by other: Rect) -> Bool {
        guard other.maxY > screen.y else { return false }
        switch edge {
        case .right:
            return other.maxX > anchorX
        case .left:
            return other.x < anchorX
        }
    }
}

/// Where windows may go, in the coordinates of the Accessibility API: origin at the top left of
/// the main display, `y` growing downward. AppKit measures from the bottom left, so this is the
/// one place that turns one into the other.
public struct Display: Equatable, Sendable {
    /// One connected physical monitor with its CoreGraphics display ID, full bounds, and usable
    /// tiling area (excluding menu bar and Dock) in Accessibility coordinates.
    public struct Monitor: Equatable, Sendable {
        /// Stable CoreGraphics display ID (`NSScreenNumber`), or 1-based fallback when unavailable.
        public let id: DisplayID
        /// Full monitor bounds in Accessibility coordinates, used for overlap and hiding-corner checks.
        public let frame: Rect
        /// Usable monitor bounds excluding menu bar and Dock, used for tiling and rescue clamping.
        public let tilingArea: Rect

        public init(id: DisplayID, frame: Rect, tilingArea: Rect) {
            self.id = id
            self.frame = frame
            self.tilingArea = tilingArea
        }
    }

    /// All connected usable monitors, primary display first. Always non-empty.
    public let monitors: [Monitor]
    /// The main display without the menu bar and the Dock. Tiled windows fill it on single-display
    /// setups; multi-display setups tile each monitor's `tilingArea`.
    public var tilingArea: Rect {
        monitors[0].tilingArea
    }

    /// Pure `WMCore` view of every connected display, primary first.
    public var screens: [DisplayScreen] {
        monitors.map { DisplayScreen(id: $0.id, frame: $0.tilingArea) }
    }

    /// Default unobstructed outer bottom corner for displays whose own left and right edges are
    /// both adjacent to other monitors (and fallback when a window's display ID is unavailable).
    private let fallbackHidingCorner: HidingCorner
    /// Per-monitor hiding corner: each display hides its own windows on an unobstructed outer
    /// corner of itself whenever one exists so workspace switches never drag windows across
    /// displays (avoiding height clamping and macOS cross-Space focus bounces), falling back to
    /// `fallbackHidingCorner` for interior monitors.
    let hidingCorners: [DisplayID: HidingCorner]

    /// How much of a hidden window stays on the display, in points. macOS moves a window back
    /// when no part of it is on any display.
    static let hiddenInset = 1.0
    /// Tolerance along a monitor's top edge when deciding whether a restored title bar is already
    /// comfortably reachable without clamping.
    private static let edgeTolerance = 1.0
    /// Minimum title-bar height in points that must remain inside a monitor for a restored window to stay draggable.
    private static let minimumTitleBarHeight = 40.0
    /// `NSScreen.deviceDescription` key exposing the monitor's `CGDirectDisplayID`.
    private static let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

    /// Hiding corner for windows owned by `displayID`, preferring an unobstructed outer corner on
    /// that monitor before falling back to `fallbackHidingCorner`.
    func hidingCorner(for displayID: DisplayID?) -> HidingCorner {
        displayID.flatMap { hidingCorners[$0] } ?? fallbackHidingCorner
    }

    /// True when `frame` rests at any connected display's hiding corner (within `tolerance`), away
    /// from the tiling area.
    public func isHidden(_ frame: Rect, tolerance: Double) -> Bool {
        hidingCorners.values.contains { $0.holds(frame, tolerance: tolerance) }
    }

    /// The connected monitor containing the largest portion of `rect` (or nearest monitor when
    /// disjoint), falling back to the primary display.
    public func displayID(containing rect: Rect) -> DisplayID {
        guard rect.isUsable else { return monitors[0].id }
        var bestID = monitors[0].id
        var bestArea = 0.0
        for monitor in monitors {
            let area = Self.overlapArea(rect, monitor.frame)
            if area > bestArea {
                bestArea = area
                bestID = monitor.id
            }
        }
        if bestArea > 0 {
            return bestID
        }
        return nearestMonitor(to: rect).id
    }

    /// Returns `rect` unchanged when it is already comfortably visible on a connected monitor;
    /// otherwise moves and shrinks it into the nearest connected monitor's tiling area so crash
    /// rescue or display disconnect restore never leaves a window off-screen.
    public func clampToVisible(_ rect: Rect) -> Rect {
        if rect.isUsable, isReachableOnConnectedMonitor(rect) {
            return rect
        }
        let target = nearestMonitor(to: rect).tilingArea
        let width = rect.width.isFinite && rect.width > 0 ? min(rect.width, target.width) : target.width
        let height = rect.height.isFinite && rect.height > 0 ? min(rect.height, target.height) : target.height
        let clampedX = rect.x.isFinite ? min(max(rect.x, target.x), target.maxX - width) : target.x
        let clampedY = rect.y.isFinite ? min(max(rect.y, target.y), target.maxY - height) : target.y
        return Rect(x: clampedX.rounded(), y: clampedY.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// The displays as they are now. Nil while the Mac has no usable display, for example with
    /// the lid closed and no monitor.
    @MainActor
    public static func current() -> Display? {
        let screens = NSScreen.screens.enumerated().map { index, screen in
            let rawID = (screen.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value
            let id = DisplayID(rawID.flatMap { $0 > 0 ? $0 : nil } ?? UInt32(index + 1))
            return Screen(id: id, frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
        return make(screens: screens)
    }

    /// One display as AppKit reports it. A value of its own so the arithmetic below needs no
    /// real display.
    struct Screen {
        let id: DisplayID
        let frame: CGRect
        let visibleFrame: CGRect

        init(id: DisplayID = .main, frame: CGRect, visibleFrame: CGRect) {
            self.id = id
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    /// `screens` is in AppKit's order: the first one is the main display, which holds the origin
    /// of both coordinate systems.
    static func make(screens: [Screen]) -> Display? {
        guard let main = screens.first else { return nil }
        let top = main.frame.maxY
        func axRect(_ rect: CGRect) -> Rect {
            Rect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        var seen: Set<DisplayID> = []
        var monitors: [Monitor] = []
        for screen in screens where seen.insert(screen.id).inserted {
            // Skip duplicate IDs (e.g. mirrored displays) and degenerate empty geometries.
            let area = axRect(screen.visibleFrame)
            let full = axRect(screen.frame)
            guard area.isUsable, full.isUsable else { continue }
            monitors.append(Monitor(id: screen.id, frame: full, tilingArea: area))
        }
        guard let primary = monitors.first else { return nil }
        let otherRects = monitors.dropFirst().map(\.frame)
        let fallbackCorner = chooseHidingCorner(main: primary.frame, others: otherRects)
        var corners: [DisplayID: HidingCorner] = [primary.id: fallbackCorner]
        corners.reserveCapacity(monitors.count)
        for monitor in monitors.dropFirst() {
            let siblings = monitors.compactMap { $0.id == monitor.id ? nil : $0.frame }
            corners[monitor.id] = unobstructedCorner(for: monitor.frame, others: siblings) ?? fallbackCorner
        }
        return Display(monitors: monitors, fallbackHidingCorner: fallbackCorner, hidingCorners: corners)
    }

    /// Requires both minimum body overlap and a reachable top title-bar strip so rescue never
    /// leaves a window technically intersecting a monitor while impossible to drag.
    private func isReachableOnConnectedMonitor(_ rect: Rect) -> Bool {
        let neededWidth = min(rect.width, Size.smallestWindow.width)
        let neededHeight = min(rect.height, Size.smallestWindow.height)
        let titleBarNeed = min(rect.height, Self.minimumTitleBarHeight)
        return monitors.contains { monitor in
            let area = monitor.tilingArea
            let shared = Self.overlap(of: rect, with: area)
            return shared.width >= neededWidth
                && shared.height >= neededHeight
                && rect.y >= area.y - Self.edgeTolerance
                && rect.y <= area.maxY - titleBarNeed
        }
    }

    private func nearestMonitor(to rect: Rect) -> Monitor {
        guard rect.isUsable else {
            return monitors[0]
        }
        let cx = rect.x + rect.width / 2
        let cy = rect.y + rect.height / 2
        return monitors.min { lhs, rhs in
            Self.squaredDistance(cx: cx, cy: cy, to: lhs.tilingArea) < Self.squaredDistance(cx: cx, cy: cy, to: rhs.tilingArea)
        } ?? monitors[0]
    }

    private static func overlap(of lhs: Rect, with rhs: Rect) -> (width: Double, height: Double) {
        (min(lhs.maxX, rhs.maxX) - max(lhs.x, rhs.x), min(lhs.maxY, rhs.maxY) - max(lhs.y, rhs.y))
    }

    private static func overlapArea(_ lhs: Rect, _ rhs: Rect) -> Double {
        let shared = overlap(of: lhs, with: rhs)
        guard shared.width > 0, shared.height > 0 else { return 0 }
        return shared.width * shared.height
    }

    /// Uses squared Euclidean distance to avoid `sqrt` when only relative ordering matters.
    private static func squaredDistance(cx: Double, cy: Double, to rect: Rect) -> Double {
        let dx = cx - (rect.x + rect.width / 2)
        let dy = cy - (rect.y + rect.height / 2)
        return dx * dx + dy * dy
    }

    /// Returns an unobstructed outer bottom corner on `screen`, or `nil` when both sides meet
    /// neighboring displays.
    private static func unobstructedCorner(for screen: Rect, others: [Rect]) -> HidingCorner? {
        for edge in [HidingCorner.Edge.right, .left] {
            let candidate = HidingCorner(screen: screen, edge: edge)
            if !others.contains(where: candidate.isBlocked(by:)) {
                return candidate
            }
        }
        return nil
    }

    /// Picks an unobstructed outer bottom corner, preferring the main display so hidden windows
    /// never cross displays or get shrunk to a shorter monitor's height.
    private static func chooseHidingCorner(main: Rect, others: [Rect]) -> HidingCorner {
        if let corner = unobstructedCorner(for: main, others: others) {
            return corner
        }
        // Both sides of the main display meet another display (e.g. a center monitor or a
        // full-width display below it). Fall back to an outer corner of the arrangement, preferring
        // a display at least as tall as the main display so hidden windows keep their height.
        let all = [main] + others
        let rightmost = all.max { ($0.maxX, $0.maxY) < ($1.maxX, $1.maxY) } ?? main
        let leftmost = all.max { (-$0.x, $0.maxY) < (-$1.x, $1.maxY) } ?? main
        if leftmost.height >= main.height, rightmost.height < main.height {
            return HidingCorner(screen: leftmost, edge: .left)
        }
        return HidingCorner(screen: rightmost, edge: .right)
    }
}
