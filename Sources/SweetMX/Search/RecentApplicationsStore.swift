// Persisted most-recently-used application launch order backed by hardened private storage.
//
// Delegates `WMPlatform.PrivateFileStore` I/O, coalescing, fail-closed FSM state, and static OSLog
// hygiene to `CoalescedPrivateFileWriter` while preserving corrupt files across passive startup
// seeds and healing them on explicit launches.

import Foundation

/// Persists launch recency so empty-query search ordering survives restarts; owned outside any view
/// so launcher models share one store. Main-actor isolated by target default.
final class RecentApplicationsStore {
    /// Storage limits, temp-file prefix, and coalescing cadence for `recent_applications.json`.
    nonisolated enum Limit {
        static let fileName = "recent_applications.json"
        /// Sibling staging prefix cleaned up by `WMPlatform.PrivateFileStore` on failure.
        static let tempPrefix = ".recent-apps-"
        /// Caps empty-query recents length alongside the serialized JSON byte bound.
        static let maxCount = 50
        static let maxBytes = 64 * 1024
        /// Every Cmd-Tab is an activation, so one save per window bounds disk writes and fsyncs; a
        /// crash loses at most this window of empty-query sort order.
        static let saveDelay: Duration = .seconds(5)
    }

    typealias PersistenceState = PrivateFilePersistenceState

    private static let writerPolicy = CoalescedPrivateFileWriter.Policy(
        tempPrefix: Limit.tempPrefix,
        maxBytes: Limit.maxBytes,
        saveDelay: Limit.saveDelay,
        queueLabel: "sweetmx.recentApps.persistence",
        logCategory: "recentApps",
        operationPrefix: "recent-apps",
        label: "recent applications"
    )

    /// Default owner-only path under SweetMX's Application Support directory.
    static func defaultStorageURL() -> URL {
        AppDataLocation.directoryURL().appendingPathComponent(Limit.fileName)
    }

    var persistenceState: PersistenceState {
        writer.state
    }

    private let writer: CoalescedPrivateFileWriter
    private var recentBundlePaths: [String] = []

    /// Configures recents storage (`storageURL == nil` keeps ordering strictly in memory for tests).
    init(storageURL: URL? = RecentApplicationsStore.defaultStorageURL()) {
        writer = CoalescedPrivateFileWriter(storageURL: storageURL, policy: Self.writerPolicy)
        writer.encodeSnapshot = { [weak self] in
            self.flatMap { Self.encodeRecents($0.recentBundlePaths) }
        }
        recentBundlePaths = writer.load(decode: Self.decodeRecents(from:)) ?? []
    }

    /// Launch order, most recent first, so empty queries show recent apps ahead of alphabetical rest.
    /// Entries may refer to uninstalled apps; callers skip paths missing from the current index.
    func recentOrder() -> [String] {
        recentBundlePaths
    }

    /// Moves a valid local path to the front of recents after launch, coalescing disk writes so
    /// switching apps stays off the main thread. Returns whether the order changed.
    @discardableResult
    func recordLaunch(bundlePath: String) -> Bool {
        guard URL.isValidLocalAbsolutePath(bundlePath) else { return false }
        guard recentBundlePaths.first != bundlePath else {
            writer.scheduleRetryIfDirty(allowCorruptOverwrite: true)
            return false
        }

        var updated = recentBundlePaths.filter { $0 != bundlePath }
        updated.insert(bundlePath, at: 0)
        if updated.count > Limit.maxCount {
            updated = Array(updated.prefix(Limit.maxCount))
        }
        recentBundlePaths = updated
        writer.markDirty(mode: .coalesced, allowCorruptOverwrite: true)
        return true
    }

    /// Gives a first run initial ordering before the user launches anything. Ignored once recents
    /// exist, and never writes over a corrupt or unsafe on-disk file during passive startup.
    func seedIfEmpty(with bundlePaths: [String]) {
        guard recentBundlePaths.isEmpty else { return }
        let ordered = Self.normalizePaths(bundlePaths)
        guard !ordered.isEmpty else { return }

        recentBundlePaths = ordered
        // `canPersist` keeps `.corruptPreserved` and `.refusedUnsafe` untouched on disk while still
        // tracking in-memory divergence so an explicit launch later heals cleanly.
        writer.markDirty(mode: .immediate)
    }

    /// Cancels a waiting delayed save, drains any finished background outcome, and flushes unsaved
    /// launch changes synchronously so quitting inside the save window preserves the latest order.
    func flushPendingPersistence() {
        writer.flush()
    }

    /// Validates raw decoded JSON `[String]` strictly against size, count, and lexical path bounds
    /// without requiring `.app` so pre-existing entries from `NSWorkspace` remain readable.
    private nonisolated static func decodeRecents(from data: Data) -> [String]? {
        guard data.count <= Limit.maxBytes,
              let decoded = try? JSONDecoder().decode([String].self, from: data),
              decoded.count <= Limit.maxCount,
              decoded.allSatisfy(URL.isValidLocalAbsolutePath)
        else { return nil }
        return deduplicatePreservingOrder(decoded)
    }

    /// Encodes normalized recents without slash escaping, trimming oldest tail entries if long paths
    /// would push the serialized array past `Limit.maxBytes`.
    private nonisolated static func encodeRecents(_ paths: [String]) -> Data? {
        var candidate = normalizePaths(paths)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        while true {
            guard let data = try? encoder.encode(candidate) else { return nil }
            if data.count <= Limit.maxBytes {
                return data
            }
            guard !candidate.isEmpty else { return nil }
            candidate.removeLast()
        }
    }

    private nonisolated static func normalizePaths(_ paths: [String]) -> [String] {
        let valid = paths.filter(URL.isValidLocalAbsolutePath)
        return Array(deduplicatePreservingOrder(valid).prefix(Limit.maxCount))
    }

    private nonisolated static func deduplicatePreservingOrder(_ paths: [String]) -> [String] {
        var seen = Set<String>(minimumCapacity: paths.count)
        var ordered: [String] = []
        ordered.reserveCapacity(paths.count)
        for path in paths where seen.insert(path).inserted {
            ordered.append(path)
        }
        return ordered
    }
}
