// Benchmark measurement primitives, baseline schema, and regression-gate tolerance policy.

import Darwin
import Foundation

/// How a metric is read, so the gate picks a tolerance that matches its noise: wall time on a desktop
/// moves with load, heap and file sizes barely move, and a rate has a fixed design ceiling.
enum MetricKind: String, Codable {
    /// Wall-clock latency metrics gated with wider slack for desktop scheduling jitter.
    case time
    /// Retained malloc-heap metrics gated tightly against allocator rounding.
    case memory
    /// Deterministic on-disk binary or archive size metrics.
    case size
    /// Continuous cost rates governed by an explicit design ceiling rather than a baseline multiplier.
    case rate
}

/// One measured number. Every metric is a cost, so lower is always better and only a rise fails.
struct Measurement: Codable, Equatable {
    let name: String
    let kind: MetricKind
    let unit: String
    let value: Double
    let summary: String
    /// The design limit of a `.rate` metric, carried with the number so a rate can never be recorded
    /// without one (which would leave it zero headroom). Nil for every other kind.
    let ceiling: Double?

    /// Records a `.time`, `.memory`, or `.size` cost; traps on `.rate` so rate metrics always carry a ceiling.
    init(name: String, kind: MetricKind, unit: String, value: Double, summary: String) {
        precondition(kind != .rate, "A rate needs a ceiling; use init(rate:)")
        self.name = name
        self.kind = kind
        self.unit = unit
        self.value = value
        self.summary = summary
        ceiling = nil
    }

    /// Records a `.rate` cost paired with its explicit design `ceiling`.
    init(rate name: String, unit: String, value: Double, ceiling: Double, summary: String) {
        self.name = name
        kind = .rate
        self.unit = unit
        self.value = value
        self.summary = summary
        self.ceiling = ceiling
    }
}

/// The committed bar for one metric. `limit` is what fails a push; `baseline` is the value it was
/// derived from, kept so a reader can see how much headroom the limit leaves.
struct BaselineEntry: Codable, Equatable {
    let kind: MetricKind
    let unit: String
    let baseline: Double
    let limit: Double
    let summary: String
}

/// `benchmarks/baseline.json`. The host is recorded because wall-time limits only hold on comparable
/// hardware; a gate failure on another Mac should be read against it before anything else.
struct BaselineFile: Codable {
    let host: String
    let recordedAt: String
    let metrics: [String: BaselineEntry]

    /// Sorted keys and indentation, so the committed file diffs line by line between recordings.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

/// Measurement primitives. All of them read process-wide counters, so benchmarks run one at a time
/// on the main actor and never overlap.
enum Probe {
    /// Untimed passes before sampling, so first-touch costs (page faults, lazy caches, dyld binding)
    /// do not land in the samples. The app pays those once per launch, not per keystroke.
    static let warmupPasses = 3
    /// Odd, so the median is one real sample. Enough that one preempted pass cannot move the median.
    static let samplePasses = 15
    static let bytesPerKibibyte = 1024.0

    private static let millisecondsPerSecond = 1000.0
    private static let microsecondsPerMillisecond = 1000.0
    private static let attosecondsPerMillisecond = 1e15

    /// Median wall time of `work` in milliseconds. Wall time, not CPU time, because the user waits on
    /// wall time; the median rejects a preempted pass that a mean would absorb. A throw ends the
    /// measurement at once, so a failing pass never counts as a fast one. `prepare` runs before
    /// each pass and is not timed, for work that must be undone between passes.
    static func medianMilliseconds(
        warmup: Int = warmupPasses, samples: Int = samplePasses, prepare: () -> Void = {}, _ work: () throws -> Void
    ) rethrows -> Double {
        for _ in 0 ..< warmup {
            prepare()
            try work()
        }
        let clock = ContinuousClock()
        var durations: [Double] = []
        durations.reserveCapacity(samples)
        for _ in 0 ..< samples {
            prepare()
            let start = clock.now
            // Drain temporary Foundation/AppKit allocations inside each pass so they never spill into later samples.
            try autoreleasepool { try work() }
            let parts = (clock.now - start).components
            durations.append(Double(parts.seconds) * millisecondsPerSecond + Double(parts.attoseconds) / attosecondsPerMillisecond)
        }
        durations.sort()
        return durations[durations.count / 2]
    }

    /// Bytes of malloc heap in use across all zones. Retained structures (indexes, fold caches, loaded
    /// history) are what keeps the app's resident memory up between uses, so this is the RAM metric.
    static func heapBytesInUse() -> Double {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Double(stats.size_in_use)
    }

    /// Heap growth that outlives `build`, in KiB. The result is kept alive until the second reading,
    /// so the delta is what the structure costs to hold, not what was allocated and freed on the way.
    static func retainedKibibytes<T>(_ build: () -> T) -> (value: T, kibibytes: Double) {
        let before = autoreleasepool { heapBytesInUse() }
        let value = autoreleasepool { build() }
        let after = autoreleasepool { heapBytesInUse() }
        return (value, max(0, after - before) / bytesPerKibibyte)
    }

    /// User plus system CPU time of this process in milliseconds, for idle-cost readings.
    static func processCPUMilliseconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func milliseconds(_ time: timeval) -> Double {
            Double(time.tv_sec) * millisecondsPerSecond + Double(time.tv_usec) / microsecondsPerMillisecond
        }
        return milliseconds(usage.ru_utime) + milliseconds(usage.ru_stime)
    }

    /// Size of a file in KiB, or nil when it is missing, so a gate never compares against zero.
    static func fileKibibytes(at url: URL) -> Double? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return Double(size) / bytesPerKibibyte
    }
}

/// The Mac a run happened on: model identifier (such as Mac15,8) and core count. Enough to tell two
/// benchmark hosts apart without recording anything that identifies the person.
enum BenchmarkHost {
    private static let modelKey = "hw.model"
    private static let unknownModel = "unknown Mac"

    /// Returns `<hw.model>, <active cores> cores` without recording user-identifying host data.
    static func describe() -> String {
        var size = 0
        var model: [UInt8] = []
        if sysctlbyname(modelKey, nil, &size, nil, 0) == 0, size > 0 {
            model = [UInt8](repeating: 0, count: size)
            if sysctlbyname(modelKey, &model, &size, nil, 0) != 0 {
                model = []
            }
        }
        let modelName = String(bytes: model.prefix { $0 != 0 }, encoding: .utf8) ?? ""
        return "\(modelName.isEmpty ? unknownModel : modelName), \(ProcessInfo.processInfo.activeProcessorCount) cores"
    }
}

/// Applies the committed limits and records new ones. Kept apart from the benchmarks so the policy
/// (how much slower is a regression) has one owner.
enum PerformanceGate {
    /// The full scan has a fixed latency budget, including after a baseline recording.
    static let appIndexScan = (name: "app_index_scan_ms", limitMilliseconds: 200.0)
    /// One step of the window manager model must cost far less than moving one real window, so
    /// the model is never what the user waits for. The budget is fixed by the window manager plan.
    static let windowManagerStep = (name: "wm_reduce_layout_ms", limitMilliseconds: 1.0)
    /// End-to-end gesture recognition, binding lookup, and command dispatch before window moves.
    /// The window manager plan sets a 50 ms budget from finger lift to command dispatch.
    static let windowManagerGestureDispatch = (name: "wm_gesture_dispatch_ms", limitMilliseconds: 50.0)
    /// The slowest move and resize of one window that the window speed spike measured on the
    /// reference Mac, and the room the window manager plan gives a whole command on top of it.
    private static let slowestWindowFrameMilliseconds = 5.19
    private static let windowCommandRoomMilliseconds = 20.0
    /// From a command to the last real window in its frame. The budget is what the spike says the
    /// windows alone can cost, plus the plan's room; the engine may use the room and no more.
    static func windowTiling(count: Int) -> (name: String, limitMilliseconds: Double) {
        ("wm_tile_\(count)_windows_ms", slowestWindowFrameMilliseconds * Double(count) + windowCommandRoomMilliseconds)
    }

    /// The window counts the tiling time is gated for: a common desk, and a full one.
    static let windowTilingCounts = [3, 10]
    /// Number of windows on each workspace during the workspace-switch benchmark (10 hidden + 10 shown).
    static let workspaceSwitchWindowsPerSide = 10
    /// Workspace switch hides `workspaceSwitchWindowsPerSide` windows and reveals the same count.
    static let workspaceSwitch = (
        name: "wm_workspace_switch_\(workspaceSwitchWindowsPerSide)_windows_ms",
        limitMilliseconds: slowestWindowFrameMilliseconds * Double(workspaceSwitchWindowsPerSide * 2) + windowCommandRoomMilliseconds
    )
    /// Metrics that need real windows, so only `make benchmark-windows` measures them. A run
    /// without them is still complete; see `PerformanceGateTests.measureWindowTiling`.
    static let liveMetricNames = Set(windowTilingCounts.map { windowTiling(count: $0).name } + [workspaceSwitch.name])
    /// Metrics whose limit is a design budget, not a factor of what one recording measured.
    private static let fixedTimeBudgets = [appIndexScan, windowManagerStep, windowManagerGestureDispatch, workspaceSwitch] + windowTilingCounts.map(windowTiling)

    /// Wall time on a shared desktop varies by tens of percent run to run; 1.5x stays clear of that
    /// noise while still catching an accidental quadratic path or a lost cache.
    private static let timeFactor = 1.5
    /// Absolute floor for sub-millisecond metrics, where scheduler jitter alone exceeds 50%.
    private static let timeSlackMilliseconds = 0.25
    /// Heap readings move only with allocator rounding and background framework work.
    private static let memoryFactor = 1.25
    private static let memorySlackKibibytes = 128.0
    /// Binary and archive sizes are deterministic for a given toolchain; 10% leaves room for a
    /// compiler update while flagging a new dependency or an unbounded format change.
    private static let sizeFactor = 1.10
    private static let sizeSlackKibibytes = 16.0
    /// Limits are stored to three decimals so the committed file stays readable and diffs stay small.
    private static let roundingScale = 1000.0
    /// Column widths of the report table; the name column fits the longest metric name.
    private static let nameColumnWidth = 36
    private static let numberColumnWidth = 13

    enum Outcome: Equatable {
        /// Measurement stayed at or below the committed limit.
        case pass
        /// Measurement exceeded the committed limit and must fail the gate.
        case regression
        /// Metric has no committed baseline entry yet.
        case missingBaseline
    }

    /// Which metrics a recording rewrites: all of them, or only the named ones, so adding one metric
    /// does not quietly move the limits of all the others to this run's noise.
    enum RecordScope: Equatable {
        /// Rewrites every measured metric in the baseline file.
        case all
        /// Rewrites only the named subset, preserving all other committed entries verbatim.
        case only(Set<String>)
    }

    /// Computes the upper limit for `measurement`, preferring fixed design budgets over noise-scaled baselines.
    static func limit(for measurement: Measurement) -> Double {
        if let budget = fixedTimeBudgets.first(where: { $0.name == measurement.name }) {
            return budget.limitMilliseconds
        }
        let value = measurement.value
        let raw: Double = switch measurement.kind {
        case .time: max(value * timeFactor, value + timeSlackMilliseconds)
        case .memory: max(value * memoryFactor, value + memorySlackKibibytes)
        case .size: max(value * sizeFactor, value + sizeSlackKibibytes)
        // Guaranteed by `Measurement.init(rate:)`; the fallback only satisfies the optional.
        case .rate: measurement.ceiling ?? value
        }
        return (raw * roundingScale).rounded(.up) / roundingScale
    }

    /// Compares one measurement against its committed baseline limit, failing closed when missing.
    static func evaluate(_ measurement: Measurement, against baseline: BaselineFile) -> Outcome {
        guard let entry = baseline.metrics[measurement.name] else { return .missingBaseline }
        return measurement.value <= entry.limit ? .pass : .regression
    }

    /// The baseline after recording `measurements` in `scope` on top of `existing`. Entries outside
    /// the scope keep their committed values.
    static func record(_ measurements: [Measurement], scope: RecordScope, over existing: BaselineFile?, host: String) -> BaselineFile {
        var metrics = existing?.metrics ?? [:]
        for measurement in measurements {
            if case let .only(names) = scope, !names.contains(measurement.name) {
                continue
            }
            metrics[measurement.name] = BaselineEntry(
                kind: measurement.kind,
                unit: measurement.unit,
                baseline: (measurement.value * roundingScale).rounded() / roundingScale,
                limit: limit(for: measurement),
                summary: measurement.summary
            )
        }
        return BaselineFile(host: host, recordedAt: ISO8601DateFormatter().string(from: Date()), metrics: metrics)
    }

    /// A fixed-width table, because it is read in a terminal at the end of a push.
    static func report(_ measurements: [Measurement], baseline: BaselineFile) -> String {
        let header = "metric".padding(toLength: nameColumnWidth, withPad: " ", startingAt: 0)
            + "value".padding(toLength: numberColumnWidth, withPad: " ", startingAt: 0)
            + "limit".padding(toLength: numberColumnWidth, withPad: " ", startingAt: 0)
            + "status"
        let rows = measurements.map { measurement -> String in
            let status = switch evaluate(measurement, against: baseline) {
            case .pass: "ok"
            case .regression: "REGRESSION"
            case .missingBaseline: "NO BASELINE"
            }
            let value = String(format: "%.3f %@", measurement.value, measurement.unit)
            let limit = baseline.metrics[measurement.name].map { String(format: "%.3f %@", $0.limit, $0.unit) } ?? "-"
            return measurement.name.padding(toLength: nameColumnWidth, withPad: " ", startingAt: 0)
                + value.padding(toLength: numberColumnWidth, withPad: " ", startingAt: 0)
                + limit.padding(toLength: numberColumnWidth, withPad: " ", startingAt: 0)
                + status
        }
        return ([header] + rows).joined(separator: "\n")
    }
}
