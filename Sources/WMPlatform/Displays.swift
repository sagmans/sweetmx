import AppKit
import WMCore

/// Where windows may go, in the coordinates of the Accessibility API: origin at the top left of
/// the main display, `y` growing downward. AppKit measures from the bottom left, so this is the
/// one place that turns one into the other.
public struct Display: Equatable, Sendable {
    /// The main display without the menu bar and the Dock. Tiled windows fill it.
    public let tilingArea: Rect
    /// Where a hidden window goes. macOS has no call that hides one window of an app, so the
    /// window moves until only its corner is left on a display, at a corner where no other
    /// display continues.
    public let hidingPoint: Point

    /// How much of a hidden window stays on the display, in points. macOS moves a window back
    /// when no part of it is on any display.
    static let hiddenInset = 1.0

    public init(tilingArea: Rect, hidingPoint: Point) {
        self.tilingArea = tilingArea
        self.hidingPoint = hidingPoint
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
        // The display that reaches furthest right, and among those furthest down, has no display
        // to the right of or below its bottom right corner.
        let corner = screens.map(\.frame).max { ($0.maxX, -$0.minY) < ($1.maxX, -$1.minY) } ?? main.frame
        return Display(tilingArea: area, hidingPoint: Point(x: corner.maxX - hiddenInset, y: top - corner.minY - hiddenInset))
    }
}
