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
    private var engine: WindowEngine?
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var signalSources: [DispatchSourceSignal] = []

    #if DEBUG
        /// Set by `wmctl scope`: only these processes are managed, so a live check never moves
        /// a window that holds someone's work.
        var scope: Set<pid_t>?
        var controlSocket: ControlSocket?
        /// Opens and closes the launcher, for the check that app search stays fast.
        var exerciseLauncher: (() -> Void)?
    #endif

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
    func setEnabled(_ enabled: Bool, askForPermission: Bool, remember: Bool = true) {
        if remember {
            preferences.set(enabled, forKey: Self.preferenceKey)
        }
        if enabled {
            start(askForPermission: askForPermission)
        } else {
            stop()
        }
    }

    /// Gives every window back before the process ends. It waits, for a bounded time.
    func stopForExit() {
        guard let engine else { return }
        if !engine.stopAndWait(timeout: Timing.restoreLimit) {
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
        let engine = WindowEngine { [weak self] cause in
            Task { @MainActor in self?.engineStopped(cause) }
        }
        self.engine = engine
        engine.start(configuration(display: display), applications: NSWorkspace.shared.runningApplications.map(Self.application))
        observeApplications(engine)
        observeEndSignals()
        status = .on
    }

    private func stop() {
        engine?.stop()
        tearDown()
        status = .off
    }

    /// The engine stopped by itself. It asked every window to go back first; with the
    /// permission really gone the system refused, and the windows stay where they were.
    private func engineStopped(_ cause: WindowEngine.StopCause) {
        guard engine != nil else { return }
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
        var configuration = WindowEngine.Configuration(
            display: display, ownProcessID: ProcessInfo.processInfo.processIdentifier, logSubsystem: LogSubsystem.name
        )
        #if DEBUG
            configuration.scope = scope
            configuration.isTrusted = { AXIsProcessTrusted() && !DevelopmentFault.permissionWithdrawn }
        #endif
        return configuration
    }

    private func isTrusted(prompt: Bool) -> Bool {
        #if DEBUG
            guard !DevelopmentFault.permissionWithdrawn else { return false }
        #endif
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

#if DEBUG
    import Synchronization

    /// Faults that a development build can act out on request, for the live checks.
    nonisolated enum DevelopmentFault {
        private static let withdrawn = Atomic<Bool>(false)

        /// True after `wmctl fault permission`: the build behaves as if the user took the
        /// permission away, and the real permission is not touched.
        static var permissionWithdrawn: Bool {
            withdrawn.load(ordering: .relaxed)
        }

        static func withdrawPermission() {
            withdrawn.store(true, ordering: .relaxed)
        }
    }

    /// The requests of `wmctl`. Each one is input from outside the app: it is checked in full
    /// before it changes anything, and a request that is not known changes nothing.
    extension WindowManagerController {
        private enum Request {
            static let query = "query"
            static let run = "do"
            static let scope = "scope"
            static let noScope = "none"
            static let on = "on"
            static let off = "off"
            static let launcher = "launcher"
            static let fault = "fault"
            static let permission = "permission"
            static let crash = "crash"
            /// A crash is asked for over the socket, so the reply must leave before it happens.
            static let crashDelay: DispatchTimeInterval = .milliseconds(200)
        }

        /// What `wmctl query` prints.
        private struct Report: Encodable {
            let status: String
            /// The part of the display that tiled windows fill; absent while tiling is off.
            let screen: ReportFrame?
            /// The lines a scenario file expects for the same state.
            let state: [String]
            let windows: [ReportWindow]
        }

        /// A rectangle in a `Report`, in the points the Accessibility API uses.
        private struct ReportFrame: Encodable {
            let x, y, width, height: Double

            init(_ rect: Rect) {
                (x, y, width, height) = (rect.x, rect.y, rect.width, rect.height)
            }
        }

        /// One managed window in a `Report`.
        private struct ReportWindow: Encodable {
            let id: UInt32
            let pid: Int32
            /// Absent while the model hides the window.
            let frame: ReportFrame?
            /// Absent when the window's app did not answer.
            let actual: ReportFrame?
        }

        func startControlSocket() {
            do {
                controlSocket = try ControlSocket { [weak self] request in
                    await self?.answer(request) ?? .failed("SweetMX is quitting")
                }
            } catch {
                logger.error("Control socket not started: cause=\(String(describing: error), privacy: .public)")
            }
        }

        private func answer(_ request: String) async -> ControlSocket.Reply {
            let words = request.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            let arguments = Array(words.dropFirst())
            switch (words.first, arguments.count) {
            case (Request.query, 0): return await report()
            case (Request.run, 1...): return await run(arguments.joined(separator: " "))
            case (Request.scope, 1...): return setScope(arguments)
            case (Request.on, 0): return await turnOn()
            case (Request.off, 0): return await turnOff()
            case (Request.launcher, 0): return timeLauncher()
            case (Request.fault, 1): return fault(arguments[0])
            default: return .failed("unknown request '\(request)'")
            }
        }

        private func report() async -> ControlSocket.Reply {
            guard let engine else { return encode(Report(status: describe(status), screen: nil, state: [], windows: [])) }
            return await encode(withCheckedContinuation { continuation in
                engine.snapshot { continuation.resume(returning: $0) }
            })
        }

        private func run(_ text: String) async -> ControlSocket.Reply {
            let command: Command
            do {
                command = try CommandText.command(text)
            } catch let error as TextSyntaxError {
                return .failed(error.message)
            } catch {
                return .failed(String(describing: error))
            }
            guard let engine else { return .failed("the window manager is \(describe(status))") }
            return await encode(withCheckedContinuation { continuation in
                engine.perform(command) { continuation.resume(returning: $0) }
            })
        }

        private func setScope(_ arguments: [String]) -> ControlSocket.Reply {
            guard engine == nil else { return .failed("turn the window manager off before the scope changes") }
            if arguments == [Request.noScope] {
                scope = nil
                return .ok()
            }
            let processes = arguments.compactMap { pid_t($0) }.filter { $0 > 0 }
            guard processes.count == arguments.count else { return .failed("a scope is process IDs, or '\(Request.noScope)'") }
            scope = Set(processes)
            return .ok()
        }

        private func turnOn() async -> ControlSocket.Reply {
            setEnabled(true, askForPermission: false, remember: false)
            guard status == .on else { return .failed("the window manager is \(describe(status))") }
            // The engine answers in order, so this reply leaves after every window has its frame.
            return await report()
        }

        private func turnOff() async -> ControlSocket.Reply {
            if let engine {
                await withCheckedContinuation { continuation in
                    engine.stop { continuation.resume() }
                }
            }
            setEnabled(false, askForPermission: false, remember: false)
            return .ok()
        }

        private func timeLauncher() -> ControlSocket.Reply {
            guard let exerciseLauncher else { return .failed("the launcher is not ready") }
            let clock = ContinuousClock()
            let elapsed = clock.measure(exerciseLauncher)
            return .ok("\(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)\n")
        }

        private func fault(_ name: String) -> ControlSocket.Reply {
            switch name {
            case Request.permission:
                DevelopmentFault.withdrawPermission()
                return .ok()
            case Request.crash:
                DispatchQueue.main.asyncAfter(deadline: .now() + Request.crashDelay) { fatalError("crash requested over the control socket") }
                return .ok()
            default:
                return .failed("unknown fault '\(name)'")
            }
        }

        private func encode(_ snapshot: WindowEngine.Snapshot) -> ControlSocket.Reply {
            encode(Report(
                status: describe(status),
                screen: (snapshot.state?.screen).map(ReportFrame.init),
                state: snapshot.state.map(StateText.lines) ?? [],
                windows: snapshot.windows.map {
                    ReportWindow(id: $0.id.rawValue, pid: $0.processID, frame: $0.frame.map(ReportFrame.init), actual: $0.actual.map(ReportFrame.init))
                }
            ))
        }

        private func encode(_ report: Report) -> ControlSocket.Reply {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) else {
                return .failed("the state could not be written as JSON")
            }
            return .ok("\(text)\n")
        }

        private func describe(_ status: Status) -> String {
            switch status {
            case .off: "off"
            case .on: "on"
            case .needsPermission: "off: SweetMX may not control this Mac"
            }
        }
    }
#endif
