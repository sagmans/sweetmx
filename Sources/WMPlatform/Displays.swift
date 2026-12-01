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
    /// The main display without the menu bar and the Dock. Tiled windows fill it.
    public let tilingArea: Rect
    /// Where hidden windows go. macOS has no call that hides one window of an app, so the window
    /// moves until only a 1 pt edge stays on a display, at a corner where no other display
    /// continues. Staying on the main display avoids cross-display transitions and height clamping
    /// by a shorter secondary display.
    let hidingCorner: HidingCorner

    /// How much of a hidden window stays on the display, in points. macOS moves a window back
    /// when no part of it is on any display.
    static let hiddenInset = 1.0

    /// True when `frame` rests at the hiding corner (within `tolerance`), away from the tiling area.
    public func isHidden(_ frame: Rect, tolerance: Double) -> Bool {
        hidingCorner.holds(frame, tolerance: tolerance)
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
        func axRect(_ rect: CGRect) -> Rect {
            Rect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        let area = axRect(main.visibleFrame)
        guard area.isUsable else { return nil }
        let mainRect = axRect(main.frame)
        let otherRects = screens.dropFirst().map { axRect($0.frame) }
        return Display(tilingArea: area, hidingCorner: chooseHidingCorner(main: mainRect, others: otherRects))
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
