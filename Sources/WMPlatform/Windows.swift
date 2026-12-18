// How the engine learns that windows changed, and the three questions it asks outside the
// Accessibility API: does the window server still hold a window, is the user dragging, and is the
// screen locked.

import ApplicationServices
import WMCore

/// What an app reported, reduced to what the engine does about it.
enum WindowChange: Equatable, Sendable {
    /// A window opened, closed, was minimized, or the app was hidden/shown: reconcile its windows.
    case windows
    /// The app activated or changed which window holds keyboard or main focus; reconcile and follow focus.
    case focus
    /// A window moved or changed size, by the user or by the app.
    case geometry
}

/// Listens to one app. The system delivers notifications through a run loop, so the source sits
/// on the main run loop, and the handler does nothing there but pass the news to the engine's
/// queue: the main actor never waits for a window.
final class ApplicationObserver {
    /// Invoked on the main run loop; callers must only forward the event off-main without blocking.
    typealias Handler = @Sendable (pid_t, WindowChange) -> Void

    /// Reported for every window of the app when they are asked of the app element.
    /// Includes `kAXApplicationActivatedNotification` because reactivating an app whose active
    /// window did not change (e.g. opening a link in an existing browser window) never emits
    /// `AXFocusedWindowChanged` or `AXMainWindowChanged`.
    private static let applicationNotifications = [
        kAXWindowCreatedNotification, kAXApplicationActivatedNotification,
        kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
        kAXApplicationHiddenNotification, kAXApplicationShownNotification,
        kAXWindowMovedNotification, kAXWindowResizedNotification,
    ]
    /// Notification subset requiring immediate focus tracking, kept as a `Set` for O(1) callback lookup.
    private static let focusNotifications: Set = [
        kAXApplicationActivatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
    ]
    /// Notification subset signaling user or app geometry changes, kept as a `Set` for O(1) callback lookup.
    private static let geometryNotifications: Set = [kAXWindowMovedNotification, kAXWindowResizedNotification]
    /// A closed window reports only to a listener on the window itself.
    private static let windowNotifications = [kAXUIElementDestroyedNotification]

    /// What the C callback gets back from the system: enough to name the app and reach the engine.
    private final class Context: Sendable {
        let processID: pid_t
        let handler: Handler

        init(processID: pid_t, handler: @escaping Handler) {
            self.processID = processID
            self.handler = handler
        }
    }

    private let observer: AXObserver
    private let context: Context
    private var watched: [WindowID: AccessibleWindow] = [:]

    /// Fails with `stalled` while the app does not answer; the engine tries again later.
    init(application: AccessibleApplication, handler: @escaping Handler) throws(AccessibilityFailure) {
        var created: AXObserver?
        let error = AXObserverCreate(application.processID, { _, _, notification, context in
            guard let context else { return }
            // Unretained access stays valid because `invalidate()` removes the source before
            // releasing `context` asynchronously on the main queue.
            let target = Unmanaged<Context>.fromOpaque(context).takeUnretainedValue()
            let name = notification as String
            let change: WindowChange = if ApplicationObserver.geometryNotifications.contains(name) {
                .geometry
            } else if ApplicationObserver.focusNotifications.contains(name) {
                .focus
            } else {
                .windows
            }
            target.handler(target.processID, change)
        }, &created)
        guard error == .success, let created else { throw AccessibilityFailure(error) }
        observer = created
        context = Context(processID: application.processID, handler: handler)
        for notification in Self.applicationNotifications {
            try add(notification, to: application.element)
        }
        // Common modes, so news still arrives while a menu or a drag runs the main loop.
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    /// True while destroy notifications are already registered on `window`'s current `AXUIElement`.
    func isWatching(_ window: AccessibleWindow) -> Bool {
        watched[window.id]?.hasSameElement(as: window) == true
    }

    /// Asks for the news that only a window itself reports, re-registering automatically when a
    /// reopened retained window arrives under the same `WindowID` with a new `AXUIElement`.
    func watch(_ window: AccessibleWindow) throws(AccessibilityFailure) {
        guard !isWatching(window) else { return }
        for notification in Self.windowNotifications {
            try add(notification, to: window.element)
        }
        watched[window.id] = window
    }

    /// Drops cached destroy-notification tracking so a reused or reopened window ID re-registers.
    func forget(_ window: WindowID) {
        watched.removeValue(forKey: window)
    }

    /// Stops the news. A callback may be running on the main thread at this moment, so the
    /// context it reads is let go there, after it.
    func invalidate() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        let context = context
        DispatchQueue.main.async { withExtendedLifetime(context) {} }
    }

    private func add(_ notification: String, to element: AXUIElement) throws(AccessibilityFailure) {
        let error = AXObserverAddNotification(observer, element, notification as CFString, Unmanaged.passUnretained(context).toOpaque())
        switch error {
        // An element that cannot send a notification never will; the reconcile after each of the
        // others still finds what changed.
        case .success, .notificationAlreadyRegistered, .notificationUnsupported: return
        default: throw AccessibilityFailure(error)
        }
    }
}

/// Questions for the window server, which answers at once and needs no permission.
@usableFromInline
enum WindowServer {
    /// Normal windows (0) through floating/modal panels (3–8), excluding desktop layers (< 0) and
    /// menu bar / status / tooltip overlays (>= 25), so a floating dialog above a tiled window is
    /// returned first and fails the managed-window check instead of being bypassed.
    private static let frontmostWindowLayers = 0 ... 20
    /// Minimum width and height in points to ignore 1×1 toolkit tracking/sentinel windows.
    private static let minimumFrontmostExtent = 50.0
    /// Private CoreGraphics session key set while the macOS lock screen is active.
    private static let screenLockedKey = "CGSSessionScreenIsLocked"

    /// True while the macOS lock screen is active or this console session is inactive (Fast User
    /// Switching), so tiling pauses Accessibility churn instead of misclassifying locked windows.
    @usableFromInline
    static var isScreenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if (session[screenLockedKey] as? NSNumber)?.boolValue == true {
            return true
        }
        if let onConsole = session[kCGSessionOnConsoleKey as String] as? NSNumber, !onConsole.boolValue {
            return true
        }
        return false
    }

    /// Owning process ID of `window` according to the window server, or nil when closed.
    ///
    /// Uses `CGWindowListCreateDescriptionFromArray` instead of `.optionIncludingWindow` because
    /// `.optionIncludingWindow` omits off-screen, other-Space, native full-screen, and locked-screen
    /// windows, which would falsely report live windows as closed during full-screen transitions or
    /// launch crash rescue.
    static func ownerPID(of window: WindowID) -> pid_t? {
        guard window.rawValue != 0 else { return nil }
        // Pass nil callbacks so CoreFoundation treats the pointer-sized `CGWindowID` directly as an element.
        var rawID = UnsafeRawPointer(bitPattern: UInt(window.rawValue))
        guard let ids = CFArrayCreate(kCFAllocatorDefault, &rawID, 1, nil),
              let list = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]],
              let entry = list.first,
              let owner = entry[kCGWindowOwnerPID as String] as? NSNumber
        else { return nil }
        let pid = pid_t(owner.int32Value)
        return pid > 0 ? pid : nil
    }

    /// Frontmost on-screen window ID owned by `processID` in WindowServer z-order, or nil when none.
    ///
    /// Used only as a non-blocking fallback during pre-command focus sync while an app sits in
    /// Accessibility stall backoff: returning the top normal-or-panel window preserves floating
    /// modal isolation without issuing IPC to the stalled process.
    static func frontmostWindow(of processID: pid_t) -> WindowID? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        for entry in list {
            guard let owner = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  pid_t(owner.int32Value) == processID,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  frontmostWindowLayers.contains(layer),
                  // Ignore fully transparent sentinel/backing windows alongside sub-threshold helpers.
                  let alpha = entry[kCGWindowAlpha as String] as? Double,
                  alpha > 0,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= minimumFrontmostExtent,
                  bounds.height >= minimumFrontmostExtent,
                  let rawID = entry[kCGWindowNumber as String] as? NSNumber,
                  rawID.uint32Value != 0
            else { continue }
            return WindowID(rawID.uint32Value)
        }
        return nil
    }

    /// True while the main mouse button is down: the user may be moving a window, and a frame set
    /// now would pull it out of their hand.
    static var isDragging: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
    }
}
