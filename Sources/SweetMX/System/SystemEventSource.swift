// CoreGraphics implementation of `EventSourceProtocol` delivering targeted Command-V paste events.

import Carbon.HIToolbox
import CoreGraphics

/// Posts synthetic Command-V events directly to a target PID using the HID system event state.
public final class SystemEventSource: EventSourceProtocol {
    private let source: CGEventSource?
    private let pasteKey = CGKeyCode(kVK_ANSI_V)

    public init() {
        source = CGEventSource(stateID: .hidSystemState)
    }

    public var canPostPaste: Bool {
        CGPreflightPostEventAccess()
    }

    public func requestPostAccess() {
        // The answer is not used: macOS caches it per process, and the menu and paste path preflight again.
        _ = CGRequestPostEventAccess()
    }

    public func postPaste(to process: pid_t) -> Bool {
        // Prepare the pair before sending either event to the verified process.
        // Reject non-positive PIDs so events cannot target invalid or broadcast process groups.
        guard process > 0, let source,
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: pasteKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: pasteKey, keyDown: false)
        else { return false }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.postToPid(process)
        keyUp.postToPid(process)
        return true
    }
}
