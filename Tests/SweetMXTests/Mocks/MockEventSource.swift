// In-memory `EventSourceProtocol` double that captures paste-replay events without posting real keys.

import CoreGraphics
@testable import SweetMX

/// Records paste requests at the process boundary so replay tests never emit synthetic keystrokes
/// or trigger macOS Accessibility prompts.
final class MockEventSource: EventSourceProtocol {
    var canPostPaste = true
    private(set) var pasteTargets: [pid_t] = []
    private(set) var accessRequestCount = 0

    func requestPostAccess() {
        accessRequestCount += 1
    }

    func postPaste(to process: pid_t) -> Bool {
        pasteTargets.append(process)
        return true
    }

    func resetInvocations() {
        pasteTargets = []
        accessRequestCount = 0
    }
}
