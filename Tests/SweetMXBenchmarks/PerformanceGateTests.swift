@testable import SweetMX
import WMCore
@testable import WMPlatform
import XCTest

/// The performance regression gate: measures every hot path the user waits on and every resource the
/// app holds while idle, then fails when any metric passes its committed limit.
///
/// One test runs all benchmarks in sequence, because they read process-wide counters (heap, CPU) that
/// parallel or interleaved tests would corrupt. It runs only through `make benchmark`, which builds with
/// optimizations; debug numbers say nothing about the shipped app.
@MainActor
final class PerformanceGateTests: XCTestCase {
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

    private enum BenchmarkError: Error {
        case indexPersistenceTimedOut
    }

    /// A stalled cache write must fail the benchmark before it samples or records process-wide heap.
    private static let persistenceTimeout: DispatchTimeInterval = .seconds(10)

    /// Typed as the launcher receives them: one search per keystroke, ending with one query that
    /// matches nothing, which is the most expensive search because every candidate is checked in full.
    private static let appQueries = ["visual studio code", "term", "spotify music", "zzqx"]
    private static let clipQueries = ["deploy server", "timeout cache", "zzqx"]
    /// Recents shown first on an empty query; the store keeps up to 50, the panel shows a handful.
    private static let recentCount = 10
    /// Long enough that two or more poll ticks land inside it even with the timers' tolerance.
    private static let idleWindowSeconds = 4.0
    /// The hidden-panel poll is designed for two reads per second; a small margin covers timer
    /// coalescing, while a third read per second (a second timer, a faster pace) fails.
    private static let idlePollCeiling = 2.2
    /// Idle CPU budget: 0.1% of one core. Measured runs sit near 0.2-0.35 ms/s, and the whole-process
    /// reading jitters by about that much, so a factor of the baseline would flake; a fixed budget
    /// still fails on a busy loop or a timer firing many times a second.
    private static let idleCPUCeiling = 1.0

    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let baselineURL = packageRoot.appendingPathComponent("benchmarks/baseline.json")
    private static let defaultResultsURL = packageRoot.appendingPathComponent(".build/benchmark/results.json")
    /// Prefix of the temporary sandbox folder; tear-down removes only a folder that carries it.
    private static let sandboxPrefix = "sweetmx-benchmark-"

    private var sandbox: SandboxFileSystem!
    private var measurements: [Measurement] = []

    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(ProcessInfo.processInfo.environment[Environment.enabled] == Environment.on, "Run with `make benchmark`")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(Self.sandboxPrefix + UUID().uuidString, isDirectory: true)
        sandbox = SandboxFileSystem(root: root)
        try FileManager.default.createDirectory(at: sandbox.applicationSupport, withIntermediateDirectories: true)
        try BenchmarkFixtures.writeApplications(into: sandbox.home.appendingPathComponent("Applications", isDirectory: true))
        measurements = []
    }

    override func tearDown() async throws {
        // Only the folder this test created, named with a fresh UUID, is removed.
        if let sandbox, sandbox.root.lastPathComponent.hasPrefix(Self.sandboxPrefix) {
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
        try measureApplicationIndex()
        try measureApplicationSearch()
        try measureClipboardHistory()
        try measureClipboardSearch()
        try measureStartup()
        measureIdleCost()
        try measureBinarySize()
        measureWindowManagerModel()
        try measureGestureDispatch()

        let environment = ProcessInfo.processInfo.environment
        let timesWindows = environment[Environment.windows] == Environment.on
        if timesWindows {
            try measureWindowTiling()
            try measureWorkspaceSwitch()
        }
        try writeResults(to: environment[Environment.results].map(URL.init(fileURLWithPath:)) ?? Self.defaultResultsURL)

        if let request = environment[Environment.record] {
            try recordBaseline(request)
            return
        }

        let baseline = try JSONDecoder().decode(BaselineFile.self, from: Data(contentsOf: Self.baselineURL))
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
        // Metrics that need real windows are the one exception, and only in a run that was not
        // asked to time windows.
        let measured = Set(measurements.map(\.name)).union(timesWindows ? [] : PerformanceGate.liveMetricNames)
        XCTAssertEqual(Set(baseline.metrics.keys).subtracting(measured), [], "Baseline lists metrics this run did not measure")
    }

    // MARK: - Benchmarks

    /// Folder scan at launch and after installs. Real disk, real bundle checks.
    private func measureApplicationIndex() throws {
        let indexer = ApplicationIndexer(fileSystem: sandbox, scanSynchronously: true)
        XCTAssertEqual(indexer.allApplications.count, BenchmarkFixtures.applicationCount, "Fixture apps must all be indexed")
        add(PerformanceGate.appIndexScan.name, .time, "ms", Probe.medianMilliseconds(warmup: 1, samples: 7) { indexer.scanForApplications() },
            "Full rescan of \(BenchmarkFixtures.applicationCount) app bundles on disk")

        // Cache encoding from the timed scans also allocates on the process heap.
        guard indexer.waitForPendingPersistence(until: .now() + Self.persistenceTimeout) == .success else {
            throw BenchmarkError.indexPersistenceTimedOut
        }
        let retained = Probe.retainedKibibytes { ApplicationIndexer(fileSystem: sandbox, scanSynchronously: false) }
        XCTAssertEqual(retained.value.allApplications.count, BenchmarkFixtures.applicationCount, "Index cache must load at launch")
        add("app_index_retained_kib", .memory, "KiB", retained.kibibytes, "Heap held by the index loaded from its cache")
    }

    /// The launcher's main loop: a search and a row build per keystroke.
    private func measureApplicationSearch() throws {
        let indexer = ApplicationIndexer(fileSystem: sandbox, scanSynchronously: false)
        let service = SearchService(indexer: indexer)
        let keystrokes = Self.appQueries.flatMap(BenchmarkFixtures.keystrokes(of:))
        XCTAssertFalse(service.search("visual studio code").isEmpty, "Typed query must match fixture apps")

        let typing = Probe.medianMilliseconds {
            service.resetCache()
            for query in keystrokes {
                _ = AppRowBuilder.rows(from: service.search(query))
            }
        }
        add("app_search_typing_ms", .time, "ms", typing, "\(keystrokes.count) keystrokes over \(BenchmarkFixtures.applicationCount) apps, search and rows")

        let snapshot = service.applicationSnapshot()
        let recents = Array(snapshot.applications.prefix(Self.recentCount).map(\.bundlePath))
        let empty = Probe.medianMilliseconds {
            _ = AlphabeticalAppRows(applications: snapshot.applications, revision: snapshot.revision).ordered(recentPaths: recents)
        }
        add("app_empty_query_rows_ms", .time, "ms", empty, "Alphabetical rows with recents first, on first panel show")
    }

    /// History persistence: each copy schedules a save, and launch loads the archive.
    private func measureClipboardHistory() throws {
        let clips = BenchmarkFixtures.clips()
        let folder = sandbox.applicationSupport.appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let archive = folder.appendingPathComponent("clipboard_history.json")
        let images = ClipboardImageStore(directory: folder.appendingPathComponent(ClipboardImageStore.directoryName, isDirectory: true), fileSystem: sandbox)

        let save = try Probe.medianMilliseconds {
            try sandbox.writePrivateFile(ClipboardHistoryArchive.encode(clips), to: archive)
        }
        add("history_save_ms", .time, "ms", save, "Encode and write \(clips.count) clips")

        var loadedCount = 0
        let load = try Probe.medianMilliseconds {
            let data = try sandbox.readPrivateFile(at: archive, maximumBytes: ClipboardHistoryLimits.archiveReadLimit) ?? Data()
            loadedCount = try ClipboardHistoryArchive.restore(ClipboardHistoryArchive.decode(data), images: images).items.count
        }
        XCTAssertEqual(loadedCount, clips.count, "Every saved clip must load back")
        add("history_load_ms", .time, "ms", load, "Read, decode and restore \(clips.count) clips")

        let size = try XCTUnwrap(Probe.fileKibibytes(at: archive), "Archive must exist after a save")
        add("history_archive_kib", .size, "KiB", size, "On-disk archive for a full history")
    }

    /// Clipboard mode's per-keystroke cost, warm (fold cache filled) and cold (first search after launch).
    private func measureClipboardSearch() throws {
        let clips = BenchmarkFixtures.clips()
        let keystrokes = Self.clipQueries.flatMap(BenchmarkFixtures.keystrokes(of:))
        let kinds = ClipKindCache()
        let warmIndex = ClipSearchIndex()
        XCTAssertFalse(warmIndex.search("deploy", in: clips) { false }.isEmpty, "Typed query must match fixture clips")

        let typing = Probe.medianMilliseconds {
            for query in keystrokes {
                let matches = warmIndex.search(query, in: clips) { false }
                _ = ClipRowBuilder.rows(for: matches, query: query, kinds: kinds)
            }
        }
        add("clip_search_typing_ms", .time, "ms", typing, "\(keystrokes.count) keystrokes over \(clips.count) clips, search and rows")

        let cold = Probe.medianMilliseconds { _ = ClipSearchIndex().search("deploy", in: clips) { false } }
        add("clip_search_cold_ms", .time, "ms", cold, "First search: folds every clip, including large ones")

        let retained = Probe.retainedKibibytes { () -> ClipSearchIndex in
            let index = ClipSearchIndex()
            _ = index.search("deploy", in: clips) { false }
            return index
        }
        add("clip_search_retained_kib", .memory, "KiB", retained.kibibytes, "Fold cache held after one search of a full history")
    }

    /// Service setup before the first panel can show: index cache, history load, first rows.
    private func measureStartup() throws {
        let pasteboard = CountingPasteboard()
        let startup = Probe.medianMilliseconds(warmup: 1, samples: 7) {
            let indexer = ApplicationIndexer(fileSystem: sandbox, scanSynchronously: false)
            let service = SearchService(indexer: indexer)
            let manager = ClipboardManager(pasteboard: pasteboard, fileSystem: sandbox, loadSynchronously: true, frontmostBundleID: { nil }, ownBundleID: nil)
            let snapshot = service.applicationSnapshot()
            _ = AlphabeticalAppRows(applications: snapshot.applications, revision: snapshot.revision).ordered(recentPaths: [])
            _ = manager.getHistory()
        }
        add("startup_services_ms", .time, "ms", startup, "Index cache, history load and first app rows, as at launch")
    }

    /// What the app costs while nobody uses it, which is nearly all day.
    private func measureIdleCost() {
        let pasteboard = CountingPasteboard()
        let manager = ClipboardManager(pasteboard: pasteboard, fileSystem: sandbox, loadSynchronously: true, frontmostBundleID: { nil }, ownBundleID: nil)
        let readsAtStart = pasteboard.changeCountReads
        let cpuAtStart = Probe.processCPUMilliseconds()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: Self.idleWindowSeconds))
        let cpu = Probe.processCPUMilliseconds() - cpuAtStart
        let polls = Double(pasteboard.changeCountReads - readsAtStart)
        withExtendedLifetime(manager) {}
        addRate("idle_clipboard_polls_per_s", "1/s", polls / Self.idleWindowSeconds, ceiling: Self.idlePollCeiling, "Clipboard checks per second with the panel hidden")
        addRate("idle_cpu_ms_per_s", "ms/s", cpu / Self.idleWindowSeconds, ceiling: Self.idleCPUCeiling, "Process CPU per second of idle, with monitoring on")
    }

    /// Disk and launch cost of the shipped executable.
    private func measureBinarySize() throws {
        guard let path = ProcessInfo.processInfo.environment[Environment.binary] else {
            XCTFail("\(Environment.binary) is not set; run through `make benchmark`")
            return
        }
        let size = try XCTUnwrap(Probe.fileKibibytes(at: URL(fileURLWithPath: path)), "Release binary missing at \(path)")
        add("app_binary_kib", .size, "KiB", size, "Release executable size")
    }

    // MARK: - Output

    /// Writes the baseline for the metrics `request` names, keeping every other committed entry.
    private func recordBaseline(_ request: String) throws {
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
        let existing = try? JSONDecoder().decode(BaselineFile.self, from: Data(contentsOf: Self.baselineURL))
        if scope != .all, existing == nil {
            XCTFail("No readable baseline to merge into; record every metric with SWEETMX_BENCHMARK_RECORD=1")
            return
        }
        let file = PerformanceGate.record(measurements, scope: scope, over: existing, host: BenchmarkHost.describe())
        try BaselineFile.encoder().encode(file).write(to: Self.baselineURL, options: .atomic)
        emit("Recorded \(scope == .all ? "all" : "selected") metrics to benchmarks/baseline.json on \(file.host)")
        emit(PerformanceGate.report(measurements, baseline: file))
    }

    /// One step of the window manager: an input through `reduce`, then the frames of the result.
    /// The metric is the slowest of several inputs, so no kind of input can hide behind a fast one.
    private func measureWindowManagerModel() {
        let state = BenchmarkFixtures.windowManagerState()
        XCTAssertEqual(Presentation(of: state).frames.count, BenchmarkFixtures.windowManagerWindowCount, "Every fixture window must be on screen")
        let slowest = BenchmarkFixtures.windowManagerInputs.map { input in
            Probe.medianMilliseconds {
                let next = reduce(state, input).state
                _ = layout(next.currentWorkspace, screenRect: next.screen, gaps: next.gaps)
            }
        }.max() ?? .infinity
        add(PerformanceGate.windowManagerStep.name, .time, "ms", slowest,
            "Slowest of \(BenchmarkFixtures.windowManagerInputs.count) inputs: reduce plus layout, \(BenchmarkFixtures.windowManagerWindowCount) windows")
    }

    /// Times touch frame recognition through `TouchMonitor`, binding lookup in `BindingTable`, and
    /// cross-queue command dispatch, gating well under the 50 ms finger-lift-to-command budget.
    private func measureGestureDispatch() throws {
        let bindings = try WMConfig.defaults().bindings
        let touchQueue = DispatchQueue(label: "com.sagmans.sweetmx.benchmark.touch-source", qos: .userInteractive)
        let commandQueue = DispatchQueue(label: "com.sagmans.sweetmx.benchmark.gesture-dispatch", qos: .userInteractive)
        let monitor = TouchMonitor(spec: .system, logSubsystem: Self.windowLogSubsystem)
        monitor.enableSyntheticDelivery()
        defer { monitor.stop() }

        let slowest = BenchmarkFixtures.gestureStreams.map { stream in
            Probe.medianMilliseconds(
                prepare: { touchQueue.sync { monitor.resetRecognizer() } },
                {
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
                    XCTAssertEqual(delivered.wait(timeout: .now() + Self.gestureDispatchTimeout), .success, "Gesture stream must dispatch a bound command")
                }
            )
        }.max() ?? .infinity

        add(
            PerformanceGate.windowManagerGestureDispatch.name,
            .time,
            "ms",
            slowest,
            "Worst of 4-finger swipe and 5-finger pinch: recognize, bind lookup, and queue dispatch"
        )
    }

    /// The time from a command to the last real window in its frame, through the same engine the
    /// app runs. The windows belong to a helper process, so no window of the user is moved.
    ///
    /// It fails, and never skips, when the windows cannot be reached: a number that was not
    /// measured must not look like a pass.
    private func measureWindowTiling() throws {
        for count in PerformanceGate.windowTilingCounts {
            try withTiledHelper(count: count) { engine, display in
                // Zoom in leaves one window on the screen; zoom out then gives every window a frame
                // again, which is the most work one command can ask of real windows.
                let median = Probe.medianMilliseconds(prepare: { _ = engine.performAndWait(.zoomIn) }, {
                    XCTAssertTrue(Self.isTiled(engine.performAndWait(.zoomOut), count: count, display: display),
                                  "Every window must be in its frame when the command returns")
                })
                add(PerformanceGate.windowTiling(count: count).name, .time, "ms", median,
                    "Zoom out to the last of \(count) real windows in its frame, read back")
            }
        }
    }

    /// Measures a full workspace switch hiding 10 real windows on workspace 1 and showing 10 real
    /// windows on an inactive row-1 workspace (`A` at `(0, 1)`), verifying every incoming window
    /// lands in its model frame and every outgoing window moves to the hiding corner. Uses two
    /// 10-window helpers so no single workspace ever has to tile 20 horizontal columns on narrower
    /// displays, and row 1 stays inactive at startup even on multi-monitor Macs.
    private func measureWorkspaceSwitch() throws {
        let perSide = PerformanceGate.workspaceSwitchWindowsPerSide
        let total = perSide * 2
        let secondHelper = try WindowHelper(count: perSide)
        defer { secondHelper.stop() }
        try withTiledHelper(count: perSide, extraScope: [secondHelper.processID]) { engine, display in
            // Row 1 is always inactive at startup regardless of how many monitors occupy row 0.
            let targetWorkspace = Coord(x: 0, y: 1)
            _ = engine.performAndWait(.gotoWorkspace(targetWorkspace))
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
            add(
                PerformanceGate.workspaceSwitch.name,
                .time,
                "ms",
                median,
                "Workspace switch with \(perSide) real windows on each side, read back"
            )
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
            WindowEngine.Configuration(display: display, ownProcessID: ProcessInfo.processInfo.processIdentifier,
                                       scope: extraScope.union([helper.processID]), logSubsystem: Self.windowLogSubsystem),
            applications: [WindowEngine.Application(processID: helper.processID, isRegular: false)]
        )
        defer { _ = engine.stopAndWait(timeout: Self.windowRestoreLimit) }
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
                let withinTolerance = zip([frame.x, frame.y, frame.width, frame.height], [actual.x, actual.y, actual.width, actual.height])
                    .allSatisfy { abs($0 - $1) <= windowFrameTolerance }
                guard withinTolerance else { return false }
            } else {
                guard display.isHidden(actual, tolerance: windowFrameTolerance) else { return false }
            }
        }
        return seenVisible == visibleCount
    }

    /// The acceptance bar of the tiling step: a real frame within 2 points of the model's.
    private static let windowFrameTolerance = 2.0
    /// The helper's own log lines group with the app's.
    private static let windowLogSubsystem = "com.sagmans.sweetmx.benchmark"
    private static let windowRestoreLimit: DispatchTimeInterval = .seconds(5)
    private static let gestureDispatchTimeout: DispatchTimeInterval = .seconds(1)

    private func add(_ name: String, _ kind: MetricKind, _ unit: String, _ value: Double, _ summary: String) {
        measurements.append(Measurement(name: name, kind: kind, unit: unit, value: value, summary: summary))
    }

    private func addRate(_ name: String, _ unit: String, _ value: Double, ceiling: Double, _ summary: String) {
        measurements.append(Measurement(rate: name, unit: unit, value: value, ceiling: ceiling, summary: summary))
    }

    private func writeResults(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try BaselineFile.encoder().encode(measurements).write(to: url, options: .atomic)
    }

    /// Standard error, so the table shows in the make output next to XCTest's own lines.
    private func emit(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}
