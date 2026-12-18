// Concurrent in-memory clipboard history store, search index owner, and coalesced archive persistence.
//
// Isolates `historyQueue` and `persistenceQueue` away from `ClipboardManager` so the pasteboard
// monitor stays strictly `@MainActor` with deterministic `isolated deinit` while off-main search
// and disk I/O run safely across threads.

import Foundation
import OSLog

/// Internal storage failures distinguishing a fail-closed unavailable store from an oversized archive.
private nonisolated enum ClipboardStorageError: Error {
    /// Storage directory could not be prepared or writes are blocked after an unreadable archive load.
    case unavailable
    /// Encoded archive exceeded `ClipboardHistoryLimits.archiveReadLimit` and must not be written.
    case archiveTooLarge
}

/// Thread-safe clipboard history store owning `historyQueue`, `persistenceQueue`, and `ClipSearchIndex`.
///
/// `@unchecked Sendable` is safe because `history` is only touched through `historyQueue`, and
/// `storageWritesAllowed`, `pendingSave`, and `persistedImageIDs` only on `persistenceQueue` (after
/// `init` completes).
final nonisolated class ClipboardHistoryStore: @unchecked Sendable {
    /// Posted after history changes so views refresh without polling; shared so poster and observers cannot drift.
    static let historyDidUpdate = Notification.Name("sweetmx.clipboardHistory.didUpdate")
    /// Owner-only POSIX permissions so other local users cannot list or read archived clipboard data.
    private static let privateDirectoryMode = 0o700
    /// How long a save waits for more copies. A burst of copies then costs one write, and quitting
    /// flushes the wait, so only a crash inside this window can lose the newest copies.
    private static let saveCoalescingDelay: DispatchTimeInterval = .milliseconds(500)
    /// Stable filename kept fixed across upgrades so existing user archives remain readable.
    private static let fileName = "clipboard_history.json"

    private let logger = Logger(
        subsystem: LogSubsystem.name,
        category: "clipboard"
    )
    private let fileSystem: FileSystemProtocol
    /// `nil` when Application Support cannot be resolved, failing closed by disabling writes.
    private let storageURL: URL?
    /// `nil` alongside `storageURL` when no private app-data directory is available.
    private let imageStore: ClipboardImageStore?

    /// Serializes reads and mutations of `history` off the main actor.
    private let historyQueue = DispatchQueue(label: "sweetmx.clipboard.history", qos: .userInitiated)
    private var history: [ClipboardItem] = []
    /// Search state outlives one keystroke, so it lives with the history it indexes.
    private let searchIndex = ClipSearchIndex()

    /// Serializes all archive reads, writes, sweeps, and removals so earlier snapshots cannot overwrite newer ones.
    private let persistenceQueue = DispatchQueue(label: "sweetmx.clipboard.persistence", qos: .utility)
    /// Fail-closed latch cleared on setup or load failure so later copies never clobber an unreadable archive;
    /// re-enabled only after an explicitly confirmed clear-all succeeds.
    private var storageWritesAllowed = true
    /// The save waiting out `saveCoalescingDelay`; while it is set, later changes ride along with it.
    private var pendingSave: DispatchWorkItem?
    /// Image clips whose file is known to be on disk, so a save writes only new images and deletes the
    /// files of clips it no longer archives.
    private var persistedImageIDs = Set<UUID>()

    /// Creates the store and loads persisted history either inline (for deterministic callers and tests)
    /// or asynchronously on `persistenceQueue`.
    init(fileSystem: FileSystemProtocol, loadSynchronously: Bool) {
        self.fileSystem = fileSystem
        let folder = fileSystem.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
        storageURL = folder?.appendingPathComponent(Self.fileName)
        imageStore = folder.map {
            ClipboardImageStore(
                directory: $0.appendingPathComponent(ClipboardImageStore.directoryName, isDirectory: true),
                fileSystem: fileSystem
            )
        }
        prepareStorage()
        if loadSynchronously {
            loadHistorySync()
        } else {
            loadHistoryAsync()
        }
    }

    // MARK: - Queries & Mutations

    /// Returns all unexpired clips in newest-first order, hiding expired entries even before the hourly sweep removes them.
    func getHistory() -> [ClipboardItem] {
        let earliest = ClipboardHistoryLimits.cutoff()
        return historyQueue.sync { history.filter { $0.timestamp >= earliest } }
    }

    /// Records `item` atomically on `historyQueue`, skipping only consecutive duplicates so alternating
    /// copies keep each clip's position instead of discarding older entries.
    func record(_ item: ClipboardItem) {
        let didInsert = historyQueue.sync {
            if let latest = history.first, latest.timestamp >= ClipboardHistoryLimits.cutoff(), latest.hasSamePayload(as: item) {
                return false
            }

            history.insert(item, at: 0)
            history = ClipboardHistoryLimits.retained(history)
            return true
        }

        if didInsert {
            postHistoryUpdated()
            saveHistoryAsync()
        }
    }

    /// Drops clips older than the retention window and persists the pruned list when anything changed.
    func pruneExpiredHistory() {
        let earliest = ClipboardHistoryLimits.cutoff()
        let changed = historyQueue.sync {
            let previousCount = history.count
            history.removeAll { $0.timestamp < earliest }
            return history.count != previousCount
        }
        if changed {
            postHistoryUpdated()
            saveHistoryAsync()
        }
    }

    /// Persists a confirmed single-clip or clear-all removal before pruning in-memory history.
    func removeHistory(_ removal: ClipboardHistoryRemoval, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        persistenceQueue.async { [self] in
            let snapshot = getHistory()
            let removedIDs: Set<UUID>
            let replaceUnreadableArchive: Bool
            switch removal {
            case let .item(id):
                removedIDs = [id]
                replaceUnreadableArchive = false
            case .all:
                removedIDs = Set(snapshot.map(\.id))
                replaceUnreadableArchive = true
            }

            let retained = snapshot.filter { !removedIDs.contains($0.id) }
            do {
                try persistHistory(retained, replaceUnreadableArchive: replaceUnreadableArchive)
                storageWritesAllowed = true
                if case .all = removal {
                    // A clear also removes image files an unreadable archive or a crash left behind.
                    removeUnreferencedImages(keeping: persistedImageIDs)
                }
                // Copies arriving during the write have different identities and must survive it.
                historyQueue.sync { history.removeAll { removedIDs.contains($0.id) } }
                // Apply the local removal and selection before observers can publish a refreshed search.
                postHistoryUpdated { completion(true) }
            } catch {
                logStorageFailure(error, operation: "remove")
                // `DispatchQueue.main` is main-actor isolated even though Swift cannot infer it through the closure.
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(false) } }
            }
        }
    }

    /// Searches history and returns matching clips ordered by relevance and recency.
    func searchHistory(query: String) -> [ClipboardItem] {
        searchHistoryWithMatches(query: query).map(\.item)
    }

    /// Searches history returning full match results (score + indices) to avoid duplicate fuzzy matching.
    /// Empty or whitespace-only queries bypass `ClipSearchIndex` and return snapshot order with zero scores.
    /// `isCancelled` lets a newer keystroke stop this search: the result is then empty, and the caller
    /// is expected to discard it.
    func searchHistoryWithMatches(query: String, isCancelled: () -> Bool = { false }) -> [ClipboardSearchMatch] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = getHistory()

        guard !trimmedQuery.isEmpty else {
            return snapshot.map { ClipboardSearchMatch(item: $0, score: 0, matchedIndices: []) }
        }
        return searchIndex.search(trimmedQuery, in: snapshot, isCancelled: isCancelled)
    }

    /// Writes a coalesced save now instead of after its delay, and drains other queued persistence work.
    /// App shutdown calls it so the newest copies are not lost; tests call it for deterministic writes.
    func flushPendingPersistence() {
        persistenceQueue.sync {
            guard let save = pendingSave else { return }
            save.cancel()
            runPendingSave()
        }
    }

    // MARK: - Persistence Internals

    /// Triggers immediate index eviction for departed clips, then runs optional main-actor state updates
    /// before posting `historyDidUpdate` so observers see consistent selection and removal state.
    private func postHistoryUpdated(beforeNotification: (@MainActor @Sendable () -> Void)? = nil) {
        searchIndex.historyDidChange { [weak self] in self?.getHistory() ?? [] }
        DispatchQueue.main.async {
            beforeNotification?()
            NotificationCenter.default.post(name: Self.historyDidUpdate, object: nil)
        }
    }

    /// Schedules one save for every change made within `saveCoalescingDelay`. The save reads history
    /// when it runs, so it always writes the newest state.
    private func saveHistoryAsync() {
        persistenceQueue.async { [self] in
            guard pendingSave == nil else { return }
            let save = DispatchWorkItem { [self] in runPendingSave() }
            pendingSave = save
            persistenceQueue.asyncAfter(deadline: .now() + Self.saveCoalescingDelay, execute: save)
        }
    }

    /// Runs on `persistenceQueue`, from the delayed work item or from a flush.
    private func runPendingSave() {
        pendingSave = nil
        guard storageWritesAllowed else { return }
        // A save queued during startup must include history loaded ahead of it.
        do {
            try persistHistory(getHistory())
        } catch {
            logStorageFailure(error, operation: "save")
        }
    }

    /// Writes new image files first and the archive second, and deletes stale image files last. A crash
    /// at any point leaves an archive whose images all exist; extra files are swept on the next load.
    private func persistHistory(_ snapshot: [ClipboardItem], replaceUnreadableArchive: Bool = false) throws {
        let signpost = PerformanceSignposts.begin(PerformanceSignposts.Name.historySave)
        defer { signpost.end() }
        // Only an explicitly confirmed clear can replace an unreadable archive.
        guard storageWritesAllowed || replaceUnreadableArchive, let storageURL, let imageStore else { throw ClipboardStorageError.unavailable }
        let data = try ClipboardHistoryArchive.encode(snapshot)
        guard data.count <= ClipboardHistoryLimits.archiveReadLimit else { throw ClipboardStorageError.archiveTooLarge }
        // A folder deleted while the app runs took the files with it; writing every image again keeps the
        // archive from naming files that no longer exist.
        if !imageStore.directoryExists {
            persistedImageIDs.removeAll()
        }
        var archivedImageIDs = Set<UUID>()
        var writtenImageIDs = Set<UUID>()
        for item in snapshot where item.contentType == .image {
            // Checked first, so a save never reads back an image file that is already on disk.
            if persistedImageIDs.contains(item.id) {
                archivedImageIDs.insert(item.id)
                continue
            }
            // Nil or a failed read means the bytes already left memory and their file is gone or changed:
            // that clip cannot be saved again here, and it must not block the others. The next load drops
            // a missing file and reads a changed one as it then is.
            let bytes: Data?
            do {
                bytes = try item.imageBytes()
            } catch {
                logger.error("Clipboard history reread image failed: clip=\(item.id, privacy: .public) \(ClipboardImagePayload.failureSummary(error), privacy: .public)")
                continue
            }
            guard let bytes else { continue }
            try imageStore.write(bytes, for: item.id)
            archivedImageIDs.insert(item.id)
            writtenImageIDs.insert(item.id)
        }
        try fileSystem.writePrivateFile(data, to: storageURL)
        // After the archive, so a failed save leaves every new clip holding its own bytes.
        releaseImageBytes(of: writtenImageIDs, to: imageStore)
        let staleImageIDs = persistedImageIDs.subtracting(archivedImageIDs)
        persistedImageIDs = archivedImageIDs
        for id in staleImageIDs {
            do {
                try imageStore.remove(id)
            } catch {
                // The archive no longer names the file, so the next load's sweep retries the delete.
                logStorageFailure(error, operation: "remove image")
            }
        }
    }

    /// Swaps each clip's in-memory image for a reference to the file just written, so history no longer
    /// holds bytes it can read back. Matched by id, so copies that arrived during the save keep theirs.
    private func releaseImageBytes(of ids: Set<UUID>, to store: ClipboardImageStore) {
        guard !ids.isEmpty else { return }
        historyQueue.sync {
            for index in history.indices where ids.contains(history[index].id) {
                history[index] = history[index].withStoredImage(in: store)
            }
        }
    }

    /// A failed sweep only leaves unreferenced files behind, so it is logged and never blocks history.
    private func removeUnreferencedImages(keeping kept: Set<UUID>) {
        do {
            try imageStore?.removeAll(except: kept)
        } catch {
            logStorageFailure(error, operation: "sweep images")
        }
    }

    /// Loads persisted history off-thread and prepends any clips captured during startup ahead of it,
    /// deduplicating only across the boundary between startup captures and the newest archived clip.
    private func loadHistoryAsync() {
        persistenceQueue.async { [weak self] in
            guard let self else { return }
            let (loaded, pruned) = loadHistoryFromDisk()
            historyQueue.sync {
                // Copies captured during startup are newer than everything on disk.
                let duplicateBoundary = self.history.last.map { loaded.first?.hasSamePayload(as: $0) == true } ?? false
                let olderItems = duplicateBoundary ? loaded.dropFirst() : loaded[...]
                self.history = ClipboardHistoryLimits.retained(self.history + olderItems)
            }
            if pruned {
                saveHistoryAsync()
            }
            postHistoryUpdated()
        }
    }

    /// Loads persisted history synchronously on `persistenceQueue` for callers requiring populated state after `init`.
    private func loadHistorySync() {
        let (loaded, pruned) = persistenceQueue.sync { loadHistoryFromDisk() }
        historyQueue.sync {
            history = loaded
        }
        if pruned {
            saveHistoryAsync()
        }
    }

    /// `pruned` asks for a save: clips were dropped, or the archive was written by an earlier version and
    /// its inline images must move to their own files.
    private func loadHistoryFromDisk() -> (items: [ClipboardItem], pruned: Bool) {
        let signpost = PerformanceSignposts.begin(PerformanceSignposts.Name.historyLoad)
        defer { signpost.end() }
        guard storageWritesAllowed, let storageURL, let imageStore else { return ([], false) }

        do {
            guard let data = try fileSystem.readPrivateFile(at: storageURL, maximumBytes: ClipboardHistoryLimits.archiveReadLimit) else {
                // Sweep orphaned image files left behind if the archive itself was deleted.
                removeUnreferencedImages(keeping: [])
                return ([], false)
            }
            let restored = try ClipboardHistoryArchive.restore(ClipboardHistoryArchive.decode(data), images: imageStore)
            persistedImageIDs = restored.storedImageIDs
            removeUnreferencedImages(keeping: restored.storedImageIDs)
            let retained = ClipboardHistoryLimits.retained(restored.items)
            return (retained, restored.needsRewrite || retained.count != restored.items.count)
        } catch {
            // A failed migration must not let later copies overwrite the old archive.
            storageWritesAllowed = false
            logStorageFailure(error, operation: "load")
            return ([], false)
        }
    }

    /// Ensures the owner-only storage directory exists, disabling writes instead of crashing if setup fails.
    private func prepareStorage() {
        guard let folder = storageURL?.deletingLastPathComponent() else {
            logger.error("Clipboard storage directory is unavailable")
            storageWritesAllowed = false
            return
        }
        guard !fileSystem.fileExists(atPath: folder.path) else { return }
        do {
            try fileSystem.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: Self.privateDirectoryMode])
        } catch {
            logStorageFailure(error, operation: "prepare")
            storageWritesAllowed = false
        }
    }

    /// Logs only operation name, error domain, and numeric code so clip contents and paths never enter OSLog.
    private func logStorageFailure(_ error: Error, operation: String) {
        let failure = error as NSError
        logger.error("Clipboard history \(operation, privacy: .public) failed: \(failure.domain, privacy: .public) \(failure.code, privacy: .public)")
    }
}
