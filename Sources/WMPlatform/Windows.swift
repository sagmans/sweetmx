import ApplicationServices
import Synchronization
import WMCore

// How the engine learns that windows changed, and the two questions it asks outside the
// Accessibility API: does the window server still hold a window, and is the user dragging.

/// What an app reported, reduced to what the engine does about it.
enum WindowChange: Sendable {
    /// A window opened, closed, was minimized, or the focus moved: look at the app's windows again.
    case windows
    /// A window moved or changed size, by the user or by the app.
    case geometry
}

/// Listens to one app. The system delivers notifications through a run loop, so the source sits
/// on the main run loop, and the handler does nothing there but pass the news to the engine's
/// queue: the main actor never waits for a window.
final class ApplicationObserver {
    typealias Handler = @Sendable (pid_t, WindowChange) -> Void

    /// Reported for every window of the app when they are asked of the app element.
    private static let applicationNotifications = [
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
        kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
        kAXApplicationHiddenNotification, kAXApplicationShownNotification,
        kAXWindowMovedNotification, kAXWindowResizedNotification,
    ]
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
    private var watched: Set<WindowID> = []

    /// Fails with `stalled` while the app does not answer; the engine tries again later.
    init(application: AccessibleApplication, handler: @escaping Handler) throws(AccessibilityFailure) {
        var created: AXObserver?
        let error = AXObserverCreate(application.processID, { _, _, notification, context in
            guard let context else { return }
            let target = Unmanaged<Context>.fromOpaque(context).takeUnretainedValue()
            let change: WindowChange = ApplicationObserver.geometryNotifications.contains(notification as String) ? .geometry : .windows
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

    /// Asks for the news that only a window itself reports. Once for each window.
    func watch(_ window: AccessibleWindow) throws(AccessibilityFailure) {
        guard !watched.contains(window.id) else { return }
        for notification in Self.windowNotifications {
            try add(notification, to: window.element)
        }
        watched.insert(window.id)
    }

    func forget(_ window: WindowID) {
        watched.remove(window)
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
enum WindowServer {
    /// False once a window is closed. The Accessibility API cannot tell: it lists only the windows
    /// of the desktop in view, so a window on another desktop is missing from its list too.
    static func holds(_ window: WindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], window.rawValue) as? [Any] else { return false }
        return !list.isEmpty
    }

    /// True while the main mouse button is down: the user may be moving a window, and a frame set
    /// now would pull it out of their hand.
    static var isDragging: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
    }
}

/// Puts hidden windows back when SweetMX dies of a fault. A hidden window sits at a corner of a
/// display with one point showing; if the process that put it there is gone, the user has no way
/// to find it.
///
/// Best effort by nature: a faulting process can promise nothing, so the work has a time limit and
/// never waits for a lock. A clean exit, SIGTERM and the off switch restore windows the normal
/// way; SIGKILL cannot be caught at all.
public enum CrashRescue {
    private struct Entry: @unchecked Sendable {
        let element: AXUIElement
        let origin: CGPoint
    }

    /// The faults that end a Swift process: a failed check, a bad access, `abort`.
    private static let signals = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE]
    /// If putting the windows back hangs, the alarm ends the process anyway.
    private static let timeLimitSeconds: UInt32 = 2
    private static let entries = Mutex<[Entry]>([])

    /// The windows to put back, and where. The engine sends the whole list after each change.
    static func remember(_ windows: [(window: AccessibleWindow, origin: Point)]) {
        let list = windows.map { Entry(element: $0.window.element, origin: CGPoint(x: $0.origin.x, y: $0.origin.y)) }
        entries.withLock { $0 = list }
    }

    public static func install() {
        for signal in signals {
            Darwin.signal(signal) { signal in
                // The default first: the fault happens again when this returns and then ends the
                // process with a normal crash report, and a fault in here cannot loop.
                Darwin.signal(signal, SIG_DFL)
                alarm(CrashRescue.timeLimitSeconds)
                CrashRescue.returnWindows()
            }
        }
    }

    public static func uninstall() {
        for signal in signals {
            Darwin.signal(signal, SIG_DFL)
        }
        entries.withLock { $0 = [] }
    }

    private static func returnWindows() {
        entries.withLockIfAvailable { entries in
            for entry in entries {
                var origin = entry.origin
                guard let value = AXValueCreate(.cgPoint, &origin) else { continue }
                AXUIElementSetAttributeValue(entry.element, kAXPositionAttribute as CFString, value)
            }
        }
    }
}
