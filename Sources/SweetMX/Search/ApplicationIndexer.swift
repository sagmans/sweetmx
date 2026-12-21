// Multi-root installed-application indexer with scoped FSEvents refreshes and versioned disk caching.
//
// Pre-folds display names and alternate bundle filenames off the main actor so `SearchService`
// reads immutable revisioned snapshots without walking disk or renormalizing strings per keystroke.

import AppKit
import OSLog

/// Indexed application entry with pre-folded search strings built once at scan time.
nonisolated struct ApplicationInfo: Sendable {
    let name: String
    let bundlePath: String
    /// Cached normalized name for fast matching.
    let normalizedName: String
    /// Fold once per index entry so typing does not renormalize each installed app.
    let searchableName: FuzzyText
    /// People may know the installed filename even when Finder displays a localized name; `nil` when it
    /// matches `normalizedName` so search skips redundant matching.
    let normalizedFilename: String?
    /// Pre-folded form of `normalizedFilename` for localized-app fallback matching.
    let searchableFilename: FuzzyText?

    init(name: String, bundlePath: String) {
        self.name = name
        self.bundlePath = bundlePath
        let normalized = name.lowercased()
        normalizedName = normalized
        searchableName = FuzzyText(name)
        let filename = URL(fileURLWithPath: bundlePath, isDirectory: true).deletingPathExtension().lastPathComponent.lowercased()
        normalizedFilename = filename == normalized ? nil : filename
        searchableFilename = normalizedFilename.map(FuzzyText.init)
    }

    /// Keep copies with identical display names in a stable order across scans.
    func isOrderedBefore(_ other: Self) -> Bool {
        name == other.name ? bundlePath < other.bundlePath : name < other.name
    }
}

/// Encoded and decoded on background queues, so the Codable conformance must not be main-actor isolated.
private nonisolated struct CachedApplication: Codable {
    let name: String
    let bundlePath: String
}

/// Versioned on-disk wrapper letting schema or admission-rule changes invalidate stale caches cleanly.
private nonisolated struct ApplicationIndexCache: Codable {
    let version: Int
    let entries: [CachedApplication]
}

/// Cached per-root scan entry storing its symlink-resolved path and directness rank so scoped
/// refreshes deduplicate across roots without re-statting unchanged folders.
private nonisolated struct ScannedApplication {
    enum DirectnessRank: Int, Comparable {
        case symlinkAlias = 0
        case nonSymlinkEntry = 1
        case canonicalPath = 2

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    let info: ApplicationInfo
    let canonicalPath: String
    let directnessRank: DirectnessRank
}

/// Scans run on private dispatch queues, so the type opts out of default main-actor isolation.
/// `@unchecked Sendable` is safe because `applications`, `revision`, and `lastScanWasComplete` are
/// only touched through `applicationsQueue`, `pendingRefresh` and per-root results only on
/// `scanQueue`, and `folderMonitor` only from the main-thread lifecycle calls that start monitoring.
final nonisolated class ApplicationIndexer: @unchecked Sendable {
    /// Posted on the main queue only when a scan detects changed bundle paths or display names.
    static let didUpdate = Notification.Name("sweetmx.applicationIndex.didUpdate")

    /// Coalesced bounded trailing-edge debounce state confined to `scanQueue`.
    private struct PendingRefresh {
        var scope: ApplicationRefreshScope
        var workItem: DispatchWorkItem
        var fireTime: DispatchTime
        let deadline: DispatchTime
    }

    private let fileSystem: FileSystemProtocol
    private let storageURL: URL

    /// Concurrent reader-writer queue guarding `applications` and `revision` (barrier writes, sync reads).
    private let applicationsQueue = DispatchQueue(label: "sweetmx.applicationIndexer.apps", attributes: .concurrent)
    private var applications: [ApplicationInfo] = []
    /// Monotonic wrapping counter pairing each snapshot with its identity across equal-count replacements.
    private var revision: UInt64 = 0
    /// True only after every configured root scanned without enumeration errors or entry-limit truncation.
    private var lastScanWasComplete = false

    /// Serializes directory walks and per-root cache mutations off the main actor.
    private let scanQueue = DispatchQueue(label: "sweetmx.applicationIndexer.scan", qos: .utility)
    /// Keeps best-effort disk cache writes off `scanQueue` so I/O never delays index publication.
    private let persistenceQueue = DispatchQueue(label: "sweetmx.applicationIndexer.persistence", qos: .utility)
    private var folderMonitor: ApplicationFolderMonitor?
    /// Active trailing-edge refresh window; `nil` while no rescan is scheduled.
    private var pendingRefresh: PendingRefresh?
    /// Last scan result per root scan path, so a folder event rescans only its own root and
    /// rebuilds the full list from the others' cached results.
    private var rootApplications: [String: [ScannedApplication]] = [:]
    /// Completeness flag paired per root with `rootApplications` on `scanQueue`.
    private var rootComplete: [String: Bool] = [:]
    /// Quiet window before rescanning after the last relevant FSEvent in a copy or install burst.
    private let refreshDelay: DispatchTimeInterval = .milliseconds(250)
    /// Maximum wait from the first event in a sustained burst before forcing an intermediate rescan.
    private let maximumRefreshDelay: DispatchTimeInterval = .seconds(1)
    private let scanRoots: ApplicationScanRoots

    private let cacheFileName = "applications_cache.json"
    /// Bumped whenever bundle admission rules change so older cached lists are discarded on load.
    private let cacheVersion = 3
    /// Bounds BFS traversal to 4 folder levels (depths 0...3) and entry count so deep asset folders
    /// inside vendor app directories cannot exhaust a root's entry budget before sibling folders scan.
    private let maximumDirectoryDepth = 3
    private let maximumEntriesPerRoot = 4096
    /// Prefetched during directory listing to reduce per-entry metadata round trips.
    private let scanResourceKeys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
    private let logger = Logger(subsystem: LogSubsystem.name, category: "index")

    var allApplications: [ApplicationInfo] {
        snapshot.applications
    }

    /// Pair candidates with their revision so an equal-count replacement invalidates searches.
    var snapshot: (applications: [ApplicationInfo], revision: UInt64) {
        applicationsQueue.sync { (applications, revision) }
    }

    /// Returns indexed apps only when the latest scan completed all roots without errors or truncation.
    var completeApplicationsSnapshot: [ApplicationInfo]? {
        applicationsQueue.sync { lastScanWasComplete ? applications : nil }
    }

    /// Loads any compatible disk cache first so startup has candidates immediately, then optionally
    /// performs a blocking full scan (used by tests and synchronous callers).
    init(fileSystem: FileSystemProtocol = SystemFileManager(), scanSynchronously: Bool = true) {
        self.fileSystem = fileSystem
        scanRoots = ApplicationScanRoots(urls: ApplicationScanRoots.defaultURLs(homeDirectory: fileSystem.homeDirectoryForCurrentUser))

        let appSupportURL = fileSystem.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileSystem.homeDirectoryForCurrentUser
        let appDirectory = appSupportURL.appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
        if !fileSystem.fileExists(atPath: appDirectory.path) {
            try? fileSystem.createDirectory(at: appDirectory, withIntermediateDirectories: true)
        }
        storageURL = appDirectory.appendingPathComponent(cacheFileName)

        loadCachedApplications()

        if scanSynchronously {
            scanForApplications()
        }
    }

    /// Runs a full rescan on `scanQueue`, delivering the scanned list on the main actor after publication.
    func scanForApplicationsAsync(completion: (@MainActor @Sendable ([ApplicationInfo]) -> Void)? = nil) {
        scanQueue.async { [weak self] in
            self?.publishScan(completion: completion)
        }
    }

    /// Idempotently attaches FSEvents monitoring from the main actor, logging failure so callers know
    /// to rely on `refreshIfMonitoringUnavailable()`.
    @MainActor
    func startMonitoring() {
        guard folderMonitor == nil else { return }
        let paths = scanRoots.roots.map(\.url.path)
        folderMonitor = ApplicationFolderMonitor(paths: paths) { [weak self] events in
            self?.scheduleFolderRefresh(for: events)
        }
        if folderMonitor == nil {
            logger.error("Cannot start application folder monitoring for \(paths.count, privacy: .public) roots")
        }
    }

    /// Triggers an asynchronous rescan only when FSEvents monitoring could not start.
    @MainActor
    func refreshIfMonitoringUnavailable() {
        if folderMonitor == nil {
            scanForApplicationsAsync()
        }
    }

    /// Debounces incoming FSEvents batches on `scanQueue` with a bounded trailing-edge window so
    /// multi-second copies settle before rescanning without starving sustained bursts.
    private func scheduleFolderRefresh(for events: [ApplicationFolderMonitor.Event]) {
        scanQueue.async { [weak self] in
            guard let self else { return }
            let scope = scanRoots.refreshScope(for: events)
            // Writes deep inside bundles, such as updater or build output, never change the index.
            guard !scope.isEmpty else { return }

            let now = DispatchTime.now()
            let mergedScope = pendingRefresh?.scope.merging(scope) ?? scope
            let deadlineLimit = pendingRefresh?.deadline ?? (now + maximumRefreshDelay)

            // Flush immediately once the burst ceiling expires so continuous writes never push it further out.
            if now >= deadlineLimit {
                pendingRefresh?.workItem.cancel()
                pendingRefresh = nil
                publishScan(scope: mergedScope, completion: nil)
                return
            }

            let fireTime = min(now + refreshDelay, deadlineLimit)

            // When an already-queued refresh lands no later than the new window, widen its scope in place.
            if let existing = pendingRefresh, existing.fireTime >= fireTime {
                pendingRefresh = PendingRefresh(
                    scope: mergedScope,
                    workItem: existing.workItem,
                    fireTime: existing.fireTime,
                    deadline: deadlineLimit
                )
                return
            }

            pendingRefresh?.workItem.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, let pending = pendingRefresh else { return }
                pendingRefresh = nil
                publishScan(scope: pending.scope, completion: nil)
            }
            pendingRefresh = PendingRefresh(scope: mergedScope, workItem: workItem, fireTime: fireTime, deadline: deadlineLimit)
            scanQueue.asyncAfter(deadline: fireTime, execute: workItem)
        }
    }

    private func publishScan(scope: ApplicationRefreshScope = .all, completion: (@MainActor @Sendable ([ApplicationInfo]) -> Void)?) {
        let scanned = scanForApplicationsInternal(scope: scope)
        applicationsQueue.async(flags: .barrier) {
            let changed = !self.applications.elementsEqual(scanned.applications) {
                $0.bundlePath == $1.bundlePath && $0.name == $1.name
            }
            self.lastScanWasComplete = scanned.isComplete
            if changed {
                self.applications = scanned.applications
                // Wrapping increment suffices because callers only test revision equality, never ordering.
                self.revision &+= 1
                self.persistApplicationsAsync(scanned.applications)
            }
            DispatchQueue.main.async {
                if changed {
                    NotificationCenter.default.post(name: Self.didUpdate, object: self)
                }
                if let completion {
                    // `DispatchQueue.main` is main-actor isolated even though Swift cannot infer it here.
                    MainActor.assumeIsolated { completion(scanned.applications) }
                }
            }
        }
    }

    /// Performs a blocking full rescan across all roots and replaces the published snapshot.
    func scanForApplications() {
        scanQueue.sync {
            let scanned = scanForApplicationsInternal()
            applicationsQueue.sync(flags: .barrier) {
                self.applications = scanned.applications
                self.lastScanWasComplete = scanned.isComplete
                revision &+= 1
            }
            persistApplicationsAsync(scanned.applications)
        }
    }

    private func loadCachedApplications() {
        let cached = loadCachedApplicationsFromDisk()
        guard !cached.isEmpty else { return }
        applicationsQueue.sync(flags: .barrier) {
            self.applications = cached
        }
    }

    /// Returns cached entries only if the version matches; missing or corrupt caches degrade silently
    /// to empty because the subsequent scan repopulates the index.
    private func loadCachedApplicationsFromDisk() -> [ApplicationInfo] {
        guard fileSystem.fileExists(atPath: storageURL.path), let data = fileSystem.contents(atPath: storageURL.path) else { return [] }

        do {
            let decoder = JSONDecoder()
            let cached = try decoder.decode(ApplicationIndexCache.self, from: data)
            // Older scans accepted directories that happened to end in .app.
            guard cached.version == cacheVersion else { return [] }
            return cached.entries.map { ApplicationInfo(name: $0.name, bundlePath: $0.bundlePath) }
        } catch {
            return []
        }
    }

    /// A cache reader can wait for writes from completed scans without adding disk I/O to scan latency.
    func waitForPendingPersistence(until deadline: DispatchTime) -> DispatchTimeoutResult {
        let drained = DispatchWorkItem {}
        persistenceQueue.async(execute: drained)
        return drained.wait(timeout: deadline)
    }

    /// Writes the snapshot atomically on `persistenceQueue`; failures are ignored because the cache is
    /// purely a startup optimization rebuilt by scans.
    private func persistApplicationsAsync(_ applications: [ApplicationInfo]) {
        let entries = applications.map { CachedApplication(name: $0.name, bundlePath: $0.bundlePath) }
        let snapshot = ApplicationIndexCache(version: cacheVersion, entries: entries)
        persistenceQueue.async { [snapshot, storageURL, fileSystem] in
            do {
                let encoder = JSONEncoder()
                let data = try encoder.encode(snapshot)
                try fileSystem.write(data, to: storageURL, options: [.atomic])
            } catch {
                // Best-effort persistence.
            }
        }
    }

    /// Rescan the roots in scope and rebuild the full list in root order from cached results.
    private func scanForApplicationsInternal(scope: ApplicationRefreshScope = .all) -> (applications: [ApplicationInfo], isComplete: Bool) {
        let signpost = PerformanceSignposts.begin(PerformanceSignposts.Name.appScan)
        defer { signpost.end() }
        var found: [ScannedApplication] = []
        found.reserveCapacity(1024)
        var rescanned = 0

        for root in scanRoots.roots {
            // A root without a cached result is scanned regardless, so a narrow refresh never drops it.
            if !scope.includes(root.scanPath), let cached = rootApplications[root.scanPath] {
                found.append(contentsOf: cached)
                continue
            }
            var rootFound: [ScannedApplication] = []
            let rootIsComplete = scanRoot(at: root.url, into: &rootFound)
            rootApplications[root.scanPath] = rootFound
            rootComplete[root.scanPath] = rootIsComplete
            found.append(contentsOf: rootFound)
            rescanned += 1
        }
        logger.debug("Rescanned \(rescanned, privacy: .public) of \(self.scanRoots.roots.count, privacy: .public) application roots")

        // Symlinked folders or aliases (such as an unhidden Cryptex alias) can expose one bundle under
        // two paths; keep the direct canonical bundle over any symlink so uninstall and ranking stay intact.
        var seenCanonicalIndices: [String: Int] = [:]
        seenCanonicalIndices.reserveCapacity(found.count)
        var deduped: [ScannedApplication] = []
        deduped.reserveCapacity(found.count)
        for candidate in found {
            if let existingIndex = seenCanonicalIndices[candidate.canonicalPath] {
                if candidate.directnessRank > deduped[existingIndex].directnessRank {
                    deduped[existingIndex] = candidate
                }
            } else {
                seenCanonicalIndices[candidate.canonicalPath] = deduped.count
                deduped.append(candidate)
            }
        }

        let isComplete = !scanRoots.roots.isEmpty && scanRoots.roots.allSatisfy { rootComplete[$0.scanPath] == true }
        return (deduped.map(\.info), isComplete)
    }

    /// Walks `rootURL` breadth-first so shallow vendor folders cannot be starved by deep asset
    /// trees exhausting `maximumEntriesPerRoot` ahead of sibling folders.
    private func scanRoot(at rootURL: URL, into results: inout [ScannedApplication]) -> Bool {
        guard fileSystem.fileExists(atPath: rootURL.path) else { return true }
        var remainingEntries = maximumEntriesPerRoot
        var queue: [(url: URL, depth: Int)] = [(rootURL, 0)]
        var queueIndex = 0
        var isComplete = true

        while queueIndex < queue.count {
            let current = queue[queueIndex]
            queueIndex += 1
            guard remainingEntries > 0 else { return false }

            do {
                let contents = try fileSystem.contentsOfDirectory(
                    at: current.url,
                    includingPropertiesForKeys: scanResourceKeys,
                    options: [.skipsHiddenFiles],
                    limit: remainingEntries
                )
                // Treat reaching `remainingEntries` as truncated because extra entries past the cap could exist.
                if contents.count >= remainingEntries {
                    isComplete = false
                }
                // Account for the shallow listing before queuing children so each root gets an independent budget.
                remainingEntries -= contents.count

                for item in contents {
                    if item.pathExtension.caseInsensitiveCompare(BundleLayout.applicationExtension) == .orderedSame {
                        // Never index embedded helpers, including inside malformed bundles.
                        if fileSystem.isApplicationBundle(at: item) {
                            let canonicalPath = fileSystem
                                .resolvingSymlinks(URL(fileURLWithPath: item.path, isDirectory: true))
                                .standardizedFileURL
                                .path
                            let info = ApplicationInfo(name: displayName(for: item), bundlePath: item.path)
                            let directnessRank: ScannedApplication.DirectnessRank = if info.bundlePath.caseInsensitiveCompare(canonicalPath) == .orderedSame {
                                .canonicalPath
                            } else {
                                fileSystem.isSymbolicLink(at: item) ? .symlinkAlias : .nonSymlinkEntry
                            }
                            results.append(ScannedApplication(
                                info: info,
                                canonicalPath: canonicalPath,
                                directnessRank: directnessRank
                            ))
                        }
                    } else if current.depth < maximumDirectoryDepth,
                              !scanRoots.isNestedRoot(item),
                              fileSystem.isApplicationSearchFolder(at: item)
                    {
                        queue.append((item, current.depth + 1))
                    }
                }
            } catch {
                let failure = error as NSError
                logger.error("Cannot enumerate application folder at depth \(current.depth, privacy: .public): \(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
                isComplete = false
            }
        }
        return isComplete
    }

    private func displayName(for app: URL) -> String {
        // Use the same filesystem name as Finder while keeping the launcher free of bundle extensions.
        let displayName = fileSystem.displayName(atPath: app.path).trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        let name = displayName.pathExtension.caseInsensitiveCompare(BundleLayout.applicationExtension) == .orderedSame ? displayName.deletingPathExtension : displayName as String
        return name.isEmpty ? app.deletingPathExtension().lastPathComponent : name
    }

    /// Legacy substring filter retained for compatibility and tests; launcher search uses `SearchService`.
    func searchApplications(query: String) -> [ApplicationInfo] {
        let apps = allApplications
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return apps.sorted { $0.isOrderedBefore($1) }
        }

        let lowerQuery = trimmed.lowercased()
        return apps.filter { app in
            app.normalizedName.contains(lowerQuery) || app.normalizedFilename?.contains(lowerQuery) == true
        }.sorted { $0.isOrderedBefore($1) }
    }
}
