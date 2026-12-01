import AppKit
import WMCore

/// Where windows may go, in the coordinates of the Accessibility API: origin at the top left of
/// the main display, `y` growing downward. AppKit measures from the bottom left, so this is the
/// one place that turns one into the other.
public struct Display: Equatable, Sendable {
    /// Which outer edge of a display receives hidden windows.
    ///
    /// Hiding off the right edge leaves a window's left edge 1 pt on screen regardless of width;
    /// hiding off the left edge shifts the origin left by the window's width so its right edge
    /// keeps that 1 pt strip on screen without macOS snapping the window back in.
    public enum HidingEdge: Equatable, Sendable {
        case left
        case right
    }

    /// An unobstructed outer bottom corner where hidden windows rest.
    public struct HidingCorner: Equatable, Sendable {
        public let edge: HidingEdge
        /// The point 1 pt inside the chosen outer corner: for `.right`, the hidden window's
        /// left edge; for `.left`, its right edge.
        public let anchor: Point
        /// The top edge of the display holding this corner, in Accessibility coordinates. Kept so
        /// windows on a display arranged strictly above this one are not mistaken for hidden here.
        public let screenTop: Double

        public init(edge: HidingEdge, anchor: Point, screenTop: Double) {
            self.edge = edge
            self.anchor = anchor
            self.screenTop = screenTop
        }

        /// Where to move a window of `windowWidth` so only a 1 pt strip remains on screen.
        /// Flooring the width avoids rounding a fractional point to zero visibility, which causes
        /// macOS to snap the window back onto the display.
        public func origin(forWindowWidth windowWidth: Double) -> Point {
            switch edge {
            case .right:
                return anchor
            case .left:
                let span = windowWidth.isFinite && windowWidth > 0 ? floor(windowWidth) : 0
                return Point(x: anchor.x - span, y: anchor.y)
            }
        }

        /// True when `frame` is parked at this corner, even when macOS clamps the vertical
        /// position upward to keep the title bar above the bottom of the display.
        public func holds(_ frame: Rect, tolerance: Double) -> Bool {
            guard frame.y >= screenTop - tolerance else { return false }
            switch edge {
            case .right:
                return frame.x >= anchor.x - tolerance
            case .left:
                return frame.maxX <= anchor.x + tolerance
            }
        }
    }

    /// The main display without the menu bar and the Dock. Tiled windows fill it.
    public let tilingArea: Rect
    /// Where hidden windows go. macOS has no call that hides one window of an app, so the window
    /// moves until only a 1 pt edge stays on a display, at a corner where no other display
    /// continues. Staying on the main display avoids cross-display transitions and height clamping
    /// by a shorter secondary display.
    public let hidingCorner: HidingCorner

    /// How much of a hidden window stays on the display, in points. macOS moves a window back
    /// when no part of it is on any display.
    static let hiddenInset = 1.0

    public init(tilingArea: Rect, hidingCorner: HidingCorner) {
        self.tilingArea = tilingArea
        self.hidingCorner = hidingCorner
    }

    /// The displays as they are now. Nil while the Mac has no usable display, for example with
    /// the lid closed and no monitor.
    @MainActor
    public static func current() -> Display? {
        make(screens: NSScreen.screens.map { Screen(frame: $0.frame, visibleFrame: $0.visibleFrame) })
    }

    /// One display as AppKit reports it. A value of its own so the arithmetic below needs no
    /// real display.
    struct Screen {
        let frame: CGRect
        let visibleFrame: CGRect
    }

    /// `screens` is in AppKit's order: the first one is the main display, which holds the origin
    /// of both coordinate systems.
    static func make(screens: [Screen]) -> Display? {
        guard let main = screens.first else { return nil }
        let top = main.frame.maxY
        let visible = main.visibleFrame
        let area = Rect(x: visible.minX, y: top - visible.maxY, width: visible.width, height: visible.height)
        guard area.isUsable else { return nil }
        let rects = screens.map { Rect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
        return Display(tilingArea: area, hidingCorner: chooseHidingCorner(main: rects[0], all: rects))
    }

    /// Picks an unobstructed outer bottom corner, preferring the main display so hidden windows
    /// never cross displays or get shrunk to a shorter monitor's height.
    private static func chooseHidingCorner(main: Rect, all: [Rect]) -> HidingCorner {
        let others = all.dropFirst()
        if !others.contains(where: { $0.maxX > main.maxX - hiddenInset && $0.maxY > main.y }) {
            return corner(of: main, edge: .right)
        }
        if !others.contains(where: { $0.x < main.x + hiddenInset && $0.maxY > main.y }) {
            return corner(of: main, edge: .left)
        }
        // Both sides of the main display meet another display (e.g. a center monitor or a
        // full-width display below it). Fall back to an outer corner of the arrangement, preferring
        // a display at least as tall as the main display so hidden windows keep their height.
        let rightmost = all.max { ($0.maxX, $0.maxY) < ($1.maxX, $1.maxY) } ?? main
        let leftmost = all.max { (-$0.x, $0.maxY) < (-$1.x, $1.maxY) } ?? main
        if leftmost.height >= main.height, rightmost.height < main.height {
            return corner(of: leftmost, edge: .left)
        }
        return corner(of: rightmost, edge: .right)
    }

    private static func corner(of screen: Rect, edge: HidingEdge) -> HidingCorner {
        let anchorX = edge == .right ? screen.maxX - hiddenInset : screen.x + hiddenInset
        return HidingCorner(edge: edge, anchor: Point(x: anchorX, y: screen.maxY - hiddenInset), screenTop: screen.y)
    }
}
