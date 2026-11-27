import ApplicationServices
import Synchronization

/// Puts hidden windows back when SweetMX dies of a fault. A hidden window sits at a corner of a
/// display with one point showing; if the process that put it there is gone, the user has no way
/// to find it.
///
/// Best effort by nature: a faulting process can promise nothing, so the work has a time limit and
/// never waits for a lock. A clean exit, SIGTERM and the off switch restore windows the normal
/// way; SIGKILL cannot be caught at all.
enum CrashRescue {
    /// A window and the place to put it, already in the form the message needs: the handler
    /// runs inside a fault, where making that value could wait on a lock the fault holds.
    private struct Entry: @unchecked Sendable {
        let element: AXUIElement
        let origin: AXValue
    }

    /// The faults that end a Swift process: a failed check, a bad access, `abort`.
    private static let signals = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE]
    /// If putting the windows back hangs, the alarm ends the process anyway.
    private static let timeLimitSeconds: UInt32 = 2
    /// Made before any fault: a signal handler must not make a string. Never changed after it
    /// is made, which the compiler cannot see for a Core Foundation type.
    private nonisolated(unsafe) static let positionAttribute = kAXPositionAttribute as CFString
    private static let entries = Mutex<[Entry]>([])

    /// The windows to put back, and where. The engine sends the whole list after each change.
    static func remember(_ windows: [(window: AccessibleWindow, origin: Point)]) {
        let list = windows.compactMap { window, origin -> Entry? in
            var point = CGPoint(x: origin.x, y: origin.y)
            return AXValueCreate(.cgPoint, &point).map { Entry(element: window.element, origin: $0) }
        }
        entries.withLock { $0 = list }
    }

    static func install() {
        _ = positionAttribute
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

    static func uninstall() {
        for signal in signals {
            Darwin.signal(signal, SIG_DFL)
        }
        entries.withLock { $0 = [] }
    }

    private static func returnWindows() {
        entries.withLockIfAvailable { entries in
            for entry in entries {
                AXUIElementSetAttributeValue(entry.element, positionAttribute, entry.origin)
            }
        }
    }
}
