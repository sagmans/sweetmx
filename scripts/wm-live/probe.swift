// The live checks' own eyes and hands. It reads window frames from the window server, which is a
// second source beside what SweetMX reports, so a check never compares SweetMX with itself. It
// also closes one window the way a user does, with the window's close button.
//
// Usage: probe locked                 exit 0 when the screen is unlocked
//        probe frames <pid>...        the on-screen windows of the processes, as JSON
//        probe close <pid> <window>   press the close button of one window
//        probe minimize <pid> <window> press the minimize button of one window
//        probe move <pid> <window> <x> <y>  move one window via Accessibility (simulates drag)
//        probe key <keycode> <mods>   post synthetic key press and print CLOCK_UPTIME_RAW ns
//        probe type <text>            post synthetic unbound ASCII text keystrokes
//        probe activate <pid>         bring the process to the front via Accessibility
//        probe raise <pid> <window>   raise one window and activate its process
//        probe focused                print "<pid> <window>" for the system-wide focused window
//        probe ax-text <pid> [window] print the first AXTextArea value of the process or window
//        probe has-panel <pid>        exit 0 when the process shows a panel >= 200x100 pt
// Exit: 0 on success; 1 on failed query/action or locked screen; 64 (EX_USAGE) on bad arguments.

import AppKit
import ApplicationServices
import Foundation

private enum Exit {
    static let usage: Int32 = 64
    static let failed: Int32 = 1
}

/// The session dictionary's key for a locked screen. Not in the public headers.
private let lockedKey = "CGSSessionScreenIsLocked"
/// Normal windows are on layer 0; menus, the Dock and overlays are on other layers.
private let normalLayer = 0
/// Minimum footprint distinguishing the SweetMX launcher panel from tiny helper windows.
private let panelMinimumWidth = 200.0
private let panelMinimumHeight = 100.0
/// Pace synthetic Unicode events so target text views do not reorder or drop characters.
private let keystrokePauseMicros: useconds_t = 3000
/// Wait after priming the HID tap with a no-op `.null` event so WindowServer finishes its
/// one-time per-process connection and TCC check before the measured keystroke timestamp starts.
private let postKeyPrimeMicros: useconds_t = 25000
/// Keep the posting process alive briefly after `CGEvent.post` so WindowServer finishes
/// verifying the sender's audit token and delivers the hotkey before process exit tears down
/// the Mach connection.
private let postKeyFlushMicros: useconds_t = 20000
/// Bounds recursive AX tree walks so malformed or cyclic UI hierarchies cannot hang `ax-text`.
private let maxAccessibilityDepth = 12
/// Messaging timeout for system-wide AX focus lookups matching `AccessibleApplication.messageTimeout`.
private let systemFocusTimeout: Float = 0.25
/// System-wide Accessibility attributes probed in priority order so lazy-tree apps fall through cleanly.
private let systemFocusAttributes = [kAXFocusedApplicationAttribute, kAXFocusedUIElementAttribute]

/// The private call that names the window behind an Accessibility element; see
/// `Sources/WMPlatform/Accessibility.swift`.
@_silgen_name("_AXUIElementGetWindow")
private func copyWindowNumber(_ element: AXUIElement, _ number: UnsafeMutablePointer<CGWindowID>) -> AXError

private func fail(_ message: String, _ status: Int32 = Exit.failed) -> Never {
    FileHandle.standardError.write(Data("probe: \(message)\n".utf8))
    exit(status)
}

private func isLocked() -> Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
    return (session[lockedKey] as? Int ?? 0) != 0
}

/// One row for each normal window of `processes` that is on the screen, in the coordinates the
/// Accessibility API uses: origin at the top left of the main display. Sorted by window, not
/// front to back as the window server lists them, so two readings compare as text.
private func frames(of processes: Set<Int>) -> [[String: Any]] {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let rows: [[String: Any]] = windows.compactMap { window in
        guard let process = window[kCGWindowOwnerPID as String] as? Int, processes.contains(process),
              window[kCGWindowLayer as String] as? Int == normalLayer,
              let number = window[kCGWindowNumber as String] as? Int,
              let bounds = window[kCGWindowBounds as String] as? [String: Double]
        else { return nil }
        return ["id": number, "pid": process, "x": bounds["X"] ?? 0, "y": bounds["Y"] ?? 0, "width": bounds["Width"] ?? 0, "height": bounds["Height"] ?? 0]
    }
    return rows.sorted { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) }
}

private func copyElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let value,
          CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    // The type check above is what makes this cast safe.
    return unsafeDowncast(value, to: AXUIElement.self)
}

/// Fails closed when the expected window or button is missing rather than acting on a sibling.
private func pressWindowButton(_ attribute: String, label: String, window: CGWindowID, of process: pid_t) {
    guard let element = windowElement(id: window, of: process) else {
        fail("cannot find accessible window \(window) of process \(process); is the screen locked, or the terminal not allowed?")
    }
    guard let button = copyElement(element, attribute: attribute) else {
        fail("window \(window) has no \(label) button")
    }
    let error = AXUIElementPerformAction(button, kAXPressAction as CFString)
    guard error == .success else { fail("the \(label) button of window \(window) refused: \(error.rawValue)") }
}

/// Moves a window via Accessibility so live checks exercise the same reposition events as a drag.
private func move(window: CGWindowID, of process: pid_t, toX x: Double, y: Double) {
    guard let element = windowElement(id: window, of: process) else {
        fail("cannot find accessible window \(window) of process \(process)")
    }
    var point = CGPoint(x: x, y: y)
    guard let value = AXValueCreate(.cgPoint, &point) else {
        fail("cannot build AX point value")
    }
    let error = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    guard error == .success else { fail("moving window \(window) failed: \(error.rawValue)") }
}

private func parseFlags(_ raw: String) -> CGEventFlags? {
    if raw == "none" {
        return []
    }
    var flags: CGEventFlags = []
    for part in raw.split(separator: ",") {
        switch part {
        case "ctrl": flags.insert(.maskControl)
        case "opt": flags.insert(.maskAlternate)
        case "cmd": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        default: return nil
        }
    }
    return flags
}

private func postKey(code: CGKeyCode, flags: CGEventFlags) -> UInt64 {
    // Private event state avoids inheriting physical Caps Lock or held modifiers while preserving
    // intrinsic key-class flags (such as `.maskSecondaryFn` and `.maskNumericPad` on arrow and
    // function keys) that WindowServer requires when matching Carbon hotkeys.
    guard let source = CGEventSource(stateID: .privateState),
          let prime = CGEvent(source: source),
          let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
    else { fail("cannot create synthetic keyboard event") }
    down.flags.formUnion(flags)
    up.flags.formUnion(flags)
    // Establish the per-process HID tap connection with a side-effect-free `.null` event before
    // capturing the keystroke timestamp so cold-process setup is not counted as hotkey latency.
    prime.post(tap: .cghidEventTap)
    usleep(postKeyPrimeMicros)
    let timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    usleep(postKeyFlushMicros)
    return timestamp
}

private func typeText(_ text: String) {
    // Private event state + empty flags keep physical Caps Lock or held modifiers from altering text.
    guard let source = CGEventSource(stateID: .privateState) else {
        fail("cannot create event source for typing")
    }
    for unit in text.utf16 {
        var character = unit
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { fail("cannot create synthetic character event") }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
        up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        usleep(keystrokePauseMicros)
    }
}

private func activate(process: pid_t) {
    let application = AXUIElementCreateApplication(process)
    let error = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    guard error == .success else { fail("cannot activate process \(process): \(error.rawValue)") }
}

/// Raises `window` as main and activates its owning process, simulating clicking a specific window.
private func raiseWindow(_ window: CGWindowID, of process: pid_t) {
    guard let element = windowElement(id: window, of: process) else {
        fail("cannot find accessible window \(window) of process \(process)")
    }
    let raiseError = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    guard raiseError == .success else { fail("raising window \(window) failed: \(raiseError.rawValue)") }
    let mainError = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
    if mainError != .success, mainError != .attributeUnsupported, mainError != .actionUnsupported {
        fail("marking window \(window) main failed: \(mainError.rawValue)")
    }
    activate(process: process)
}

/// Mirrors `AccessibleApplication.focusedProcess(among:)` so live focus assertions handle apps whose
/// `AXFocusedUIElement` is `nil` while still failing closed when Accessibility permission is off.
private func resolveFocusedPID() -> pid_t? {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, systemFocusTimeout)
    probe: for attribute in systemFocusAttributes {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(system, attribute as CFString, &value)
        switch error {
        case .success:
            guard let wrapped = value, CFGetTypeID(wrapped) == AXUIElementGetTypeID() else { continue }
            var pid: pid_t = 0
            let element = unsafeDowncast(wrapped, to: AXUIElement.self)
            if AXUIElementGetPid(element, &pid) == .success, pid > 0 {
                return pid
            }
        case .apiDisabled:
            return nil
        case .cannotComplete:
            break probe
        default:
            continue
        }
    }
    guard AXIsProcessTrusted(), let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier, frontPID > 0 else {
        return nil
    }
    return frontPID
}

/// Reports the system-wide frontmost process ID and its focused (or main) window ID so live checks
/// can verify macOS keyboard focus moved onto a visible replacement rather than a hidden sibling.
private func focusedSummary() -> String {
    // System-wide `kAXFocusedApplicationAttribute` returns `kAXErrorCannotComplete` (-25204) until
    // the process initializes a WindowServer connection via `NSApplication.shared`.
    MainActor.assumeIsolated { _ = NSApplication.shared }
    guard let pid = resolveFocusedPID() else { return "0 0" }
    let app = AXUIElementCreateApplication(pid)
    for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
        if let window = copyElement(app, attribute: attribute) {
            var number: CGWindowID = 0
            if copyWindowNumber(window, &number) == .success, number != 0 {
                return "\(pid) \(number)"
            }
        }
    }
    return "\(pid) 0"
}

private func windowElement(id target: CGWindowID, of process: pid_t) -> AXUIElement? {
    var value: CFTypeRef?
    let application = AXUIElementCreateApplication(process)
    guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
          let windows = value as? [AXUIElement]
    else { return nil }
    for element in windows {
        var number: CGWindowID = 0
        if copyWindowNumber(element, &number) == .success, number == target {
            return element
        }
    }
    return nil
}

private func findTextArea(in element: AXUIElement, depth: Int) -> String? {
    guard depth <= maxAccessibilityDepth else { return nil }
    var roleRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
       roleRef as? String == kAXTextAreaRole
    {
        var valueRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
           let text = valueRef as? String
        {
            return text
        }
    }
    var childrenRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement]
    else { return nil }
    for child in children {
        if let found = findTextArea(in: child, depth: depth + 1) {
            return found
        }
    }
    return nil
}

/// Filters out tiny status-item helpers and hidden zero-alpha windows when checking launcher visibility.
private func hasPanel(process: Int) -> Bool {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.contains { window in
        guard window[kCGWindowOwnerPID as String] as? Int == process,
              let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0,
              let bounds = window[kCGWindowBounds as String] as? [String: Double]
        else { return false }
        return (bounds["Width"] ?? 0) >= panelMinimumWidth && (bounds["Height"] ?? 0) >= panelMinimumHeight
    }
}

private let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "locked" where arguments.count == 1:
    exit(isLocked() ? Exit.failed : 0)
case "frames" where arguments.count > 1:
    let processes = arguments.dropFirst().compactMap { Int($0) }
    guard processes.count == arguments.count - 1 else { fail("a process ID is a number", Exit.usage) }
    guard let data = try? JSONSerialization.data(withJSONObject: frames(of: Set(processes)), options: [.sortedKeys]) else { fail("cannot write JSON") }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
case "close" where arguments.count == 3:
    guard let process = pid_t(arguments[1]), let window = CGWindowID(arguments[2]) else { fail("a process ID and a window are numbers", Exit.usage) }
    pressWindowButton(kAXCloseButtonAttribute, label: "close", window: window, of: process)
case "minimize" where arguments.count == 3:
    guard let process = pid_t(arguments[1]), let window = CGWindowID(arguments[2]) else { fail("a process ID and a window are numbers", Exit.usage) }
    pressWindowButton(kAXMinimizeButtonAttribute, label: "minimize", window: window, of: process)
case "move" where arguments.count == 5:
    guard let process = pid_t(arguments[1]),
          let window = CGWindowID(arguments[2]),
          let x = Double(arguments[3]), x.isFinite,
          let y = Double(arguments[4]), y.isFinite
    else { fail("expected pid, window, finite x, and finite y", Exit.usage) }
    move(window: window, of: process, toX: x, y: y)
case "key" where arguments.count == 3:
    guard let code = CGKeyCode(arguments[1]), let flags = parseFlags(arguments[2]) else {
        fail("expected numeric keycode and modifier list (ctrl,opt,cmd,shift or none)", Exit.usage)
    }
    let timestamp = postKey(code: code, flags: flags)
    FileHandle.standardOutput.write(Data("\(timestamp)\n".utf8))
case "type" where arguments.count == 2:
    typeText(arguments[1])
case "activate" where arguments.count == 2:
    guard let process = pid_t(arguments[1]) else { fail("a process ID is a number", Exit.usage) }
    activate(process: process)
case "raise" where arguments.count == 3:
    guard let process = pid_t(arguments[1]), let window = CGWindowID(arguments[2]) else {
        fail("a process ID and a window are numbers", Exit.usage)
    }
    raiseWindow(window, of: process)
case "focused" where arguments.count == 1:
    FileHandle.standardOutput.write(Data("\(focusedSummary())\n".utf8))
case "ax-text" where arguments.count == 2 || arguments.count == 3:
    guard let process = pid_t(arguments[1]) else { fail("a process ID is a number", Exit.usage) }
    let root: AXUIElement
    if arguments.count == 3 {
        guard let window = CGWindowID(arguments[2]) else { fail("a window ID is a number", Exit.usage) }
        guard let found = windowElement(id: window, of: process) else { fail("process \(process) has no window \(window)") }
        root = found
    } else {
        root = AXUIElementCreateApplication(process)
    }
    guard let text = findTextArea(in: root, depth: 0) else { fail("no AXTextArea found for process \(process)") }
    FileHandle.standardOutput.write(Data(text.utf8))
case "has-panel" where arguments.count == 2:
    guard let process = Int(arguments[1]) else { fail("a process ID is a number", Exit.usage) }
    exit(hasPanel(process: process) ? 0 : Exit.failed)
default:
    fail("usage: probe locked | frames <pid>... | close <pid> <window> | minimize <pid> <window> | move <pid> <window> <x> <y> | key <code> <mods> | type <text> | activate <pid> | raise <pid> <window> | focused | ax-text <pid> [window] | has-panel <pid>", Exit.usage)
}
