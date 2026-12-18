// Bridges macOS workspace, sleep/wake, screen-lock, and display notifications into `WindowEngine`.
//
// Extracted from `WindowManagerController` so all `NSWorkspace`, `DistributedNotificationCenter`,
// and `NSApplication` observer subscriptions and `NSRunningApplication` conversions live in one
// isolated lifecycle-managed collaborator.

import AppKit
import WMPlatform

/// Subscribes to macOS process, sleep/wake, screen lock, Space, and display notifications on behalf
/// of an active `WindowEngine` and `GestureCoordinator`, cleaning up every token on stop or deinit.
final class WMSystemEventBridge {
    /// Posted by the system when the user locks or unlocks the screen. While locked, apps stop
    /// answering reliably for Accessibility queries so tiling pauses immediately and resumes on unlock.
    private static let screenLocked = Notification.Name("com.apple.screenIsLocked")
    private static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    /// Pairs each token with its originating center so `DistributedNotificationCenter` tokens are
    /// never removed against the wrong center (which would silently leak observers).
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    /// Isolated because `stop()` touches main-actor state under `SweetMX`'s default `@MainActor` isolation.
    isolated deinit {
        stop()
    }

    /// Converts an `NSRunningApplication` into the platform-neutral `WindowEngine.Application` DTO.
    /// Marked `nonisolated` so background or test callers can convert without actor hops.
    nonisolated static func application(_ running: NSRunningApplication) -> WindowEngine.Application {
        WindowEngine.Application(
            processID: running.processIdentifier,
            isRegular: running.activationPolicy == .regular,
            bundleIdentifier: running.bundleIdentifier
        )
    }

    /// Returns PIDs of live running applications whose standardized bundle path matches `bundlePath`
    /// and passes `manages`. Compares normalized resolved paths so symlinked bundles match reliably.
    static func matchingProcessIDs(
        bundlePath: String,
        manages: (WindowEngine.Application) -> Bool
    ) -> Set<pid_t> {
        let wantedPath = normalizedPath(URL(fileURLWithPath: bundlePath, isDirectory: true))
        return Set(NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
            guard !app.isTerminated,
                  manages(application(app)),
                  let bundleURL = app.bundleURL,
                  normalizedPath(bundleURL) == wantedPath
            else { return nil }
            return app.processIdentifier
        })
    }

    /// Resolves symlinks and standardizes path components so equivalent app bundle paths compare equal.
    private static func normalizedPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Registers every workspace, lock, sleep/wake, Space, and screen-parameter observer for `engine`.
    /// Call before `engine.start` so an unlock arriving right after a locked-at-launch defer is never missed.
    func start(engine: WindowEngine, gestureCoordinator: GestureCoordinator) {
        stop()
        let workspace = NSWorkspace.shared.notificationCenter
        let appChanges = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
        ]
        for name in appChanges {
            let activated = name == NSWorkspace.didActivateApplicationNotification
            observe(name, in: workspace) { notification in
                guard let running = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                engine.applicationChanged(Self.application(running), activated: activated)
            }
        }
        observe(NSWorkspace.didTerminateApplicationNotification, in: workspace) { notification in
            guard let running = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            engine.applicationTerminated(running.processIdentifier)
        }
        observe(NSWorkspace.willSleepNotification, in: workspace) { [weak gestureCoordinator] _ in
            engine.willSleep()
            MainActor.assumeIsolated { gestureCoordinator?.pauseForSleep() }
        }
        observe(NSWorkspace.didWakeNotification, in: workspace) { [weak gestureCoordinator] _ in
            MainActor.assumeIsolated {
                engine.didWake(display: Display.current())
                gestureCoordinator?.resumeAfterWake()
            }
        }
        observe(NSWorkspace.activeSpaceDidChangeNotification, in: workspace) { _ in
            engine.activeSpaceChanged()
        }
        observeLockAndScreenEvents(engine: engine, workspace: workspace, gestureCoordinator: gestureCoordinator)
    }

    /// Removes every registered system observer token.
    func stop() {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
    }

    private func observeLockAndScreenEvents(
        engine: WindowEngine,
        workspace: NotificationCenter,
        gestureCoordinator: GestureCoordinator
    ) {
        let distributed = DistributedNotificationCenter.default()
        // Lock, session, and display-sleep events reset only the recognizer rather than tearing down
        // touch hardware, preventing half-drawn swipes from firing without sleep-resume overhead.
        for (center, name) in [
            (workspace, NSWorkspace.screensDidSleepNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification),
            (distributed, Self.screenLocked),
        ] {
            observe(name, in: center) { [weak gestureCoordinator] _ in
                engine.willSleep()
                MainActor.assumeIsolated { gestureCoordinator?.resetRecognizer() }
            }
        }
        // Display-wake, session-active, and screen-unlock events reset only the recognizer rather than
        // reattaching touch hardware, clearing stale finger state without sleep-resume overhead.
        for (center, name) in [
            (workspace, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification),
            (distributed, Self.screenUnlocked),
        ] {
            observe(name, in: center) { [weak gestureCoordinator] _ in
                MainActor.assumeIsolated {
                    engine.didWake(display: Display.current())
                    gestureCoordinator?.resetRecognizer()
                }
            }
        }
        observe(NSApplication.didChangeScreenParametersNotification, in: .default) { _ in
            MainActor.assumeIsolated {
                guard let display = Display.current() else { return }
                engine.displayChanged(display)
            }
        }
    }

    /// Delivers on `.main` so callbacks can safely enter main-actor collaborators via `assumeIsolated`.
    private func observe(_ name: Notification.Name, in center: NotificationCenter, _ handler: @escaping @Sendable (Notification) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: handler)))
    }
}
