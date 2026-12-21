// AppKit active-always pointer tracking bridge for non-activating World Clock map panels.
//
// SwiftUI `.onHover` ignores pointer motion while SweetMX keeps the active app unfocused, so an
// AppKit `NSTrackingArea` with `.activeAlways` forwards map coordinates directly to the overlay.

import AppKit
import SwiftUI

/// Transparent SwiftUI bridge emitting map-local hover coordinates regardless of app activation state.
struct MapHoverTrackingOverlay: NSViewRepresentable {
    let onHoverLocationChanged: (CGPoint?) -> Void

    func makeNSView(context _: Context) -> HoverTrackingNSView {
        HoverTrackingNSView(onHoverLocationChanged: onHoverLocationChanged)
    }

    func updateNSView(_ nsView: HoverTrackingNSView, context _: Context) {
        nsView.onHoverLocationChanged = onHoverLocationChanged
    }
}

/// Flipped pass-through AppKit view managing the `.activeAlways` tracking area for map hover checks.
final class HoverTrackingNSView: NSView {
    var onHoverLocationChanged: (CGPoint?) -> Void
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool {
        true
    }

    init(onHoverLocationChanged: @escaping (CGPoint?) -> Void) {
        self.onHoverLocationChanged = onHoverLocationChanged
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Passes clicks through so map tap gestures and pill buttons handle pointer presses directly.
    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Keep mouse-moved delivery enabled on non-activating panels even when SweetMX is unfocused.
        window?.acceptsMouseMovedEvents = true
        if window != nil {
            updateTrackingAreas()
        } else if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
    }

    override func layout() {
        super.layout()
        if trackingArea == nil, window != nil {
            updateTrackingAreas()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        forward(event: event)
    }

    override func mouseEntered(with event: NSEvent) {
        forward(event: event)
    }

    override func mouseExited(with _: NSEvent) {
        onHoverLocationChanged(nil)
    }

    private func forward(event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        guard bounds.contains(localPoint) else {
            onHoverLocationChanged(nil)
            return
        }
        onHoverLocationChanged(localPoint)
    }
}
