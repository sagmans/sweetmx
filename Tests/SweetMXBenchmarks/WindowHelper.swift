// Subprocess wrapper launching `wm-windows` so live-window benchmarks never touch user windows.

import Foundation
import XCTest

/// Runs the `wm-windows` development tool for a benchmark: plain windows in a process of their
/// own, so timing real windows never moves a window that holds someone's work.
struct WindowHelper {
    /// Subprocess protocol and timeout bounds keeping benchmark helper windows identifiable and short-lived.
    private enum Design {
        static let toolName = "wm-windows"
        /// What the tool prints when its windows are on the screen, followed by its process ID.
        static let readyPrefix = "ready "
        /// The tool ends by itself after this long, so a benchmark that dies cannot leave
        /// windows on the screen.
        static let lifetimeSeconds = 120
        static let startLimit: DispatchTimeInterval = .seconds(10)
    }

    /// Launch failures distinguishing a missing `wm-windows` binary from a readiness timeout.
    enum Failure: Error {
        case toolMissing(String)
        case notReady
    }

    /// PID reported by the helper's `ready` line, used as the engine's isolated process scope.
    let processID: pid_t
    /// Retained child handle so `stop()` can terminate and reap the helper cleanly.
    private let process: Process

    /// Returns when `count` windows are on the screen.
    init(count: Int) throws {
        // The tool is a dependency of this test target, so the build puts it beside the tests.
        let tool = Bundle(for: PerformanceGateTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent(Design.toolName)
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { throw Failure.toolMissing(tool.path) }
        let process = Process()
        let output = Pipe()
        process.executableURL = tool
        process.arguments = ["--count", String(count), "--lifetime", String(Design.lifetimeSeconds)]
        process.standardOutput = output
        try process.run()

        let ready = DispatchSemaphore(value: 0)
        let line = LineBox()
        output.fileHandleForReading.readabilityHandler = { handle in
            let text = String(data: handle.availableData, encoding: .utf8) ?? ""
            guard text.hasPrefix(Design.readyPrefix) else { return }
            line.set(text)
            ready.signal()
        }
        // Clear the callback before returning so the pipe neither retains the closure nor fires again.
        defer { output.fileHandleForReading.readabilityHandler = nil }
        guard ready.wait(timeout: .now() + Design.startLimit) == .success,
              let processID = pid_t(line.value.dropFirst(Design.readyPrefix.count).trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            // Terminate an unresponsive helper immediately so timed-out runs never leave orphan windows.
            process.terminate()
            throw Failure.notReady
        }
        self.process = process
        self.processID = processID
    }

    /// Terminates the helper and waits for exit so its windows are gone before the next benchmark starts.
    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    /// Thread-safe handoff for the `ready` line from the pipe's background readability queue to the caller.
    private final class LineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""

        var value: String {
            lock.withLock { text }
        }

        func set(_ text: String) {
            lock.withLock { self.text = text }
        }
    }
}
