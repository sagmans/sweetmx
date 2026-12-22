// Fail-closed, owner-only (`0600`) usage frequency store driving weighted search and inspector UI.
//
// Delegates `WMPlatform.PrivateFileStore` I/O, coalescing, and fail-closed FSM state to
// `CoalescedPrivateFileWriter` with `5 s` coalesced pick saves, immediate explicit resets, zero
// app-path logging, and optional in-memory storage for tests.

import Foundation
import Observation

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

    /// Mirrors `PrivateFilePersistenceState` so corrupt files stay untouched until user action
    /// and unsafe paths block all reads and writes for the session.
    typealias PersistenceState = PrivateFilePersistenceState

    private static let writerPolicy = CoalescedPrivateFileWriter.Policy(
        tempPrefix: AppUsageSnapshot.Limit.tempPrefix,
        maxBytes: AppUsageSnapshot.Limit.maxBytes,
        saveDelay: AppUsageSnapshot.Limit.saveCoalesceDelay,
        queueLabel: "sweetmx.appUsage.io",
        logCategory: "ranking",
        operationPrefix: "app-usage",
        label: "app usage"
    )

    private(set) var snapshot: AppUsageSnapshot = .empty
    private(set) var persistenceState: PersistenceState = .healthy
    private(set) var isTrackingPaused: Bool
    private(set) var rankingWeights: AppRankingWeights = .empty
    /// Bumped on explicit clock refreshes so retained inspector windows recompute relative dates and weights.
    private(set) var displayRefreshRevision: UInt64 = 0

    /// Notifies `SearchService` whenever effective weights change (load, pick, reset, prune, show).
    @ObservationIgnored var onWeightsChanged: ((AppRankingWeights) -> Void)?

    @ObservationIgnored private let preferences: UserDefaults?
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let writer: CoalescedPrivateFileWriter

    /// Configures usage persistence (`storageURL == nil` keeps history in memory; `preferences == nil` isolates pause state).
    init(
        storageURL: URL? = AppUsageStore.defaultStorageURL(),
        preferences: UserDefaults? = .standard,
        clock: @escaping () -> Date = Date.init,
        onWeightsChanged: ((AppRankingWeights) -> Void)? = nil
    ) {
        self.preferences = preferences
        self.clock = clock
        self.onWeightsChanged = onWeightsChanged
        writer = CoalescedPrivateFileWriter(storageURL: storageURL, policy: Self.writerPolicy)
        isTrackingPaused = preferences?.bool(forKey: Self.trackingPausedKey) ?? false
        writer.onStateChange = { [weak self] state in
            self?.persistenceState = state
        }
        writer.encodeSnapshot = { [weak self] in
            self?.snapshot.encode()
        }
        if let loaded = writer.load(decode: AppUsageSnapshot.decode(from:)) {
            snapshot = loaded
        }
        publishWeights()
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
        publishWeights()
        writer.markDirty(mode: .coalesced)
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
        applyImmediateMutation(.empty, allowCorruptOverwrite: true)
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
        writer.flush()
    }

    // MARK: - Internals

    private func applyImmediateMutation(_ next: AppUsageSnapshot, allowCorruptOverwrite: Bool = false) {
        snapshot = next
        publishWeights()
        writer.markDirty(mode: .immediate, allowCorruptOverwrite: allowCorruptOverwrite)
    }

    private func publishWeights() {
        let next = snapshot.rankingWeights(at: clock())
        guard next != rankingWeights else { return }
        rankingWeights = next
        onWeightsChanged?(next)
    }
}
