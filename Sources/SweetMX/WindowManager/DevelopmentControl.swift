// The whole file is for development builds. A release build compiles it to nothing, so the
// shipped app cannot be driven from outside; `scripts/check-release-binary.sh` proves that on the
// built program.
#if DEBUG
    import AppKit
    import OSLog
    import Synchronization
    import WMControl
    import WMCore
    import WMPlatform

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

    /// Answers the requests of `wmctl`: it owns the control socket and turns each request into
    /// calls on the window manager. Apart from `WindowManagerController`, so the code that ships
    /// holds nothing of it.
    final class DevelopmentControl {
        private enum Timing {
            /// A crash is asked for over the socket, so the reply must leave before it happens.
            static let crashDelay: DispatchTimeInterval = .milliseconds(200)
        }

        /// What `wmctl query` prints.
        private struct Report: Encodable {
            let status: String
            /// Number of active Carbon hotkeys registered by the window manager.
            let bindingsCount: Int
            /// Present when the last config load or reload failed.
            let configError: String?
            /// Currently registered App Search and Clipboard History chords, for live checks.
            let launcherShortcuts: [String: String]
            /// The most recently dispatched window manager hotkey, for live key and latency checks.
            let lastHotkey: ReportHotkey?
            /// The part of the display that tiled windows fill; absent while tiling is off.
            let screen: ReportFrame?
            /// The lines a scenario file expects for the same state.
            let state: [String]
            let windows: [ReportWindow]
        }

        /// Metadata captured synchronously when a window manager hotkey dispatches.
        private struct ReportHotkey: Encodable {
            let sequence: UInt64
            let chord: String
            let action: String
            let dispatchedAtNs: UInt64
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

        private let controller: WindowManagerController
        private let launcherShortcuts: () -> [String: String]
        /// Opens and closes the launcher, for the check that app search stays fast.
        private let exerciseLauncher: () -> Void
        private let logger = Logger(subsystem: LogSubsystem.name, category: "control-socket")
        private var socket: ControlSocket?
        private var lastHotkey: ReportHotkey?
        private var hotkeySequence: UInt64 = 0

        init(
            controller: WindowManagerController,
            launcherShortcuts: @escaping () -> [String: String],
            exerciseLauncher: @escaping () -> Void
        ) {
            self.controller = controller
            self.launcherShortcuts = launcherShortcuts
            self.exerciseLauncher = exerciseLauncher
            controller.overrides.permissionWithdrawn = { DevelopmentFault.permissionWithdrawn }
            controller.onHotkeyDispatched = { [weak self] chord, action in
                let dispatchedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                guard let self else { return }
                hotkeySequence &+= 1
                lastHotkey = ReportHotkey(
                    sequence: hotkeySequence,
                    chord: chord.displayName,
                    action: action.canonicalText,
                    dispatchedAtNs: dispatchedAt
                )
            }
            do {
                socket = try ControlSocket { [weak self] line in
                    await self?.answer(line) ?? .failed("SweetMX is quitting")
                }
            } catch {
                logger.error("Control socket not started: cause=\(String(describing: error), privacy: .public)")
            }
        }

        /// A line that is not a request changes nothing.
        private func answer(_ line: String) async -> ControlSocket.Reply {
            guard let request = ControlRequest(line: line) else { return .failed("unknown request '\(line)'") }
            switch request {
            case .query: return await report()
            case let .run(text): return await run(text)
            case let .scope(processes): return setScope(processes)
            case .on: return await turnOn()
            case .off: return await turnOff()
            case .reload: return await reload()
            case .launcher: return timeLauncher()
            case let .fault(fault): return act(out: fault)
            }
        }

        private func report() async -> ControlSocket.Reply {
            guard let engine = controller.engine else { return encode(snapshot: nil) }
            return await encode(snapshot: withCheckedContinuation { continuation in
                engine.snapshot { continuation.resume(returning: $0) }
            })
        }

        private func reload() async -> ControlSocket.Reply {
            switch controller.reloadConfig() {
            case .applied:
                await report()
            case let .failed(message):
                .failed(message)
            }
        }

        private func run(_ text: String) async -> ControlSocket.Reply {
            let command: Command
            do {
                command = try CommandText.command(text, workspaces: controller.activeConfig?.workspaces)
            } catch {
                return .failed(error.message)
            }
            guard let engine = controller.engine else { return .failed("the window manager is \(statusText)") }
            return await encode(snapshot: withCheckedContinuation { continuation in
                engine.perform(command) { continuation.resume(returning: $0) }
            })
        }

        private func setScope(_ processes: Set<pid_t>?) -> ControlSocket.Reply {
            guard controller.engine == nil else { return .failed("turn the window manager off before the scope changes") }
            controller.overrides.scope = processes
            return .ok()
        }

        private func turnOn() async -> ControlSocket.Reply {
            controller.setEnabled(true, askForPermission: false, remember: false)
            guard controller.status == .on else { return .failed("the window manager is \(statusText)") }
            // The engine answers in order, so this reply leaves after the windows got their frames.
            return await report()
        }

        /// The reply leaves after the windows went back, so a check can read their frames at once.
        private func turnOff() async -> ControlSocket.Reply {
            await withCheckedContinuation { continuation in
                controller.setEnabled(false, askForPermission: false, remember: false) { continuation.resume() }
            }
            return .ok()
        }

        private func timeLauncher() -> ControlSocket.Reply {
            let milliseconds = ContinuousClock().measure(exerciseLauncher) / .milliseconds(1)
            return .ok("\(milliseconds)\n")
        }

        private func act(out fault: ControlRequest.Fault) -> ControlSocket.Reply {
            switch fault {
            case .permission:
                DevelopmentFault.withdrawPermission()
            case .crash:
                DispatchQueue.main.asyncAfter(deadline: .now() + Timing.crashDelay) { fatalError("crash requested over the control socket") }
            }
            return .ok()
        }

        private func encode(snapshot: WindowEngine.Snapshot?) -> ControlSocket.Reply {
            let report = Report(
                status: statusText,
                bindingsCount: controller.activeBindingsCount,
                configError: controller.lastConfigError,
                launcherShortcuts: launcherShortcuts(),
                lastHotkey: lastHotkey,
                screen: (snapshot?.state?.screen).map(ReportFrame.init),
                state: snapshot?.state.map(StateText.lines) ?? [],
                windows: (snapshot?.windows ?? []).map {
                    ReportWindow(id: $0.id.rawValue, pid: $0.processID, frame: $0.frame.map(ReportFrame.init), actual: $0.actual.map(ReportFrame.init))
                }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) else {
                return .failed("the state could not be written as JSON")
            }
            return .ok("\(text)\n")
        }

        private var statusText: String {
            switch controller.status {
            case .off: "off"
            case .on: "on"
            case .needsPermission: "off: SweetMX may not control this Mac"
            }
        }
    }
#endif
