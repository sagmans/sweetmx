// In-memory `WorkspaceProtocol` and `RunningApplicationHandle` doubles isolating tests from `NSWorkspace`.

import AppKit
@testable import SweetMX

/// A running app a test can script, because `NSRunningApplication` cannot be created in a test.
final class MockRunningApplication: RunningApplicationHandle {
    private var storedIsTerminated: Bool
    private var readCount = 0
    /// When set, the app reads as quit from the read after this many reads, so a test makes an app
    /// "quit later" without a wall-clock delay.
    var terminatesAfterReads: Int?

    var isTerminated: Bool {
        get {
            readCount += 1
            if let limit = terminatesAfterReads, readCount > limit {
                return true
            }
            return storedIsTerminated
        }
        set { storedIsTerminated = newValue }
    }

    /// What `terminate()` answers.
    var terminateResult: Bool
    private(set) var terminateCallCount = 0

    init(isTerminated: Bool = false, terminateResult: Bool = true) {
        storedIsTerminated = isTerminated
        self.terminateResult = terminateResult
    }

    func terminate() -> Bool {
        terminateCallCount += 1
        return terminateResult
    }
}

/// `WorkspaceProtocol` double isolating app launch, running-app, LaunchServices lookup, and
/// Finder-reveal calls from `NSWorkspace.shared`.
final class MockWorkspace: WorkspaceProtocol {
    var frontmostApplication: NSRunningApplication?

    // MARK: - Configurable Properties

    var mockRunningApplication: NSRunningApplication?
    var mockOpenError: Error?
    /// Controls whether `openApplication` invokes its completion inline or on a later main-queue turn,
    /// so tests can cover both immediate and deferred completion paths.
    var callCompletionSynchronously: Bool = true
    /// Running apps per bundle path; a bundle that is absent here has none.
    var runningApplicationsByBundlePath: [String: [MockRunningApplication]] = [:]

    // MARK: - Invocation Tracking

    /// Bundle URLs asked about by `runningApplications(atBundleURL:)`.
    var runningApplicationsCalls: [URL] = []

    /// URLs passed to `revealInFinder`.
    var revealInFinderCalls: [URL] = []

    struct OpenApplicationCall {
        let applicationURL: URL
        let configuration: NSWorkspace.OpenConfiguration
        let hasCompletionHandler: Bool
    }

    var openApplicationCalls: [OpenApplicationCall] = []

    // MARK: - WorkspaceProtocol Implementation

    func openApplication(at applicationURL: URL, configuration: NSWorkspace.OpenConfiguration, completionHandler: (@Sendable (NSRunningApplication?, Error?) -> Void)?) {
        let call = OpenApplicationCall(
            applicationURL: applicationURL,
            configuration: configuration,
            hasCompletionHandler: completionHandler != nil
        )
        openApplicationCalls.append(call)

        if let completionHandler {
            if callCompletionSynchronously {
                completionHandler(mockRunningApplication, mockOpenError)
            } else {
                DispatchQueue.main.async { [weak self] in
                    completionHandler(self?.mockRunningApplication, self?.mockOpenError)
                }
            }
        }
    }

    func runningApplications(atBundleURL url: URL) -> [any RunningApplicationHandle] {
        runningApplicationsCalls.append(url)
        return runningApplicationsByBundlePath[url.path] ?? []
    }

    /// Copies the system knows per bundle ID; an ID that is absent here has none.
    var applicationURLsByBundleID: [String: [URL]] = [:]

    /// Bundle IDs asked about by `urlsForApplications(withBundleIdentifier:)`.
    var urlsForApplicationsCalls: [String] = []

    func urlsForApplications(withBundleIdentifier bundleID: String) -> [URL] {
        urlsForApplicationsCalls.append(bundleID)
        return applicationURLsByBundleID[bundleID] ?? []
    }

    func revealInFinder(_ url: URL) {
        revealInFinderCalls.append(url)
    }

    /// URLs passed to `open`.
    var openCalls: [URL] = []

    func open(_ url: URL) {
        openCalls.append(url)
    }

    // MARK: - Helper Methods

    func resetInvocations() {
        openApplicationCalls = []
        runningApplicationsCalls = []
        revealInFinderCalls = []
        openCalls = []
        urlsForApplicationsCalls = []
    }

    var lastOpenedApplicationURL: URL? {
        openApplicationCalls.last?.applicationURL
    }

    var openApplicationCallCount: Int {
        openApplicationCalls.count
    }
}
