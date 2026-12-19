// The only file that speaks to the Accessibility API, plus the fail-closed `NSRunningApplication`
// fallback for system-wide focus when macOS omits `AXFocusedApplication` or stalls. Every AX call
// is a message to another process, which can be slow, hung, or gone, so each returns a typed
// failure and none may run on the main actor; the engine in WindowEngine.swift decides what
// failures mean.

import AppKit
import ApplicationServices
import WMCore

/// The window server's number for the window behind an Accessibility element.
///
/// A private call, used by every window manager on macOS: the public API gives no stable name for
/// a window, and titles and positions change. The app declares it here and nowhere else, so a
/// system that drops it breaks one function, which then reports the window as not manageable.
@_silgen_name("_AXUIElementGetWindow")
private func copyWindowNumber(_ element: AXUIElement, _ number: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Why a message to an app got no usable answer. The cases are the decisions the engine makes,
/// not the forty codes of the API.
enum AccessibilityFailure: Error, Equatable {
    /// The app did not answer in time: it is busy, stopped or hung. Try again later.
    case stalled
    /// The window or the app is gone.
    case gone
    /// SweetMX may not control this Mac (any more).
    case denied
    /// The element has no such attribute or refuses the value. It is not a window to manage.
    case unsupported(Int32)

    init(_ error: AXError) {
        switch error {
        case .cannotComplete: self = .stalled
        case .invalidUIElement: self = .gone
        case .apiDisabled: self = .denied
        default: self = .unsupported(error.rawValue)
        }
    }
}

/// One app as the Accessibility API sees it.
struct AccessibleApplication {
    /// Outcome of inspecting an application's focused and main window attributes.
    enum FocusedWindow: Equatable {
        /// A live window with a valid WindowServer `WindowID`.
        case window(WindowID)
        /// A live non-window Accessibility element (such as a popover or sheet without a
        /// `CGWindowID`) that owns focus and must not be masked behind a fallback window.
        case unmanagedElement
        /// Neither `kAXFocusedWindowAttribute` nor `kAXMainWindowAttribute` reported an element.
        case none
    }

    /// How long one message may wait for an answer. A window takes well under 10 ms to move on
    /// the reference Mac, the slowest app measured took 35 ms, so a quarter of a second means the
    /// app is not answering, and a stopped app costs the engine no more than this per message.
    static let messageTimeout: Float = 0.25
    /// Attributes inspected in priority order when resolving an app's active window.
    private static let focusWindowAttributes = [kAXFocusedWindowAttribute, kAXMainWindowAttribute]
    /// System-wide Accessibility attributes probed in priority order to identify the focused process.
    private static let systemFocusAttributes = [kAXFocusedApplicationAttribute, kAXFocusedUIElementAttribute]
    /// Accessibility roles indicating an active menu overlay whose keyboard focus must not be
    /// disturbed by background window-close recovery.
    private static let menuRoles: Set<String> = [
        kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXMenuBarItemRole,
    ]

    let processID: pid_t
    let element: AXUIElement

    init(processID: pid_t) {
        self.processID = processID
        element = AXUIElementCreateApplication(processID)
        // For messages to the app element only; a window element has its own limit.
        AXUIElementSetMessagingTimeout(element, Self.messageTimeout)
    }

    /// True while the user has hidden the app; its windows are then not on the screen.
    func isHidden() throws(AccessibilityFailure) -> Bool {
        try Accessibility.value(element, kAXHiddenAttribute) ?? false
    }

    /// Brings the application to the front via Accessibility when cooperative AppKit activation
    /// declines to switch focus from an accessory background process.
    func activate() throws(AccessibilityFailure) {
        let error = AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        guard error == .success else { throw AccessibilityFailure(error) }
    }

    /// Every window of the app on the current desktop, front to back. A window that has no window
    /// server number is left out: nothing can name it.
    func windows() throws(AccessibilityFailure) -> [AccessibleWindow] {
        let elements: [AXUIElement] = try Accessibility.value(element, kAXWindowsAttribute) ?? []
        return elements.compactMap(AccessibleWindow.init(element:))
    }

    /// The window that has the keyboard inside this app, falling back to its main window when
    /// macOS has not yet reported a focused window element (or returned a non-window element with
    /// no window server number) immediately after activation.
    func focusedWindow() throws(AccessibilityFailure) -> WindowID? {
        for attribute in Self.focusWindowAttributes {
            if let candidate = try optionalElement(attribute),
               let id = AccessibleWindow(element: candidate)?.id
            {
                return id
            }
        }
        return nil
    }

    /// Reads the focused (or main) window without masking a live non-window Accessibility element
    /// (such as a popover or sheet without a `CGWindowID`) behind `kAXMainWindowAttribute`.
    func focusedWindowState() throws(AccessibilityFailure) -> FocusedWindow {
        for attribute in Self.focusWindowAttributes {
            if let candidate = try optionalElement(attribute) {
                return AccessibleWindow(element: candidate).map { .window($0.id) } ?? .unmanagedElement
            }
        }
        return .none
    }

    /// Reads an optional Accessibility element attribute, treating `.unsupported` as absent while
    /// propagating stalls, permission denials, and gone elements.
    private func optionalElement(_ attribute: String) throws(AccessibilityFailure) -> AXUIElement? {
        do {
            return try Accessibility.element(element, attribute)
        } catch .unsupported {
            return nil
        }
    }

    /// Owning process ID of `element`, or nil when Accessibility cannot resolve a valid PID.
    private static func processID(of element: AXUIElement) -> pid_t? {
        var ownerPID: pid_t = 0
        return AXUIElementGetPid(element, &ownerPID) == .success && ownerPID > 0 ? ownerPID : nil
    }

    /// The process that currently owns keyboard focus, asked off the main actor.
    ///
    /// Probes `kAXFocusedApplicationAttribute` first, then `kAXFocusedUIElementAttribute` so
    /// non-activating overlays remain authoritative. When macOS returns no focused element (such as
    /// Chromium/Electron apps whose lazy accessibility tree is inactive) or stalls, falls back to
    /// thread-safe `NSRunningApplication.isActive` checks over `candidates` after confirming
    /// Accessibility trust so permission revocation always fails closed.
    static func focusedProcess(among candidates: [pid_t]) -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messageTimeout)
        for attribute in Self.systemFocusAttributes {
            do {
                if let focused = try Accessibility.element(system, attribute),
                   let pid = processID(of: focused)
                {
                    return pid
                }
            } catch .denied {
                return nil
            } catch .stalled {
                break
            } catch {
                continue
            }
        }
        guard AXIsProcessTrusted() else { return nil }
        return candidates.first { pid in
            pid > 0 && NSRunningApplication(processIdentifier: pid)?.isActive == true
        }
    }

    /// True when macOS reports a live keyboard-focused UI element belonging to another process
    /// (such as Quick Scratchpad, Launcher, or Spotlight) or an open menu overlay, so background
    /// close recovery never steals active keyboard input.
    static func hasExternalOrMenuFocus(outside processID: pid_t) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messageTimeout)
        guard let focusedElement = try? Accessibility.element(system, kAXFocusedUIElementAttribute) else {
            return false
        }
        if let ownerPID = Self.processID(of: focusedElement), ownerPID != processID {
            return true
        }
        AXUIElementSetMessagingTimeout(focusedElement, messageTimeout)
        guard let role: String = try? Accessibility.value(focusedElement, kAXRoleAttribute) else {
            return false
        }
        return Self.menuRoles.contains(role)
    }
}

/// How tiling treats one real Accessibility window after inspecting its attributes once.
enum WindowClassification: Equatable, Sendable {
    /// A standard resizable window on the active desktop Space that tiling manages.
    case tileable
    /// A standard window currently held by macOS in a native full-screen Space.
    case fullScreen
    /// A window minimized to the Dock (`AXMinimized == true`), which departs the screen like a
    /// closed window and can cause AppKit to auto-promote a hidden sibling.
    case minimized
    /// A dialog, sheet, panel, modal, or fixed-size window that remains unmanaged on screen.
    case floating
}

/// Outcome of probing a retained Accessibility handle absent from `kAXWindowsAttribute` while
/// `WindowServer` still reports its `CGWindowID` as live.
enum RetainedWindowState {
    /// The window closed or ordered out (`kAXErrorInvalidUIElement`).
    case gone
    /// The window is still alive outside the active desktop Space (for example on another Space).
    case alive
    /// The window is alive inside a macOS native full-screen Space (`AXFullScreen == true`).
    case fullScreen
}

/// One real window.
struct AccessibleWindow {
    /// Sizes and positions are whole points; a difference below this is rounding, not a refusal.
    static let frameTolerance = 1.0

    let id: WindowID
    let element: AXUIElement

    init?(element: AXUIElement) {
        var number: CGWindowID = 0
        // Reject `kCGNullWindowID` (0): without a real WindowServer number nothing can track the window.
        guard copyWindowNumber(element, &number) == .success, number != 0 else { return nil }
        id = WindowID(number)
        self.element = element
        // A limit set on one element holds for that element only, so each window gets its own.
        AXUIElementSetMessagingTimeout(element, AccessibleApplication.messageTimeout)
    }

    /// True when both wrappers refer to the same live Accessibility window object (`CFEqual`).
    ///
    /// Windows retained across close (`isReleasedWhenClosed = false` / `orderOut`) reuse their
    /// `CGWindowID` when reopened while allocating a fresh `AXUIElement`, leaving the older handle
    /// permanently invalid (`kAXErrorInvalidUIElement`).
    func hasSameElement(as other: Self) -> Bool {
        CFEqual(element, other.element)
    }

    /// Probes a retained handle absent from `kAXWindowsAttribute` so reconciliation handles closed
    /// retained windows as a normal `.gone` result through `attempt(on:)` without scheduling
    /// `.gone` failure retries, while stalls and permission denials still throw.
    func probeRetained() throws(AccessibilityFailure) -> RetainedWindowState {
        do {
            if let fullScreen: Bool = try Accessibility.value(element, Accessibility.fullScreenAttribute) {
                return fullScreen ? .fullScreen : .alive
            }
            // Toolkits without `AXFullScreen` report nil above; querying a universal attribute
            // still validates the element and surfaces `kAXErrorInvalidUIElement` once closed.
            let _: String? = try Accessibility.value(element, kAXRoleAttribute)
            return .alive
        } catch .gone {
            return .gone
        }
    }

    /// Classifies this window in a single Accessibility attribute pass so `AXFullScreen` is never
    /// queried twice across `Listing` or `settle`.
    func classify() throws(AccessibilityFailure) -> WindowClassification {
        let role: String? = try Accessibility.value(element, kAXRoleAttribute)
        guard role == kAXWindowRole else { return .floating }
        // Check `AXMinimized` before `AXSubrole`: AppKit changes a minimized standard window's
        // subrole to `AXDialog`, so checking subrole first would misclassify it as floating.
        if try Accessibility.value(element, kAXMinimizedAttribute) ?? false {
            return .minimized
        }
        let subrole: String? = try Accessibility.value(element, kAXSubroleAttribute)
        guard subrole == kAXStandardWindowSubrole else { return .floating }
        if try Accessibility.value(element, Accessibility.fullScreenAttribute) ?? false {
            return .fullScreen
        }
        if try Accessibility.value(element, kAXModalAttribute) ?? false {
            return .floating
        }
        var resizable: DarwinBoolean = false
        let error = AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &resizable)
        guard error == .success else { throw AccessibilityFailure(error) }
        return resizable.boolValue ? .tileable : .floating
    }

    /// Reads the window's current size, throwing `.unsupported` if `kAXSizeAttribute` is absent.
    func size() throws(AccessibilityFailure) -> Size {
        guard let size: CGSize = try Accessibility.structure(element, kAXSizeAttribute, .cgSize) else {
            throw .unsupported(AXError.attributeUnsupported.rawValue)
        }
        return Size(width: size.width, height: size.height)
    }

    /// Reads the window's position and size in Accessibility coordinates, throwing `.unsupported`
    /// if either attribute is absent.
    func frame() throws(AccessibilityFailure) -> Rect {
        guard let origin: CGPoint = try Accessibility.structure(element, kAXPositionAttribute, .cgPoint) else {
            throw .unsupported(AXError.attributeUnsupported.rawValue)
        }
        let extent = try size()
        return Rect(x: origin.x, y: origin.y, width: extent.width, height: extent.height)
    }

    /// Gives the window a frame and returns the frame it took.
    ///
    /// When `knownSize` already matches `frame.size` (such as un-hiding a window back to its
    /// previous tiled size), moving first avoids unnecessary resize IPC and backing-store churn;
    /// reading the real frame back catches any app that resized itself while away and falls back to
    /// resizing (re-positioning once if that resize shifted the origin). Otherwise size, position,
    /// and a second size only when the first did not land (for cross-display moves where the
    /// previous display clamped the first size), followed by one position correction if the second
    /// resize pushed the origin out of its slot. The answer is always read back because an app may
    /// keep a larger size than it was given.
    func setFrame(_ frame: Rect, knownSize: Size? = nil) throws(AccessibilityFailure) -> Rect {
        let origin = frame.origin
        let size = frame.size
        if let knownSize, Self.matchesSize(knownSize, size) {
            try move(to: origin)
            let actual = try self.frame()
            if Self.matchesOrigin(actual, origin) {
                if Self.matchesSize(actual.size, size) {
                    return actual
                }
                return try resizeAndKeepOrigin(to: size, origin: origin)
            }
        }
        try resize(to: size)
        try move(to: origin)
        let actual = try self.frame()
        if Self.matchesSize(actual.size, size) {
            return actual
        }
        return try resizeAndKeepOrigin(to: size, origin: origin)
    }

    private func resizeAndKeepOrigin(to size: Size, origin: Point) throws(AccessibilityFailure) -> Rect {
        try resize(to: size)
        var actual = try frame()
        if !Self.matchesOrigin(actual, origin) {
            try move(to: origin)
            actual = try frame()
        }
        return actual
    }

    /// True when `actual`'s origin lands within `frameTolerance` points of `target`, absorbing whole-point rounding.
    static func matchesOrigin(_ actual: Rect, _ target: Point) -> Bool {
        abs(actual.x - target.x) <= frameTolerance && abs(actual.y - target.y) <= frameTolerance
    }

    private static func matchesSize(_ actual: Size, _ target: Size) -> Bool {
        abs(actual.width - target.width) <= frameTolerance && abs(actual.height - target.height) <= frameTolerance
    }

    /// Moves the window without resizing so corner-hiding and reveal passes preserve its preferred size.
    func move(to point: Point) throws(AccessibilityFailure) {
        try Accessibility.set(element, kAXPositionAttribute, CGPoint(x: point.x, y: point.y), .cgPoint)
    }

    private func resize(to size: Size) throws(AccessibilityFailure) {
        try Accessibility.set(element, kAXSizeAttribute, CGSize(width: size.width, height: size.height), .cgSize)
    }

    /// Brings the window to the front of its app and gives it the keyboard inside the app. The
    /// caller brings the app itself forward.
    func raise() throws(AccessibilityFailure) {
        let error = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        guard error == .success else { throw AccessibilityFailure(error) }
        let main = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        guard main != .success else { return }
        let failure = AccessibilityFailure(main)
        // Some non-native toolkits refuse setting AXMain even after AXRaise succeeds; still allow
        // the caller to activate the app while propagating stalls, denials, and closed windows.
        if case .unsupported = failure {
            return
        }
        throw failure
    }
}

/// A place on the screen in the coordinates of the Accessibility API: origin at the top left of
/// the main display, `y` growing downward.
struct Point: Equatable, Sendable {
    let x: Double
    let y: Double
}

extension Rect {
    /// Top-left corner formatted as an Accessibility `Point`.
    var origin: Point {
        Point(x: x, y: y)
    }

    /// Width and height formatted as a `WMCore.Size` for Accessibility resizing.
    var size: Size {
        Size(width: width, height: height)
    }
}

/// Typed reads and writes of attributes, so no caller casts an untyped answer by hand.
enum Accessibility {
    /// Not in the public headers, but every app that can go full screen reports it.
    static let fullScreenAttribute = "AXFullScreen"

    /// Sets the time limit for every element that has none of its own, in this process. The
    /// default is several seconds, and one element reached without a limit would let a hung
    /// app hold the engine that long.
    static func limitMessageTime() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), AccessibleApplication.messageTimeout)
    }

    /// Nil when the element has no such attribute or holds another type: an app reports what it
    /// likes, so a wrong type is "no answer" and never a trap.
    static func value<Value>(_ element: AXUIElement, _ attribute: String) throws(AccessibilityFailure) -> Value? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        switch error {
        case .success: return value as? Value
        case .noValue, .attributeUnsupported: return nil
        default: throw AccessibilityFailure(error)
        }
    }

    /// Reads a CoreFoundation `AXUIElement` attribute with an explicit `CFGetTypeID` guard so
    /// unexpected attribute types return nil instead of trapping on `unsafeDowncast`.
    static func element(_ parent: AXUIElement, _ attribute: String) throws(AccessibilityFailure) -> AXUIElement? {
        guard let wrapped: AnyObject = try value(parent, attribute),
              CFGetTypeID(wrapped) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeDowncast(wrapped, to: AXUIElement.self)
    }

    /// Reads a point or a size, which the API wraps in a value of its own.
    static func structure<Value>(_ element: AXUIElement, _ attribute: String, _ type: AXValueType) throws(AccessibilityFailure) -> Value? {
        guard let wrapped: AnyObject = try value(element, attribute), CFGetTypeID(wrapped) == AXValueGetTypeID() else { return nil }
        // The type check above is what makes this cast safe; `as?` cannot test a CoreFoundation type.
        let boxed = unsafeDowncast(wrapped, to: AXValue.self)
        guard AXValueGetType(boxed) == type else { return nil }
        return withUnsafeTemporaryAllocation(of: Value.self, capacity: 1) { buffer in
            guard let address = buffer.baseAddress, AXValueGetValue(boxed, type, address) else { return nil }
            return address.pointee
        }
    }

    /// Boxes a `CGPoint`/`CGSize` into an `AXValue` and writes it to `attribute`, throwing a typed failure.
    static func set(_ element: AXUIElement, _ attribute: String, _ value: some Any, _ type: AXValueType) throws(AccessibilityFailure) {
        guard let boxed = withUnsafePointer(to: value, { AXValueCreate(type, $0) }) else { throw .unsupported(AXError.illegalArgument.rawValue) }
        let error = AXUIElementSetAttributeValue(element, attribute as CFString, boxed)
        guard error == .success else { throw AccessibilityFailure(error) }
    }
}
