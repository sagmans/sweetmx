import ApplicationServices
import Foundation

// The live checks' own eyes and hands. It reads window frames from the window server, which is a
// second source beside what SweetMX reports, so a check never compares SweetMX with itself. It
// also closes one window the way a user does, with the window's close button.
//
// Usage: probe locked                 exit 0 when the screen is unlocked
//        probe frames <pid>...        the on-screen windows of the processes, as JSON
//        probe close <pid> <window>   press the close button of one window

private enum Exit {
    static let usage: Int32 = 64
    static let failed: Int32 = 1
}

/// The session dictionary's key for a locked screen. Not in the public headers.
private let lockedKey = "CGSSessionScreenIsLocked"
/// Normal windows are on layer 0; menus, the Dock and overlays are on other layers.
private let normalLayer = 0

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

private func close(window: CGWindowID, of process: pid_t) {
    var value: CFTypeRef?
    let application = AXUIElementCreateApplication(process)
    guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success,
          let windows = value as? [AXUIElement]
    else { fail("cannot list the windows of process \(process); is the screen locked, or the terminal not allowed?") }
    for element in windows {
        var number: CGWindowID = 0
        guard copyWindowNumber(element, &number) == .success, number == window else { continue }
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &button) == .success, let button,
              CFGetTypeID(button) == AXUIElementGetTypeID()
        else { fail("window \(window) has no close button") }
        // The type check above is what makes this cast safe.
        let error = AXUIElementPerformAction(unsafeDowncast(button, to: AXUIElement.self), kAXPressAction as CFString)
        guard error == .success else { fail("the close button of window \(window) refused: \(error.rawValue)") }
        return
    }
    fail("process \(process) has no window \(window)")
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
    close(window: window, of: process)
default:
    fail("usage: probe locked | frames <pid>... | close <pid> <window>", Exit.usage)
}
