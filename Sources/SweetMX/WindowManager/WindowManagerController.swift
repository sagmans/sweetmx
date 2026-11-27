import AppKit
import OSLog
import WMCore
import WMPlatform

/// Owns the window manager inside the app: it starts and stops the engine, tells it which apps
/// run and where the display is, and keeps the user's choice.
///
/// The engine does all work with windows on its own queue. This type only passes news to it, so
/// nothing here can make app search or the clipboard history wait for a window.
final class WindowManagerController {
    enum Status: Equatable {
        case off
        case on
        /// The user wants tiling, but SweetMX may not control this Mac.
        case needsPermission
    }

    /// A new key, not the one the first switch wrote: that switch did nothing, so a choice made
    /// with it was never a choice to have windows moved.
    static let preferenceKey = "WindowManager.tiling"

    private enum Timing {
        /// How long quitting waits for windows to go back. A hung app must not keep SweetMX alive.
        static let restoreLimit: DispatchTimeInterval = .seconds(2)
    }

    /// The signals that ask a process to end. The default action ends it at once, with hidden
    /// windows still hidden, so they are handled: windows go back first.
    private static let endSignals = [SIGTERM, SIGINT, SIGHUP]
    /// Posted by the system when the user unlocks the screen. While it is locked no app answers
    /// for its windows, so what changed in that time is found afterward.
    private static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    private(set) var status = Status.off {
        didSet {
            guard status != oldValue else { return }
            onStatusChange?(status)
        }
    }

    /// Called on every change of `status`, so the menu always shows what is true.
    var onStatusChange: ((Status) -> Void)?

    private let preferences: UserDefaults
    private let logger = Logger(subsystem: LogSubsystem.name, category: "window-manager")
    /// Read by the development control, which asks the engine for its state.
    private(set) var engine: WindowEngine?
    /// Counts the engines made, so a late message from an old one is not taken for the new one.
    private var engineCount = 0
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var signalSources: [DispatchSourceSignal] = []

    /// What a check may change about the next start. A value with release defaults, so this
    /// type holds no code that exists in development builds only.
    struct Overrides {
        /// Only these processes are managed, so a live check never moves a window that holds
        /// someone's work. Nil: every app in the Dock.
        var scope: Set<pid_t>?
        /// True while a check acts out a withdrawn permission. The real one is not touched.
        var permissionWithdrawn: @Sendable () -> Bool = { false }
    }

    var overrides = Overrides()

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
    }

    /// Starts tiling at launch when the user chose it earlier. It never asks for the permission:
    /// a prompt at launch would come from nothing the user did.
    func startIfChosen() {
        guard preferences.bool(forKey: Self.preferenceKey) else { return }
        setEnabled(true, askForPermission: false)
    }

    /// Turns tiling on or off. `remember` is false for a change that must not outlive this run.
    /// `whenStopped` runs after the windows went back, or at once when nothing was tiled.
    func setEnabled(_ enabled: Bool, askForPermission: Bool, remember: Bool = true, whenStopped: @escaping @Sendable () -> Void = {}) {
        if remember {
            preferences.set(enabled, forKey: Self.preferenceKey)
        }
        if enabled {
            start(askForPermission: askForPermission)
        } else {
            stop(whenStopped: whenStopped)
        }
    }

    /// Gives every window back before the process ends. It waits, for a bounded time, also
    /// for a stop that was asked for a moment ago and whose windows are still on their way.
    func stopForExit() {
        let restored = engine?.stopAndWait(timeout: Timing.restoreLimit) ?? WindowEngine.waitForStops(timeout: Timing.restoreLimit)
        if !restored {
            logger.error("Windows not restored in time: operation=stop-for-exit")
        }
        tearDown()
        status = .off
    }

    private func start(askForPermission: Bool) {
        guard engine == nil else { return }
        guard isTrusted(prompt: askForPermission) else {
            logger.error("Window tiling not started: operation=start cause=permission-missing")
            status = .needsPermission
            return
        }
        guard let display = Display.current() else {
            logger.error("Window tiling not started: operation=start cause=no-display")
            status = .off
            return
        }
        engineCount += 1
        let number = engineCount
        let engine = WindowEngine { [weak self] cause in
            Task { @MainActor in self?.engineStopped(cause, number: number) }
        }
        self.engine = engine
        engine.start(configuration(display: display), applications: NSWorkspace.shared.runningApplications.map(Self.application))
        observeApplications(engine)
        observeEndSignals()
        status = .on
    }

    private func stop(whenStopped: @escaping @Sendable () -> Void) {
        if let engine {
            engine.stop(completion: whenStopped)
        } else {
            whenStopped()
        }
        tearDown()
        status = .off
    }

    /// The engine stopped by itself. It asked every window to go back first; with the
    /// permission really gone the system refused, and the windows stay where they were.
    private func engineStopped(_ cause: WindowEngine.StopCause, number: Int) {
        guard engine != nil, number == engineCount else { return }
        tearDown()
        switch cause {
        case .permissionMissing: status = .needsPermission
        }
    }

    private func tearDown() {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        signalSources.forEach { $0.cancel() }
        signalSources = []
        Self.endSignals.forEach { signal($0, SIG_DFL) }
        engine = nil
    }

    private func configuration(display: Display) -> WindowEngine.Configuration {
        let withdrawn = overrides.permissionWithdrawn
        return WindowEngine.Configuration(
            display: display, ownProcessID: ProcessInfo.processInfo.processIdentifier, scope: overrides.scope,
            isTrusted: { AXIsProcessTrusted() && !withdrawn() }, logSubsystem: LogSubsystem.name
        )
    }

    private func isTrusted(prompt: Bool) -> Bool {
        guard !overrides.permissionWithdrawn() else { return false }
        // The system shows its own request, which names SweetMX and opens the right settings.
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    private nonisolated static func application(_ running: NSRunningApplication) -> WindowEngine.Application {
        WindowEngine.Application(processID: running.processIdentifier, isRegular: running.activationPolicy == .regular)
    }

    // MARK: - News for the engine

    private func observeApplications(_ engine: WindowEngine) {
        let workspace = NSWorkspace.shared.notificationCenter
        let changes = [
            NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
        ]
        for name in changes {
            observe(name, in: workspace) { notification in
                guard let running = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                engine.applicationChanged(Self.application(running))
            }
        }
        observe(NSWorkspace.didTerminateApplicationNotification, in: workspace) { notification in
            guard let running = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            engine.applicationTerminated(running.processIdentifier)
        }
        observe(Self.screenUnlocked, in: DistributedNotificationCenter.default()) { _ in engine.refresh() }
        observe(NSApplication.didChangeScreenParametersNotification, in: .default) { _ in
            MainActor.assumeIsolated {
                guard let display = Display.current() else { return }
                engine.displayChanged(display)
            }
        }
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter, _ handler: @escaping @Sendable (Notification) -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: handler)))
    }

    private func observeEndSignals() {
        for number in Self.endSignals {
            // Ignored for the default action only; the source below still sees the signal.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.logger.notice("Ending on a signal: signal=\(number, privacy: .public)")
                    // Windows first, in case the normal way to quit is held up; then quit as
                    // the menu does, so the clipboard history is saved too.
                    self?.stopForExit()
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }
}
