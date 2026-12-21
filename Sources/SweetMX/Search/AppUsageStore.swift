// Fail-closed, owner-only (`0600`) usage frequency store driving weighted search and inspector UI.
//
// Reads and writes solely through `WMPlatform.PrivateFileStore` with `5 s` coalesced pick saves,
// immediate explicit resets, zero app-path logging, and optional in-memory storage for tests.

import Foundation
import Observation
import OSLog
import WMPlatform

/// Snapshot row presented by ranking visibility surfaces (`AppRankingInspectorView`).
struct AppUsageRecord: Identifiable, Equatable, Sendable {
    let bundlePath: String
    let totalPicks: Int
    let effectiveWeight: Double
    let lastPickedAt: Date

    var id: String {
        bundlePath
    }
}

/// Manages local-only SweetMX app pick counts, exponential decay weights, and tracking pause state.
@Observable
final class AppUsageStore {
    /// Preference key synchronized with `AppSettingsSnapshot` so tracking pause survives Clear All and reinstalls.
    static let trackingPausedKey = "AppRanking.trackingPaused"

    /// Default owner-only archive path inside SweetMX's Application Support folder.
    static func defaultStorageURL() -> URL {
        AppDataLocation.directoryURL().appendingPathComponent(AppUsageSnapshot.Limit.fileName)
    }

    /// Mirrors `AppSettingsStore` fail-closed semantics so corrupt files stay untouched until user action
    /// and unsafe paths block all reads and writes for the session.
    enum PersistenceState: Equatable, Sendable {
        case healthy
        case corruptPreserved
        case refusedUnsafe
    }

    private(set) var snapshot: AppUsageSnapshot = .empty
    private(set) var persistenceState: PersistenceState = .healthy
    private(set) var isTrackingPaused: Bool
    private(set) var rankingWeights: AppRankingWeights = .empty
    /// Bumped on explicit clock refreshes so retained inspector windows recompute relative dates and weights.
    private(set) var displayRefreshRevision: UInt64 = 0

    /// Notifies `SearchService` whenever effective weights change (load, pick, reset, prune, show).
    @ObservationIgnored var onWeightsChanged: ((AppRankingWeights) -> Void)?

    /// Write caller tag selecting the log message while sharing one snapshot-encoding guard.
    private enum WritePhase {
        case immediate
        case flush
    }

    private struct PreparedWrite {
        let targetURL: URL
        let data: Data
        let generation: UInt64
        let revision: UInt64
    }

    /// Completed disk write metadata transferred across `ioQueue` so synchronous flushes adopt finished results.
    private struct CompletedWrite: Sendable {
        let writeGeneration: UInt64
        let contentRevision: UInt64
        let outcome: PrivateFileStore.WriteOutcome
    }

    /// Carries the latest completed `ioQueue` write so `flushPendingPersistence()` applies state synchronously.
    /// Once an `.unsafe` outcome occurs on `ioQueue`, later non-`.unsafe` results cannot overwrite it unread.
    private final nonisolated class WriteOutcomeBox: @unchecked Sendable {
        private var latest: CompletedWrite?

        func record(_ next: CompletedWrite) {
            if let existing = latest, case .unsafe = existing.outcome, next.outcome != .unsafe {
                return
            }
            latest = next
        }

        func take() -> CompletedWrite? {
            let current = latest
            latest = nil
            return current
        }
    }

    @ObservationIgnored private let storageURL: URL?
    @ObservationIgnored private let preferences: UserDefaults?
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "sweetmx.appUsage.io", qos: .utility)
    @ObservationIgnored private let outcomeBox = WriteOutcomeBox()
    @ObservationIgnored private let logger = Logger(subsystem: LogSubsystem.name, category: "ranking")
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private var contentRevision: UInt64 = 0
    @ObservationIgnored private var persistedRevision: UInt64 = 0
    @ObservationIgnored private var writeGeneration: UInt64 = 0
    @ObservationIgnored private var lastAppliedWriteGeneration: UInt64 = 0
    @ObservationIgnored private var allowCorruptOverwrite = false

    private var hasUnsavedChanges: Bool {
        contentRevision != persistedRevision
    }

    private var canPersist: Bool {
        storageURL != nil && (persistenceState == .healthy || (persistenceState == .corruptPreserved && allowCorruptOverwrite))
    }

    /// Configures usage persistence (`storageURL == nil` keeps history in memory; `preferences == nil` isolates pause state).
    init(
        storageURL: URL? = AppUsageStore.defaultStorageURL(),
        preferences: UserDefaults? = .standard,
        clock: @escaping () -> Date = Date.init,
        onWeightsChanged: ((AppRankingWeights) -> Void)? = nil
    ) {
        self.storageURL = storageURL
        self.preferences = preferences
        self.clock = clock
        self.onWeightsChanged = onWeightsChanged
        isTrackingPaused = preferences?.bool(forKey: Self.trackingPausedKey) ?? false
        loadFromDisk()
        publishWeights()
    }

    isolated deinit {
        pendingSaveTask?.cancel()
    }

    /// Returns the active clock timestamp so callers evaluate decay on the store's timeline.
    func currentDate() -> Date {
        clock()
    }

    /// Evaluates usage records at `now` (defaulting to `clock()`) for inspector and detail UI.
    func records(at now: Date? = nil) -> [AppUsageRecord] {
        // Subscribe callers inside Observation blocks so explicit clock refreshes update weights and relative dates.
        _ = displayRefreshRevision
        let evaluationDate = now ?? clock()
        return snapshot.entries.map { path, entry in
            AppUsageRecord(
                bundlePath: path,
                totalPicks: entry.totalPicks,
                effectiveWeight: entry.effectiveWeight(at: evaluationDate),
                lastPickedAt: entry.lastPickedAt
            )
        }
    }

    /// Returns the raw stored usage entry for a bundle path when present.
    func entry(for bundlePath: String) -> AppUsageEntry? {
        snapshot.entries[bundlePath]
    }

    /// Increments frequency weight for a SweetMX-initiated app launch unless tracking is paused or history is locked.
    func recordPick(bundlePath: String) {
        guard !isTrackingPaused, persistenceState != .refusedUnsafe else { return }
        let updated = snapshot.recordingPick(bundlePath: bundlePath, at: clock())
        guard updated != snapshot else { return }
        snapshot = updated
        contentRevision &+= 1
        publishWeights()
        scheduleCoalescedSave()
    }

    /// Clears history for one app immediately unless history is locked unsafe, keeping `isTrackingPaused` intact.
    func reset(bundlePath: String) {
        guard persistenceState != .refusedUnsafe else { return }
        let updated = snapshot.removing(bundlePath: bundlePath)
        guard updated != snapshot else { return }
        applyImmediateMutation(updated)
    }

    /// Clears all ranking history immediately unless history is locked unsafe, keeping `isTrackingPaused` intact.
    func clearAll() {
        guard persistenceState != .refusedUnsafe,
              snapshot != .empty || persistenceState == .corruptPreserved
        else { return }
        if persistenceState == .corruptPreserved {
            allowCorruptOverwrite = true
        }
        applyImmediateMutation(.empty)
    }

    /// Drops stale entries whose bundle path is missing from a complete index scan.
    func pruneMissing(validBundlePaths: Set<String>) {
        // Never overwrite an unreadable or locked disk file during background scan convergence.
        guard persistenceState == .healthy else { return }
        let updated = snapshot.pruning(keeping: validBundlePaths)
        guard updated != snapshot else { return }
        applyImmediateMutation(updated)
    }

    /// Refreshes quantized search weights and inspector display revision against the current clock without writing disk.
    func refreshWeights() {
        displayRefreshRevision &+= 1
        publishWeights()
    }

    /// Toggles pick recording while persisting the preference via `AppSettingsStore`'s defaults observer.
    func setTrackingPaused(_ paused: Bool) {
        guard isTrackingPaused != paused else { return }
        isTrackingPaused = paused
        preferences?.set(paused, forKey: Self.trackingPausedKey)
    }

    /// Cancels delayed saves, drains any finished background write, and flushes pending edits before quit.
    func flushPendingPersistence() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard storageURL != nil, persistenceState != .refusedUnsafe else { return }

        // Synchronize any completed async write outcome before checking whether exit still owes a write.
        let box = outcomeBox
        let drained = ioQueue.sync { box.take() }
        if let drained {
            applyWriteOutcome(drained, allowReschedule: false)
        }

        guard let prepared = prepareWrite(phase: .flush) else { return }
        let outcome = ioQueue.sync {
            PrivateFileStore.write(
                prepared.data,
                to: prepared.targetURL,
                tempPrefix: AppUsageSnapshot.Limit.tempPrefix,
                maxBytes: AppUsageSnapshot.Limit.maxBytes
            )
        }
        applyWriteOutcome(
            CompletedWrite(
                writeGeneration: prepared.generation,
                contentRevision: prepared.revision,
                outcome: outcome
            ),
            allowReschedule: false
        )
    }

    // MARK: - Persistence Internals

    private func loadFromDisk() {
        guard let storageURL else { return }
        switch PrivateFileStore.readDecoded(
            from: storageURL,
            maxBytes: AppUsageSnapshot.Limit.maxBytes,
            decode: AppUsageSnapshot.decode(from:)
        ) {
        case .missing:
            persistenceState = .healthy
        case let .valid(loaded):
            snapshot = loaded
            persistenceState = .healthy
        case .corrupt:
            persistenceState = .corruptPreserved
            logger.error("Ignoring corrupt app usage file: operation=app-usage-load")
        case .unsafe:
            persistenceState = .refusedUnsafe
            logger.error("Refused unsafe app usage file: operation=app-usage-load")
        }
    }

    private func applyImmediateMutation(_ next: AppUsageSnapshot) {
        snapshot = next
        contentRevision &+= 1
        publishWeights()
        persistImmediately()
    }

    private func scheduleCoalescedSave() {
        guard canPersist, hasUnsavedChanges, pendingSaveTask == nil else { return }
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: AppUsageSnapshot.Limit.saveCoalesceDelay)
            guard !Task.isCancelled, let self else { return }
            pendingSaveTask = nil
            persistImmediately()
        }
    }

    private func prepareWrite(phase: WritePhase) -> PreparedWrite? {
        guard canPersist, hasUnsavedChanges, let targetURL = storageURL else { return nil }
        guard let data = snapshot.encode() else {
            switch phase {
            case .immediate:
                logger.error("Refused invalid app usage snapshot: operation=app-usage-save")
            case .flush:
                logger.error("Refused invalid app usage snapshot: operation=app-usage-flush")
            }
            return nil
        }
        writeGeneration &+= 1
        return PreparedWrite(
            targetURL: targetURL,
            data: data,
            generation: writeGeneration,
            revision: contentRevision
        )
    }

    private func persistImmediately() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard let prepared = prepareWrite(phase: .immediate) else { return }
        let box = outcomeBox
        ioQueue.async { [weak self] in
            let outcome = PrivateFileStore.write(
                prepared.data,
                to: prepared.targetURL,
                tempPrefix: AppUsageSnapshot.Limit.tempPrefix,
                maxBytes: AppUsageSnapshot.Limit.maxBytes
            )
            let completed = CompletedWrite(
                writeGeneration: prepared.generation,
                contentRevision: prepared.revision,
                outcome: outcome
            )
            box.record(completed)
            Task { @MainActor [weak self] in
                self?.applyWriteOutcome(completed)
            }
        }
    }

    private func applyWriteOutcome(_ completed: CompletedWrite, allowReschedule: Bool = true) {
        // Session unsafe refusal is terminal even if a concurrent background write succeeded meanwhile.
        guard persistenceState != .refusedUnsafe else { return }
        if case .unsafe = completed.outcome {
            lastAppliedWriteGeneration = max(lastAppliedWriteGeneration, completed.writeGeneration)
            persistenceState = .refusedUnsafe
            allowCorruptOverwrite = false
            pendingSaveTask?.cancel()
            pendingSaveTask = nil
            logger.error("Refused unsafe app usage path: operation=app-usage-save")
            return
        }

        guard completed.writeGeneration > lastAppliedWriteGeneration else { return }
        lastAppliedWriteGeneration = completed.writeGeneration

        switch completed.outcome {
        case .written:
            persistedRevision = max(persistedRevision, completed.contentRevision)
            persistenceState = .healthy
            allowCorruptOverwrite = false
            // Picks made while overwriting a corrupt file wait until the overwrite succeeds, then schedule flush.
            if allowReschedule, hasUnsavedChanges {
                scheduleCoalescedSave()
            }
        case .unsafe:
            break
        case .failed:
            logger.error("Failed to save app usage archive: operation=app-usage-save")
        }
    }

    private func publishWeights() {
        let next = snapshot.rankingWeights(at: clock())
        guard next != rankingWeights else { return }
        rankingWeights = next
        onWeightsChanged?(next)
    }
}
