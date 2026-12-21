// Offline launcher benchmarks (indexing, search, clipboard archive, startup, idle cost, binary size).

import Foundation
@testable import SweetMX
import XCTest

/// Measures launcher hot paths (app indexing, app search, clipboard persistence/search, startup,
/// idle wakeups/CPU, and release binary size) against an isolated `SandboxFileSystem`.
///
/// Kept as a pure measurer struct separate from `PerformanceGateTests` so benchmark suites share
/// no mutable state and return immutable `[Measurement]` snapshots to the gate driver.
@MainActor
struct LauncherBenchmarks {
    /// Fails the benchmark run immediately instead of sampling corrupted heap or timing state.
    private enum BenchmarkError: Error {
        case indexPersistenceTimedOut
    }

    /// Query workloads, idle sampling window, and design ceilings shared across launcher metrics.
    private enum Config {
        /// A stalled cache write must fail the benchmark before it samples or records process-wide heap.
        static let persistenceTimeout: DispatchTimeInterval = .seconds(10)
        /// Typed as the launcher receives them: one search per keystroke, ending with a miss query
        /// that checks every candidate in full.
        static let appQueries = ["visual studio code", "term", "spotify music", "zzqx"]
        static let clipQueries = ["deploy server", "timeout cache", "zzqx"]
        /// Recents shown first on an empty query; the store keeps up to 50, the panel shows a handful.
        static let recentCount = 10
        /// Long enough that two or more poll ticks land inside it even with timer coalescing.
        static let idleWindowSeconds = 4.0
        /// The hidden-panel poll is designed for two reads per second; a small margin covers timer
        /// coalescing while a third read per second (a second timer, a faster pace) fails.
        static let idlePollCeiling = 2.2
        /// Idle CPU budget: 0.1% of one core. Whole-process readings jitter around 0.2-0.35 ms/s, so
        /// a fixed budget avoids noise flakes while still failing on a busy loop or runaway timer.
        static let idleCPUCeiling = 1.0
        static let archiveFileName = "clipboard_history.json"
        /// Matches the private app-data directory mode enforced by `PrivateFileStore`.
        static let archiveDirectoryPermissions = 0o700
        static let shortSampleWarmup = 1
        static let shortSamplePasses = 7
        static let knownAppProbeQuery = "visual studio code"
        static let knownClipProbeQuery = "deploy"
        /// Seeds realistic pick weights across the top subset of benchmark apps so typing timing
        /// exercises weighted sorting without invalidating cache invariants.
        static let seededWeightCount = 50
        static let seededWeightBase = 1000
        static let seededWeightStep = 480
    }

    /// Isolated temporary filesystem preventing host apps and user data from skewing metrics.
    let sandbox: SandboxFileSystem
    /// Path to the Release executable supplied by `make benchmark`, or nil outside that target.
    let binaryPath: String?
    /// Environment variable name reported when `binaryPath` is missing.
    let binaryEnvName: String

    /// Runs every launcher benchmark sequentially on the main actor so process-wide heap and CPU
    /// readings never overlap.
    func run() throws -> [Measurement] {
        var measurements: [Measurement] = []
        try measureApplicationIndex(into: &measurements)
        try measureApplicationSearch(into: &measurements)
        try measureClipboardHistory(into: &measurements)
        try measureClipboardSearch(into: &measurements)
        measureStartup(into: &measurements)
        measureIdleCost(into: &measurements)
        try measureBinarySize(into: &measurements)
        return measurements
    }

    /// Folder scan at launch and after installs. Real disk, real bundle checks.
    private func measureApplicationIndex(into measurements: inout [Measurement]) throws {
        let indexer = ApplicationIndexer(fileSystem: sandbox, scanSynchronously: true)
        XCTAssertEqual(indexer.allApplications.count, BenchmarkFixtures.applicationCount, "Fixture apps must all be indexed")
        let scanTime = Probe.medianMilliseconds(warmup: Config.shortSampleWarmup, samples: Config.shortSamplePasses) {
            indexer.scanForApplications()
        }
        measurements.append(Measurement(
            name: PerformanceGate.appIndexScan.name,
            kind: .time,
            unit: "ms",
            value: scanTime,
            summary: "Full rescan of \(BenchmarkFixtures.applicationCount) app bundles on disk"
        ))

        // Cache encoding from the timed scans also allocates on the process heap.
        guard indexer.waitForPendingPersistence(until: .now() + Config.persistenceTimeout) == .success else {
            throw BenchmarkError.indexPersistenceTimedOut
        }
        let retained = Probe.retainedKibibytes { ApplicationIndexer(fileSystem: sandbox, scanSynchronously: false) }
        XCTAssertEqual(retained.value.allApplications.count, BenchmarkFixtures.applicationCount, "Index cache must load at launch")
        measurements.append(Measurement(
            name: "app_index_retained_kib",
            kind: .memory,
            unit: "KiB",
            value: retained.kibibytes,
            summary: "Heap held by the index loaded from its cache"
        ))
    }

    /// The launcher's main loop: a search and a row build per keystroke.
    private func measureApplicationSearch(into measurements: inout [Measurement]) throws {
        let indexer = ApplicationIndexer(fileSystem: sandbox, scanSynchronously: false)
        let service = SearchService(indexer: indexer)
        let seededApps = indexer.snapshot.applications.prefix(Config.seededWeightCount)
        let weightsByPath = Dictionary(
            seededApps.enumerated().map { index, app in
                (app.bundlePath, Config.seededWeightBase + index * Config.seededWeightStep)
            },
            uniquingKeysWith: { first, _ in first }
        )
        service.updateRankingWeights(AppRankingWeights(weightsByPath: weightsByPath))
        let keystrokes = Config.appQueries.flatMap(BenchmarkFixtures.keystrokes(of:))
        XCTAssertFalse(service.search(Config.knownAppProbeQuery).isEmpty, "Typed query must match fixture apps")

        let typing = Probe.medianMilliseconds {
            // Reset prefix caches inside each pass so every sample pays the full typed-query sequence.
            service.resetCache()
            for query in keystrokes {
                _ = AppRowBuilder.rows(from: service.search(query))
            }
        }
        measurements.append(Measurement(
            name: "app_search_typing_ms",
            kind: .time,
            unit: "ms",
            value: typing,
            summary: "\(keystrokes.count) keystrokes over \(BenchmarkFixtures.applicationCount) apps, search and rows"
        ))

        let snapshot = service.applicationSnapshot()
        let recents = Array(snapshot.applications.prefix(Config.recentCount).map(\.bundlePath))
        let empty = Probe.medianMilliseconds {
            _ = AlphabeticalAppRows(applications: snapshot.applications, revision: snapshot.revision).ordered(recentPaths: recents)
        }
        measurements.append(Measurement(
            name: "app_empty_query_rows_ms",
            kind: .time,
            unit: "ms",
            value: empty,
            summary: "Alphabetical rows with recents first, on first panel show"
        ))
    }

    /// History persistence: each copy schedules a save, and launch loads the archive.
    private func measureClipboardHistory(into measurements: inout [Measurement]) throws {
        let clips = BenchmarkFixtures.clips()
        let folder = sandbox.applicationSupport.appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: Config.archiveDirectoryPermissions]
        )
        let archive = folder.appendingPathComponent(Config.archiveFileName)
        let images = ClipboardImageStore(
            directory: folder.appendingPathComponent(ClipboardImageStore.directoryName, isDirectory: true),
            fileSystem: sandbox
        )

        let save = try Probe.medianMilliseconds {
            try sandbox.writePrivateFile(ClipboardHistoryArchive.encode(clips), to: archive)
        }
        measurements.append(Measurement(
            name: "history_save_ms",
            kind: .time,
            unit: "ms",
            value: save,
            summary: "Encode and write \(clips.count) clips"
        ))

        var loadedCount = 0
        let load = try Probe.medianMilliseconds {
            let data = try sandbox.readPrivateFile(at: archive, maximumBytes: ClipboardHistoryLimits.archiveReadLimit) ?? Data()
            loadedCount = try ClipboardHistoryArchive.restore(ClipboardHistoryArchive.decode(data), images: images).items.count
        }
        XCTAssertEqual(loadedCount, clips.count, "Every saved clip must load back")
        measurements.append(Measurement(
            name: "history_load_ms",
            kind: .time,
            unit: "ms",
            value: load,
            summary: "Read, decode and restore \(clips.count) clips"
        ))

        let size = try XCTUnwrap(Probe.fileKibibytes(at: archive), "Archive must exist after a save")
        measurements.append(Measurement(
            name: "history_archive_kib",
            kind: .size,
            unit: "KiB",
            value: size,
            summary: "On-disk archive for a full history"
        ))
    }

    /// Clipboard mode's per-keystroke cost, warm (fold cache filled) and cold (first search after launch).
    private func measureClipboardSearch(into measurements: inout [Measurement]) throws {
        let clips = BenchmarkFixtures.clips()
        let keystrokes = Config.clipQueries.flatMap(BenchmarkFixtures.keystrokes(of:))
        let kinds = ClipKindCache()
        let warmIndex = ClipSearchIndex()
        // Prime the fold cache before timing so `clip_search_typing_ms` captures steady-state keystrokes.
        XCTAssertFalse(warmIndex.search(Config.knownClipProbeQuery, in: clips) { false }.isEmpty, "Typed query must match fixture clips")

        let typing = Probe.medianMilliseconds {
            for query in keystrokes {
                let matches = warmIndex.search(query, in: clips) { false }
                _ = ClipRowBuilder.rows(for: matches, query: query, kinds: kinds)
            }
        }
        measurements.append(Measurement(
            name: "clip_search_typing_ms",
            kind: .time,
            unit: "ms",
            value: typing,
            summary: "\(keystrokes.count) keystrokes over \(clips.count) clips, search and rows"
        ))

        // Construct a fresh index per pass so every sample pays full cold case-folding cost.
        let cold = Probe.medianMilliseconds { _ = ClipSearchIndex().search(Config.knownClipProbeQuery, in: clips) { false } }
        measurements.append(Measurement(
            name: "clip_search_cold_ms",
            kind: .time,
            unit: "ms",
            value: cold,
            summary: "First search: folds every clip, including large ones"
        ))

        let retained = Probe.retainedKibibytes { () -> ClipSearchIndex in
            let index = ClipSearchIndex()
            _ = index.search(Config.knownClipProbeQuery, in: clips) { false }
            return index
        }
        measurements.append(Measurement(
            name: "clip_search_retained_kib",
            kind: .memory,
            unit: "KiB",
            value: retained.kibibytes,
            summary: "Fold cache held after one search of a full history"
        ))
    }

    /// Service setup before the first panel can show: index cache, history load, first rows.
    private func measureStartup(into measurements: inout [Measurement]) {
        let pasteboard = CountingPasteboard()
        // Shorter sample count because each pass reloads index cache and full archive from disk.
        let startup = Probe.medianMilliseconds(warmup: Config.shortSampleWarmup, samples: Config.shortSamplePasses) {
            let indexer = ApplicationIndexer(fileSystem: sandbox, scanSynchronously: false)
            let service = SearchService(indexer: indexer)
            // Force synchronous history restore so startup timing captures work users wait on before first show.
            let manager = ClipboardManager(pasteboard: pasteboard, fileSystem: sandbox, loadSynchronously: true, frontmostBundleID: { nil }, ownBundleID: nil)
            let snapshot = service.applicationSnapshot()
            _ = AlphabeticalAppRows(applications: snapshot.applications, revision: snapshot.revision).ordered(recentPaths: [])
            _ = manager.getHistory()
        }
        measurements.append(Measurement(
            name: "startup_services_ms",
            kind: .time,
            unit: "ms",
            value: startup,
            summary: "Index cache, history load and first app rows, as at launch"
        ))
    }

    /// What the app costs while nobody uses it, which is nearly all day.
    private func measureIdleCost(into measurements: inout [Measurement]) {
        let pasteboard = CountingPasteboard()
        let manager = ClipboardManager(pasteboard: pasteboard, fileSystem: sandbox, loadSynchronously: true, frontmostBundleID: { nil }, ownBundleID: nil)
        let readsAtStart = pasteboard.changeCountReads
        let cpuAtStart = Probe.processCPUMilliseconds()
        // Drive the main run loop so scheduled hidden-panel poll timers fire as during real idle time.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: Config.idleWindowSeconds))
        let cpu = Probe.processCPUMilliseconds() - cpuAtStart
        let polls = Double(pasteboard.changeCountReads - readsAtStart)
        // Retain the manager across the idle window so ARC cannot tear down its poll timer early.
        withExtendedLifetime(manager) {}
        measurements.append(Measurement(
            rate: "idle_clipboard_polls_per_s",
            unit: "1/s",
            value: polls / Config.idleWindowSeconds,
            ceiling: Config.idlePollCeiling,
            summary: "Clipboard checks per second with the panel hidden"
        ))
        measurements.append(Measurement(
            rate: "idle_cpu_ms_per_s",
            unit: "ms/s",
            value: cpu / Config.idleWindowSeconds,
            ceiling: Config.idleCPUCeiling,
            summary: "Process CPU per second of idle, with monitoring on"
        ))
    }

    /// Disk and launch cost of the shipped executable.
    private func measureBinarySize(into measurements: inout [Measurement]) throws {
        guard let path = binaryPath else {
            XCTFail("\(binaryEnvName) is not set; run through `make benchmark`")
            return
        }
        let size = try XCTUnwrap(Probe.fileKibibytes(at: URL(fileURLWithPath: path)), "Release binary missing at \(path)")
        measurements.append(Measurement(
            name: "app_binary_kib",
            kind: .size,
            unit: "KiB",
            value: size,
            summary: "Release executable size"
        ))
    }
}
