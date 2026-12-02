import AppKit
import WMCore

/// An unobstructed outer bottom corner where hidden windows rest.
///
/// Hiding off the right edge leaves a window's left edge 1 pt on screen regardless of width;
/// hiding off the left edge shifts the origin left by the window's width so its right edge
/// keeps that 1 pt strip on screen without macOS snapping the window back in.
struct HidingCorner: Equatable, Sendable {
    enum Edge: Equatable, Sendable {
        case left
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
        public let id: DisplayID
        public let frame: Rect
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

    /// Where hidden windows go. macOS has no call that hides one window of an app, so the window
    /// moves until only a 1 pt edge stays on a display, at a corner where no other display
    /// continues. Staying on the main display avoids cross-display transitions and height clamping
    /// by a shorter secondary display.
    let hidingCorner: HidingCorner

    /// How much of a hidden window stays on the display, in points. macOS moves a window back
    /// when no part of it is on any display.
    static let hiddenInset = 1.0
    /// Minimum overlap required before a restored window is considered comfortably reachable on a
    /// connected monitor without clamping.
    private static let minimumReachableWidth = 100.0
    private static let minimumReachableHeight = 60.0
    private static let minimumTitleBarHeight = 40.0
    private static let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

    /// True when `frame` rests at the hiding corner (within `tolerance`), away from the tiling area.
    public func isHidden(_ frame: Rect, tolerance: Double) -> Bool {
        hidingCorner.holds(frame, tolerance: tolerance)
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
            let area = axRect(screen.visibleFrame)
            let full = axRect(screen.frame)
            guard area.isUsable, full.isUsable else { continue }
            monitors.append(Monitor(id: screen.id, frame: full, tilingArea: area))
        }
        guard let primary = monitors.first else { return nil }
        let otherRects = monitors.dropFirst().map(\.frame)
        return Display(monitors: monitors, hidingCorner: chooseHidingCorner(main: primary.frame, others: otherRects))
    }

    private func isReachableOnConnectedMonitor(_ rect: Rect) -> Bool {
        let neededWidth = min(rect.width, Self.minimumReachableWidth)
        let neededHeight = min(rect.height, Self.minimumReachableHeight)
        let titleBarNeed = min(rect.height, Self.minimumTitleBarHeight)
        return monitors.contains { monitor in
            let area = monitor.tilingArea
            let overlapW = min(rect.maxX, area.maxX) - max(rect.x, area.x)
            let overlapH = min(rect.maxY, area.maxY) - max(rect.y, area.y)
            return overlapW >= neededWidth
                && overlapH >= neededHeight
                && rect.y >= area.y - 1
                && rect.y <= area.maxY - titleBarNeed
        }
    }

    private func nearestMonitor(to rect: Rect) -> Monitor {
        guard rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return monitors[0]
        }
        let cx = rect.x + rect.width / 2
        let cy = rect.y + rect.height / 2
        return monitors.min { lhs, rhs in
            Self.squaredDistance(cx: cx, cy: cy, to: lhs.tilingArea) < Self.squaredDistance(cx: cx, cy: cy, to: rhs.tilingArea)
        } ?? monitors[0]
    }

    private static func overlapArea(_ lhs: Rect, _ rhs: Rect) -> Double {
        let width = min(lhs.maxX, rhs.maxX) - max(lhs.x, rhs.x)
        let height = min(lhs.maxY, rhs.maxY) - max(lhs.y, rhs.y)
        guard width > 0, height > 0 else { return 0 }
        return width * height
    }

    private static func squaredDistance(cx: Double, cy: Double, to rect: Rect) -> Double {
        let dx = cx - (rect.x + rect.width / 2)
        let dy = cy - (rect.y + rect.height / 2)
        return dx * dx + dy * dy
    }

    /// Picks an unobstructed outer bottom corner, preferring the main display so hidden windows
    /// never cross displays or get shrunk to a shorter monitor's height.
    private static func chooseHidingCorner(main: Rect, others: [Rect]) -> HidingCorner {
        for edge in [HidingCorner.Edge.right, .left] {
            let candidate = HidingCorner(screen: main, edge: edge)
            if !others.contains(where: candidate.isBlocked(by:)) {
                return candidate
            }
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
