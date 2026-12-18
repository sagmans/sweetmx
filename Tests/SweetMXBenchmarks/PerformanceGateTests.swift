// XCTest entry point running all performance benchmarks sequentially against `benchmarks/baseline.json`.

import Foundation
import XCTest

/// The performance regression gate: orchestrates launcher and window-manager measurers sequentially
/// and fails when any metric passes its committed limit in `benchmarks/baseline.json`.
///
/// One test runs all benchmarks in sequence because they read process-wide counters (heap, CPU) that
/// parallel or interleaved tests would corrupt. Kept named `PerformanceGateTests` because
/// `WindowHelper` locates `wm-windows` via `Bundle(for: PerformanceGateTests.self)`.
@MainActor
final class PerformanceGateTests: XCTestCase {
    /// Environment flags controlling opt-in execution, baseline recording, binary path, and live-window mode.
    private enum Environment {
        /// Set by `make benchmark`; without it the test skips, so `swift test` stays a functional run.
        static let enabled = "SWEETMX_BENCHMARK"
        /// Set by `make benchmark-baseline` to rewrite the committed limits from this run: `1` for every
        /// metric, or a comma-separated list of metric names to rewrite only those.
        static let record = "SWEETMX_BENCHMARK_RECORD"
        static let recordSeparator: Character = ","
        /// Release binary whose size is gated; `make benchmark` passes the path it just built.
        static let binary = "SWEETMX_BENCHMARK_BINARY"
        /// Where this run's raw numbers go, for comparing runs or charting them.
        static let results = "SWEETMX_BENCHMARK_RESULTS"
        /// Set by `make benchmark-windows`: also time real windows. Off in the push gate, which
        /// must pass with the screen locked, where no window can be reached.
        static let windows = "SWEETMX_BENCHMARK_WINDOWS"
        static let on = "1"
    }

    /// Repository-relative paths anchored to `#filePath` so runs succeed from any working directory.
    private enum Paths {
        static let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        static let baselineURL = packageRoot.appendingPathComponent("benchmarks/baseline.json")
        static let defaultResultsURL = packageRoot.appendingPathComponent(".build/benchmark/results.json")
        /// Prefix of the temporary sandbox folder; tear-down removes only a folder that carries it.
        static let sandboxPrefix = "sweetmx-benchmark-"
        static let applicationsFolder = "Applications"
    }

    /// Per-run isolated temporary filesystem rebuilt in `setUp` and deleted in `tearDown`.
    private var sandbox: SandboxFileSystem!

    /// Skips cleanly unless `make benchmark` opts in, keeping regular `swift test` runs fast and deterministic.
    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(ProcessInfo.processInfo.environment[Environment.enabled] == Environment.on, "Run with `make benchmark`")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(Paths.sandboxPrefix + UUID().uuidString, isDirectory: true)
        sandbox = SandboxFileSystem(root: root)
        try FileManager.default.createDirectory(at: sandbox.applicationSupport, withIntermediateDirectories: true)
        try BenchmarkFixtures.writeApplications(into: sandbox.home.appendingPathComponent(Paths.applicationsFolder, isDirectory: true))
    }

    override func tearDown() async throws {
        // Only the folder this test created, named with a fresh UUID, is removed.
        if let sandbox, sandbox.root.lastPathComponent.hasPrefix(Paths.sandboxPrefix) {
            do {
                try FileManager.default.removeItem(at: sandbox.root)
            } catch {
                // Not a gate failure: the numbers are valid, and the OS clears temporary folders. Reported
                // so a leak across many runs is visible.
                emit("Could not remove benchmark sandbox \(sandbox.root.path): \(error)")
            }
        }
        sandbox = nil
        try await super.tearDown()
    }

    func testPerformanceStaysWithinBaseline() throws {
        let environment = ProcessInfo.processInfo.environment
        let timesWindows = environment[Environment.windows] == Environment.on

        var measurements: [Measurement] = []
        measurements += try LauncherBenchmarks(
            sandbox: sandbox,
            binaryPath: environment[Environment.binary],
            binaryEnvName: Environment.binary
        ).run()
        measurements += try WindowManagerBenchmarks().run(includeLiveWindows: timesWindows)

        let resultsURL = environment[Environment.results].map(URL.init(fileURLWithPath:)) ?? Paths.defaultResultsURL
        try writeResults(measurements, to: resultsURL)

        if let request = environment[Environment.record] {
            try recordBaseline(request, measurements: measurements)
            return
        }

        let baseline = try JSONDecoder().decode(BaselineFile.self, from: Data(contentsOf: Paths.baselineURL))
        emit("Baseline host: \(baseline.host), recorded \(baseline.recordedAt); this host: \(BenchmarkHost.describe())")
        emit(PerformanceGate.report(measurements, baseline: baseline))
        for measurement in measurements {
            let outcome = PerformanceGate.evaluate(measurement, against: baseline)
            let detail = if outcome == .missingBaseline, PerformanceGate.liveMetricNames.contains(measurement.name) {
                "Missing baseline for \(measurement.name) (measured \(measurement.value) \(measurement.unit) vs \(PerformanceGate.limit(for: measurement)) \(measurement.unit) budget); record on an unlocked Mac with `make benchmark-baseline METRICS=\(measurement.name) WINDOWS=1`"
            } else {
                "\(measurement.name) = \(measurement.value) \(measurement.unit): \(measurement.summary)"
            }
            XCTAssertEqual(outcome, .pass, detail)
        }
        // A metric dropped from the suite must also leave the baseline, so the gate never looks wider than it is.
        // Live metrics are exempt only when real-window timing was not requested.
        let measured = Set(measurements.map(\.name)).union(timesWindows ? [] : PerformanceGate.liveMetricNames)
        XCTAssertEqual(Set(baseline.metrics.keys).subtracting(measured), [], "Baseline lists metrics this run did not measure")
    }

    // MARK: - Output

    /// Writes the baseline for the metrics `request` names, keeping every other committed entry.
    private func recordBaseline(_ request: String, measurements: [Measurement]) throws {
        let measured = Set(measurements.map(\.name))
        let scope: PerformanceGate.RecordScope
        if request == Environment.on {
            scope = .all
        } else {
            let names = Set(request.split(separator: Environment.recordSeparator).map { $0.trimmingCharacters(in: .whitespaces) })
            let unknown = names.subtracting(measured)
            guard unknown.isEmpty else {
                XCTFail("Cannot record unknown metrics: \(unknown.sorted().joined(separator: ", "))")
                return
            }
            scope = .only(names)
        }
        let existing = try? JSONDecoder().decode(BaselineFile.self, from: Data(contentsOf: Paths.baselineURL))
        if scope != .all, existing == nil {
            XCTFail("No readable baseline to merge into; record every metric with SWEETMX_BENCHMARK_RECORD=1")
            return
        }
        let file = PerformanceGate.record(measurements, scope: scope, over: existing, host: BenchmarkHost.describe())
        try BaselineFile.encoder().encode(file).write(to: Paths.baselineURL, options: .atomic)
        emit("Recorded \(scope == .all ? "all" : "selected") metrics to benchmarks/baseline.json on \(file.host)")
        emit(PerformanceGate.report(measurements, baseline: file))
    }

    /// Writes raw measurements atomically so an interrupted run never corrupts the prior results file.
    private func writeResults(_ measurements: [Measurement], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try BaselineFile.encoder().encode(measurements).write(to: url, options: .atomic)
    }

    /// Standard error, so the table shows in the make output next to XCTest's own lines.
    private func emit(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}
