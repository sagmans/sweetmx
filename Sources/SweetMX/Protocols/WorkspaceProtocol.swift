// Boundary protocols isolating app activation, relaunching, process inspection, and Finder handoff.

import AppKit

/// The part of a running app that uninstall needs: whether it is gone and a polite quit request.
///
/// `NSRunningApplication` cannot be created in a test, so the protocol gives mocks something they can build.
/// It has no force-terminate member on purpose: uninstall must never discard an app's unsaved work, so a force quit is impossible through this type.
public protocol RunningApplicationHandle {
    /// True once the app has quit, so the flow can stop waiting.
    var isTerminated: Bool { get }

    /// Ask the app to quit; false when the request was not delivered.
    func terminate() -> Bool
}

extension NSRunningApplication: RunningApplicationHandle {}

/// Isolates `NSWorkspace` queries and side effects so launching, relaunching, and uninstall stay testable.
public protocol WorkspaceProtocol {
    /// Identify the app that owns focus before SweetMX activates.
    var frontmostApplication: NSRunningApplication? { get }

    /// Launches or relaunches an app asynchronously; `completionHandler` may fire off the main actor,
    /// so callers must hop back before mutating UI or model state.
    func openApplication(at applicationURL: URL, configuration: NSWorkspace.OpenConfiguration, completionHandler: (@Sendable (NSRunningApplication?, Error?) -> Void)?)

    /// Find the processes that run from one bundle, so uninstall can quit them before it removes the app.
    func runningApplications(atBundleURL url: URL) -> [any RunningApplicationHandle]

    /// Every copy of an app the system knows under one bundle ID, also outside the folders app search
    /// indexes, so uninstall can lock the files a second copy would still use.
    func urlsForApplications(withBundleIdentifier bundleID: String) -> [URL]

    /// Leave the item visible in Finder when SweetMX cannot remove it itself.
    func revealInFinder(_ url: URL)

    /// Open a vendor's uninstall page, so a person who must use the vendor's own steps can read them.
    func open(_ url: URL)
}
