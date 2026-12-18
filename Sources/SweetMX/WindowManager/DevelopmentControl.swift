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
    /// Relaxed atomic ordering suffices because each flag is an independent boolean with no coupled payload.
    nonisolated enum DevelopmentFault {
        private static let withdrawn = Atomic<Bool>(false)
        private static let locked = Atomic<Bool>(false)

        /// True after `wmctl fault permission`: the build behaves as if the user took the
        /// permission away, and the real permission is not touched.
        static var permissionWithdrawn: Bool {
            withdrawn.load(ordering: .relaxed)
        }

        /// True between `wmctl fault lock` and `wmctl fault unlock`, allowing live checks to test
        /// screen-lock pause and wake-while-locked guards without locking the developer's Mac.
        static var screenLocked: Bool {
            locked.load(ordering: .relaxed)
        }

        static func withdrawPermission() {
            withdrawn.store(true, ordering: .relaxed)
        }

        static func setScreenLocked(_ value: Bool) {
            locked.store(value, ordering: .relaxed)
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
            /// Number of active trackpad gesture bindings loaded from `window-manager.toml`.
            let gestureBindingsCount: Int
            /// Runtime status of the trackpad gesture monitor.
            let gesturesStatus: String
            /// Conflicting macOS 4/5-finger trackpad settings currently enabled.
            let gestureConflicts: [String]
            /// Number of active per-app rules loaded from `window-manager.toml`.
            let rulesCount: Int
            /// Present when the last config load or reload failed.
            let configError: String?
            /// Currently registered App Search and Clipboard History chords, for live checks.
            let launcherShortcuts: [String: String]
            /// Live title currently shown on SweetMX's menu bar button.
            let menuBarTitle: String?
            /// Live workspace line shown inside SweetMX's dropdown menu, or nil while off.
            let menuWorkspaceLine: String?
            /// The most recently dispatched window manager hotkey, for live key and latency checks.
            let lastHotkey: ReportHotkey?
            /// The most recently dispatched trackpad gesture, for live gesture and latency checks.
            let lastGesture: ReportGesture?
            /// Current workspace identity, grid cell, and zoom depth; absent while tiling is off.
            let workspace: ReportWorkspace?
            /// All active workspaces in the grid with their per-workspace windows.
            let workspaces: [ReportWorkspaceCell]
            /// All connected displays and their tiled windows on the synced active workspace; empty while tiling is off.
            let displays: [ReportDisplay]
            /// Managed window IDs temporarily out of the tiling tree in macOS native full screen.
            let fullScreenWindows: [UInt32]
            /// The part of the display that tiled windows fill; absent while tiling is off.
            let screen: ReportFrame?
            /// Active spacing between split windows and around display edges; absent while tiling is off.
            let gaps: ReportGaps?
            /// The lines a scenario file expects for the same state.
            let state: [String]
            let windows: [ReportWindow]
        }

        /// One connected display in a `Report`, scoped to the synced active workspace (`state.currentCoord`).
        private struct ReportDisplay: Encodable {
            let id: UInt32
            let focused: Bool
            let zoomDepth: Int
            let focus: UInt32?
            let windows: [UInt32]
            let screen: ReportFrame

            init(_ display: DisplayScreen, state: WMState) {
                id = display.id.rawValue
                focused = display.id == state.focusedDisplay
                let tree = state.workspace(at: state.currentCoord, on: display.id)
                zoomDepth = tree.zoomDepth
                focus = tree.focusedWindow?.rawValue
                windows = tree.windows.map(\.rawValue)
                screen = ReportFrame(display.frame)
            }
        }

        /// Metadata captured synchronously when a window manager hotkey dispatches, using
        /// `CLOCK_UPTIME_RAW` nanoseconds so latency checks exclude engine queueing and AX work.
        private struct ReportHotkey: Encodable {
            let sequence: UInt64
            let chord: String
            let action: String
            let dispatchedAtNs: UInt64
        }

        /// Metadata captured when a trackpad gesture dispatches, pairing recognition and dispatch
        /// `CLOCK_UPTIME_RAW` timestamps so live checks can measure gesture-to-dispatch overhead.
        private struct ReportGesture: Encodable {
            let sequence: UInt64
            let gesture: String
            let action: String
            let recognizedAtNs: UInt64
            let dispatchedAtNs: UInt64
        }

        /// Current workspace summary exported over the debug control socket.
        private struct ReportWorkspace: Encodable {
            let name: String?
            let x: Int
            let y: Int
            let zoomDepth: Int
            let indicator: String
            let menuLine: String

            init(summary: WorkspaceSummary, workspaces: WorkspaceMap) {
                name = workspaces.name(for: summary.coord)
                x = summary.coord.x
                y = summary.coord.y
                zoomDepth = summary.zoomDepth
                indicator = workspaces.menuBarLabel(for: summary)
                menuLine = workspaces.menuStatusLine(for: summary)
            }
        }

        /// One grid cell and its managed windows across all connected displays in a `Report`.
        private struct ReportWorkspaceCell: Encodable {
            let name: String?
            let x: Int
            let y: Int
            let windows: [UInt32]

            init(coord: Coord, cell: WorkspaceCell, workspaces: WorkspaceMap) {
                name = workspaces.name(for: coord)
                x = coord.x
                y = coord.y
                windows = cell.windows.map(\.rawValue)
            }
        }

        /// One grid coordinate pair in a `Report`.
        private struct ReportCoord: Encodable {
            let x: Int
            let y: Int

            init(_ coord: Coord) {
                (x, y) = (coord.x, coord.y)
            }
        }

        /// A rectangle in a `Report`, in the points the Accessibility API uses.
        private struct ReportFrame: Encodable {
            let x, y, width, height: Double

            init(_ rect: Rect) {
                (x, y, width, height) = (rect.x, rect.y, rect.width, rect.height)
            }
        }

        /// Active inner and outer window gaps exported over the debug control socket.
        private struct ReportGaps: Encodable {
            let inner, outer: Double

            init(_ gaps: Gaps) {
                (inner, outer) = (gaps.inner, gaps.outer)
            }
        }

        /// One managed window in a `Report`.
        private struct ReportWindow: Encodable {
            let id: UInt32
            let pid: Int32
            /// Grid cell holding this window; absent while tiling is off or untracked.
            let workspace: ReportCoord?
            /// Connected display holding this window; absent while tiling is off or untracked.
            let display: UInt32?
            /// Absent while the model hides the window.
            let frame: ReportFrame?
            /// Absent when the window's app did not answer.
            let actual: ReportFrame?
        }

        private let controller: WindowManagerController
        private let launcherShortcuts: () -> [String: String]
        private let menuBarTitle: () -> String?
        private let menuWorkspaceLine: () -> String?
        /// Opens and closes the launcher, for the check that app search stays fast.
        private let exerciseLauncher: () -> Void
        private let logger = Logger(subsystem: LogSubsystem.name, category: "control-socket")
        /// Retained only to keep the Unix domain socket alive for the lifetime of the app.
        private var socket: ControlSocket?
        private var lastHotkey: ReportHotkey?
        /// Wrapping counter so live checks distinguish repeated identical chords from stale reports.
        private var hotkeySequence: UInt64 = 0
        private var lastGesture: ReportGesture?
        /// Wrapping counter so live checks distinguish repeated identical gestures from stale reports.
        private var gestureSequence: UInt64 = 0

        init(
            controller: WindowManagerController,
            launcherShortcuts: @escaping () -> [String: String],
            menuBarTitle: @escaping () -> String?,
            menuWorkspaceLine: @escaping () -> String?,
            exerciseLauncher: @escaping () -> Void
        ) {
            self.controller = controller
            self.launcherShortcuts = launcherShortcuts
            self.menuBarTitle = menuBarTitle
            self.menuWorkspaceLine = menuWorkspaceLine
            self.exerciseLauncher = exerciseLauncher
            // Install fault and telemetry hooks before opening the socket so even the first client
            // request observes them.
            controller.overrides.permissionWithdrawn = { DevelopmentFault.permissionWithdrawn }
            controller.overrides.screenLocked = { DevelopmentFault.screenLocked }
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
            controller.onGestureDispatched = { [weak self] gesture, action, recognizedAtNs in
                let dispatchedAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                guard let self else { return }
                gestureSequence &+= 1
                lastGesture = ReportGesture(
                    sequence: gestureSequence,
                    gesture: gesture.displayName,
                    action: action.canonicalText,
                    recognizedAtNs: recognizedAtNs,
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

        /// A line that is not a request changes nothing. Called from `ControlSocket`'s background
        /// `Task`; Swift actor isolation hops execution onto the main actor automatically.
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
                command = try CommandText.command(text, workspaces: controller.config.activeWorkspaces)
            } catch {
                return .failed(error.message)
            }
            guard let engine = controller.engine else { return .failed("the window manager is \(statusText)") }
            return await encode(snapshot: withCheckedContinuation { continuation in
                engine.perform(command) { continuation.resume(returning: $0) }
            })
        }

        /// Refuses live scope changes while running so managed windows are never orphaned mid-session.
        private func setScope(_ processes: Set<pid_t>?) -> ControlSocket.Reply {
            guard controller.engine == nil else { return .failed("turn the window manager off before the scope changes") }
            controller.overrides.scope = processes
            return .ok()
        }

        /// Starts tiling without prompting for permissions or persisting the toggle into user defaults.
        private func turnOn() async -> ControlSocket.Reply {
            controller.enable(interactive: false, remember: false)
            guard controller.status == .on else { return .failed("the window manager is \(statusText)") }
            // The engine answers in order, so this reply leaves after the windows got their frames.
            return await report()
        }

        /// The reply leaves after the windows went back, so a check can read their frames at once.
        private func turnOff() async -> ControlSocket.Reply {
            await withCheckedContinuation { continuation in
                controller.disable(remember: false) { continuation.resume() }
            }
            return .ok()
        }

        /// Measures synchronous open/close latency on the main actor without leaving tiling state altered.
        private func timeLauncher() -> ControlSocket.Reply {
            let milliseconds = ContinuousClock().measure(exerciseLauncher) / .milliseconds(1)
            return .ok("\(milliseconds)\n")
        }

        /// Triggers simulated fault paths without modifying macOS permissions or locking the developer's Mac.
        private func act(out fault: ControlRequest.Fault) -> ControlSocket.Reply {
            switch fault {
            case .permission:
                DevelopmentFault.withdrawPermission()
            case .crash:
                DispatchQueue.main.asyncAfter(deadline: .now() + Timing.crashDelay) { fatalError("crash requested over the control socket") }
            case .lock:
                DevelopmentFault.setScreenLocked(true)
                controller.engine?.willSleep()
            case .wake:
                // Deliberately leaves the lock flag untouched so checks can verify wake-while-locked guards.
                controller.engine?.didWake(display: Display.current())
            case .unlock:
                DevelopmentFault.setScreenLocked(false)
                controller.engine?.didWake(display: Display.current())
            }
            return .ok()
        }

        private func encode(snapshot: WindowEngine.Snapshot?) -> ControlSocket.Reply {
            let workspaces = controller.config.activeWorkspaces
            let state = snapshot?.state
            let currentWorkspace = state.map { ReportWorkspace(summary: $0.workspaceSummary, workspaces: workspaces) }
            let workspaceCells = state.map { activeState in
                activeState.grid.cells
                    .sorted { $0.key < $1.key }
                    .map {
                        ReportWorkspaceCell(
                            coord: $0.key,
                            cell: $0.value,
                            workspaces: workspaces
                        )
                    }
            } ?? []
            let reportDisplays = state.map { activeState in
                activeState.orderedDisplays.map { ReportDisplay($0, state: activeState) }
            } ?? []
            let report = Report(
                status: statusText,
                bindingsCount: controller.config.activeBindingsCount,
                gestureBindingsCount: controller.gestures.activeBindingsCount,
                gesturesStatus: controller.gestures.touchStatus.summaryText,
                gestureConflicts: controller.gestures.notice.conflicts.map(\.settingName),
                rulesCount: controller.config.activeRulesCount,
                configError: controller.config.lastConfigError,
                launcherShortcuts: launcherShortcuts(),
                menuBarTitle: menuBarTitle(),
                menuWorkspaceLine: menuWorkspaceLine(),
                lastHotkey: lastHotkey,
                lastGesture: lastGesture,
                workspace: currentWorkspace,
                workspaces: workspaceCells,
                displays: reportDisplays,
                fullScreenWindows: (state?.fullScreenWindows ?? []).map(\.rawValue),
                screen: (state?.screen).map(ReportFrame.init),
                gaps: (state?.gaps).map(ReportGaps.init),
                state: state.map(StateText.lines) ?? [],
                windows: (snapshot?.windows ?? []).map { window in
                    let placement = state?.location(of: window.id)
                    return ReportWindow(
                        id: window.id.rawValue,
                        pid: window.processID,
                        workspace: placement.map { ReportCoord($0.coord) },
                        display: placement?.display.rawValue,
                        frame: window.frame.map(ReportFrame.init),
                        actual: window.actual.map(ReportFrame.init)
                    )
                }
            )
            let encoder = JSONEncoder()
            // Sorted keys keep JSON output deterministic across runs for automated diffs.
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
