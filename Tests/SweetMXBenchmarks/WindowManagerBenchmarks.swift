// Window manager benchmarks covering model throughput, gesture dispatch, and optional live AX tiling.

import Foundation
import WMCore
@testable import WMPlatform
import XCTest

/// Measures window manager model throughput, gesture dispatch latency, and optional live-window
/// tiling/workspace-switch latency through `WindowEngine` and `WindowHelper`.
///
/// Kept as a pure measurer struct separate from `PerformanceGateTests` so window-manager timing
/// logic stays isolated from launcher measurements and baseline I/O.
@MainActor
struct WindowManagerBenchmarks {
    /// Frame tolerance, queue labels, timeouts, and target workspace constants for WM timing benchmarks.
    private enum Config {
        /// Acceptance bar of the tiling step: a real frame within 2 points of the model's.
        static let windowFrameTolerance = 2.0
        /// The helper's own log lines group with the app's.
        static let windowLogSubsystem = "com.sagmans.sweetmx.benchmark"
        static let touchQueueLabel = "com.sagmans.sweetmx.benchmark.touch-source"
        static let dispatchQueueLabel = "com.sagmans.sweetmx.benchmark.gesture-dispatch"
        static let windowRestoreLimit: DispatchTimeInterval = .seconds(5)
        static let gestureDispatchTimeout: DispatchTimeInterval = .seconds(1)
        /// Row 1 is always inactive at startup regardless of how many monitors occupy row 0.
        static let inactiveWorkspaceTarget = Coord(x: 0, y: 1)
    }

    /// Runs offline window manager benchmarks, plus live window benchmarks when `includeLiveWindows`
    /// is requested via `make benchmark-windows`.
    func run(includeLiveWindows: Bool) throws -> [Measurement] {
        var measurements: [Measurement] = []
        measureModelStep(into: &measurements)
        try measureGestureDispatch(into: &measurements)
        if includeLiveWindows {
            try measureWindowTiling(into: &measurements)
            try measureWorkspaceSwitch(into: &measurements)
        }
        return measurements
    }

    /// One step of the window manager: an input through `reduce`, then the frames of the result.
    /// The metric is the slowest of several inputs, so no kind of input can hide behind a fast one.
    private func measureModelStep(into measurements: inout [Measurement]) {
        let state = BenchmarkFixtures.windowManagerState()
        XCTAssertEqual(Presentation(of: state).frames.count, BenchmarkFixtures.windowManagerWindowCount, "Every fixture window must be on screen")
        let slowest = BenchmarkFixtures.windowManagerInputs.map { input in
            Probe.medianMilliseconds {
                let next = reduce(state, input).state
                _ = layout(next.currentWorkspace, screenRect: next.screen, gaps: next.gaps)
            }
        }.max() ?? .infinity
        measurements.append(Measurement(
            name: PerformanceGate.windowManagerStep.name,
            kind: .time,
            unit: "ms",
            value: slowest,
            summary: "Slowest of \(BenchmarkFixtures.windowManagerInputs.count) inputs: reduce plus layout, \(BenchmarkFixtures.windowManagerWindowCount) windows"
        ))
    }

    /// Times touch frame recognition through `TouchMonitor`, binding lookup in `BindingTable`, and
    /// cross-queue command dispatch, gating well under the 50 ms finger-lift-to-command budget.
    private func measureGestureDispatch(into measurements: inout [Measurement]) throws {
        let bindings = try WMConfig.defaults().bindings
        let touchQueue = DispatchQueue(label: Config.touchQueueLabel, qos: .userInteractive)
        let commandQueue = DispatchQueue(label: Config.dispatchQueueLabel, qos: .userInteractive)
        let monitor = TouchMonitor(logSubsystem: Config.windowLogSubsystem)
        // Bypass MultitouchSupport.framework so gesture dispatch runs headlessly without trackpad hardware.
        monitor.enableSyntheticDelivery()
        defer { monitor.stop() }

        let slowest = BenchmarkFixtures.gestureStreams.map { stream in
            Probe.medianMilliseconds(
                // Reset on `touchQueue` outside timing so each sample starts unlatched with clean contact state.
                prepare: { touchQueue.sync { monitor.resetRecognizer() } },
                {
                    // Wait for `commandQueue.async` so timing includes cross-queue dispatch, not just recognition.
                    let delivered = DispatchSemaphore(value: 0)
                    monitor.onGesture = { gesture, _ in
                        guard bindings.action(for: gesture) != nil else { return }
                        commandQueue.async {
                            delivered.signal()
                        }
                    }
                    touchQueue.async {
                        for frame in stream {
                            monitor.processFrame(frame)
                        }
                    }
                    XCTAssertEqual(delivered.wait(timeout: .now() + Config.gestureDispatchTimeout), .success, "Gesture stream must dispatch a bound command")
                }
            )
        }.max() ?? .infinity

        measurements.append(Measurement(
            name: PerformanceGate.windowManagerGestureDispatch.name,
            kind: .time,
            unit: "ms",
            value: slowest,
            summary: "Worst of 4-finger swipe and 5-finger pinch: recognize, bind lookup, and queue dispatch"
        ))
    }

    /// The time from a command to the last real window in its frame, through the same engine the
    /// app runs. Fails closed when helper windows cannot be reached.
    private func measureWindowTiling(into measurements: inout [Measurement]) throws {
        for count in PerformanceGate.windowTilingCounts {
            try withTiledHelper(count: count) { engine, display in
                // Zoom in leaves one window on screen; zoom out then gives every window a frame again.
                let median = Probe.medianMilliseconds(prepare: { _ = engine.performAndWait(.zoomIn) }, {
                    XCTAssertTrue(
                        Self.isTiled(engine.performAndWait(.zoomOut), count: count, display: display),
                        "Every window must be in its frame when the command returns"
                    )
                })
                measurements.append(Measurement(
                    name: PerformanceGate.windowTiling(count: count).name,
                    kind: .time,
                    unit: "ms",
                    value: median,
                    summary: "Zoom out to the last of \(count) real windows in its frame, read back"
                ))
            }
        }
    }

    /// Measures a full workspace switch hiding 10 real windows on workspace 1 and showing 10 real
    /// windows on an inactive row-1 workspace (`(0, 1)`), using two 10-window helpers so no single
    /// workspace has to tile 20 columns on narrower displays.
    private func measureWorkspaceSwitch(into measurements: inout [Measurement]) throws {
        let perSide = PerformanceGate.workspaceSwitchWindowsPerSide
        let total = perSide * 2
        let secondHelper = try WindowHelper(count: perSide)
        defer { secondHelper.stop() }
        try withTiledHelper(count: perSide, extraScope: [secondHelper.processID]) { engine, display in
            let targetWorkspace = Config.inactiveWorkspaceTarget
            _ = engine.performAndWait(.gotoWorkspace(targetWorkspace))
            // Register the second helper only after switching to row 1 so its windows open off-origin.
            engine.applicationChanged(WindowEngine.Application(processID: secondHelper.processID, isRegular: false))
            guard Self.isWorkspaceTiled(engine.snapshotAndWait(), visibleCount: perSide, totalCount: total, display: display) else {
                XCTFail("Expected \(perSide) visible and \(perSide) hidden windows before timing workspace switches")
                return
            }
            let median = Probe.medianMilliseconds(
                prepare: {
                    _ = engine.performAndWait(.gotoWorkspace(.origin))
                },
                {
                    let snapshot = engine.performAndWait(.gotoWorkspace(targetWorkspace))
                    XCTAssertTrue(
                        Self.isWorkspaceTiled(snapshot, visibleCount: perSide, totalCount: total, display: display),
                        "Every incoming window must land in its frame and every outgoing window must be hidden"
                    )
                }
            )
            measurements.append(Measurement(
                name: PerformanceGate.workspaceSwitch.name,
                kind: .time,
                unit: "ms",
                value: median,
                summary: "Workspace switch with \(perSide) real windows on each side, read back"
            ))
        }
    }

    /// Opens `count` helper windows, tiles them under an isolated engine, runs `body`, and tears
    /// both down cleanly.
    private func withTiledHelper(count: Int, extraScope: Set<pid_t> = [], _ body: (WindowEngine, Display) throws -> Void) throws {
        let display = try XCTUnwrap(Display.current(), "Timing windows needs a display")
        let helper = try WindowHelper(count: count)
        defer { helper.stop() }
        let engine = WindowEngine { _ in }
        engine.start(
            WindowEngine.Configuration(
                display: display,
                ownProcessID: ProcessInfo.processInfo.processIdentifier,
                scope: extraScope.union([helper.processID]),
                logSubsystem: Config.windowLogSubsystem
            ),
            applications: [WindowEngine.Application(processID: helper.processID, isRegular: false)]
        )
        // LIFO defer order restores and releases windows before the outer `defer` terminates the helper.
        defer { _ = engine.stopAndWait(timeout: Config.windowRestoreLimit) }
        guard Self.isTiled(engine.snapshotAndWait(), count: count, display: display) else {
            XCTFail("Cannot tile \(count) helper windows: unlock the screen and allow this terminal in Privacy & Security settings")
            return
        }
        try body(engine, display)
    }

    /// True when every one of `count` windows has the frame the model gives it.
    private static func isTiled(_ snapshot: WindowEngine.Snapshot, count: Int, display: Display) -> Bool {
        isWorkspaceTiled(snapshot, visibleCount: count, totalCount: count, display: display)
    }

    /// True when `totalCount` windows are managed, `visibleCount` sit in their model frames, and
    /// every remaining window rests at the display's hiding corner.
    private static func isWorkspaceTiled(
        _ snapshot: WindowEngine.Snapshot,
        visibleCount: Int,
        totalCount: Int,
        display: Display
    ) -> Bool {
        guard snapshot.windows.count == totalCount else { return false }
        var seenVisible = 0
        for window in snapshot.windows {
            guard let actual = window.actual else { return false }
            if let frame = window.frame {
                seenVisible += 1
                // Compare all four components within `Config.windowFrameTolerance` for backing-store rounding and AX clamping.
                let withinTolerance = zip([frame.x, frame.y, frame.width, frame.height], [actual.x, actual.y, actual.width, actual.height])
                    .allSatisfy { abs($0 - $1) <= Config.windowFrameTolerance }
                guard withinTolerance else { return false }
            } else {
                guard display.isHidden(actual, tolerance: Config.windowFrameTolerance) else { return false }
            }
        }
        return seenVisible == visibleCount
    }
}
