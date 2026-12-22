// Shared coalesced persistence driver for owner-only files backed by `WMPlatform.PrivateFileStore`.
//
// Centralizes the fail-closed `.healthy` / `.corruptPreserved` / `.refusedUnsafe` lifecycle,
// generation-ordered background writes, sticky `.unsafe` draining across synchronous quit flushes,
// and static OSLog hygiene so `AppUsageStore` and `RecentApplicationsStore` cannot drift apart.

import Foundation
import OSLog
import WMPlatform

/// Fail-closed persistence mode shared by search stores backed by `WMPlatform.PrivateFileStore`.
enum PrivateFilePersistenceState: Equatable, Sendable {
    case healthy
    /// Corrupt payloads stay untouched on disk until an explicit caller mutation opts into overwriting.
    case corruptPreserved
    /// Terminal fail-closed state for the session once `PrivateFileStore` flags an unsafe path.
    case refusedUnsafe
}

/// Manages debounced and immediate atomic writes over `WMPlatform.PrivateFileStore` for one store.
/// Main-actor isolated by target default so revisions, tasks, and state transitions stay single-threaded.
final class CoalescedPrivateFileWriter {
    /// Per-store storage limits, queue metadata, and static log labels (never paths or payloads).
    struct Policy: Sendable {
        let tempPrefix: String
        let maxBytes: Int
        let saveDelay: Duration
        let queueLabel: String
        let logCategory: String
        let operationPrefix: String
        let label: String
    }

    /// Selects between debounced background persistence and immediate dispatch.
    enum SaveMode {
        case coalesced
        case immediate
    }

    private struct PreparedWrite {
        let targetURL: URL
        let data: Data
        let generation: UInt64
        let revision: UInt64
    }

    /// Completed disk write metadata handed across `ioQueue` so quit flushes adopt finished results.
    private nonisolated struct WriteRecord: Sendable {
        let generation: UInt64
        let revision: UInt64
        let outcome: PrivateFileStore.WriteOutcome
    }

    /// Holds the latest unread write result on `ioQueue` while keeping `.unsafe` sticky until drained.
    ///
    /// `@unchecked Sendable` is safe because callers read and mutate `latest` exclusively on `ioQueue`.
    private final nonisolated class OutcomeBox: @unchecked Sendable {
        private var latest: WriteRecord?

        func record(_ next: WriteRecord) {
            if let existing = latest, existing.outcome == .unsafe, next.outcome != .unsafe {
                return
            }
            latest = next
        }

        func drain() -> WriteRecord? {
            defer { latest = nil }
            return latest
        }
    }

    private(set) var state: PrivateFilePersistenceState = .healthy
    /// Fires whenever `state` changes so `@Observable` owners mirror transitions into SwiftUI state.
    var onStateChange: ((PrivateFilePersistenceState) -> Void)?
    /// Pulls the latest encoded payload at write time so coalesced saves always capture newest edits.
    var encodeSnapshot: (() -> Data?)?

    private let storageURL: URL?
    private let policy: Policy
    /// Serializes disk writes so an earlier snapshot can never overwrite a later one.
    private let ioQueue: DispatchQueue
    private let outcomeBox = OutcomeBox()
    /// Logs static operation codes only; bundle paths and file contents never enter OSLog.
    private let logger: Logger

    private var pendingSaveTask: Task<Void, Never>?
    private var contentRevision: UInt64 = 0
    private var persistedRevision: UInt64 = 0
    private var writeGeneration: UInt64 = 0
    private var lastAppliedWriteGeneration: UInt64 = 0
    private var allowCorruptOverwrite = false

    private var hasUnsavedChanges: Bool {
        contentRevision != persistedRevision
    }

    private var canPersist: Bool {
        storageURL != nil && (state == .healthy || (state == .corruptPreserved && allowCorruptOverwrite))
    }

    /// Configures persistence (`storageURL == nil` keeps the owner strictly in memory for isolated tests).
    init(storageURL: URL?, policy: Policy) {
        self.storageURL = storageURL
        self.policy = policy
        ioQueue = DispatchQueue(label: policy.queueLabel, qos: .utility)
        logger = Logger(subsystem: LogSubsystem.name, category: policy.logCategory)
    }

    /// Isolated so teardown cancels any waiting save cleanly on the main actor.
    isolated deinit {
        pendingSaveTask?.cancel()
    }

    /// Reads and validates the backing file once during startup, classifying corrupt and unsafe states.
    func load<Value: Sendable>(decode: (Data) -> Value?) -> Value? {
        guard let storageURL else { return nil }
        switch PrivateFileStore.readDecoded(
            from: storageURL,
            maxBytes: policy.maxBytes,
            decode: decode
        ) {
        case .missing:
            setState(.healthy)
            return nil
        case let .valid(value):
            setState(.healthy)
            return value
        case .corrupt:
            setState(.corruptPreserved)
            logger.error("Ignoring corrupt \(self.policy.label, privacy: .public) file: operation=\(self.policy.operationPrefix, privacy: .public)-load")
            return nil
        case .unsafe:
            setState(.refusedUnsafe)
            logger.error("Refused unsafe \(self.policy.label, privacy: .public) file: operation=\(self.policy.operationPrefix, privacy: .public)-load")
            return nil
        }
    }

    /// Advances the dirty revision and dispatches or coalesces a write when persistence is permitted.
    /// Setting `allowCorruptOverwrite` opts this mutation into replacing a `.corruptPreserved` file.
    func markDirty(mode: SaveMode, allowCorruptOverwrite: Bool = false) {
        contentRevision &+= 1
        enableCorruptOverwriteIfRequested(allowCorruptOverwrite)
        guard canPersist else { return }
        switch mode {
        case .coalesced:
            scheduleSave()
        case .immediate:
            persistImmediately()
        }
    }

    /// Reschedules a coalesced retry when an earlier write or passive seed left unsaved edits behind.
    func scheduleRetryIfDirty(allowCorruptOverwrite: Bool = false) {
        enableCorruptOverwriteIfRequested(allowCorruptOverwrite)
        guard canPersist, hasUnsavedChanges else { return }
        scheduleSave()
    }

    /// Cancels delayed saves, drains any finished background outcome before checking `.refusedUnsafe`,
    /// and writes synchronously if unsaved edits remain.
    func flush() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard storageURL != nil else { return }

        let box = outcomeBox
        if let drained = ioQueue.sync(execute: { box.drain() }) {
            applyOutcome(drained, operationSuffix: "save")
        }
        guard let prepared = prepareWrite(operationSuffix: "flush") else { return }
        let policy = policy
        let outcome = ioQueue.sync {
            PrivateFileStore.write(prepared.data, to: prepared.targetURL, tempPrefix: policy.tempPrefix, maxBytes: policy.maxBytes)
        }
        applyOutcome(
            WriteRecord(generation: prepared.generation, revision: prepared.revision, outcome: outcome),
            operationSuffix: "flush"
        )
    }

    // MARK: - Internals

    private func enableCorruptOverwriteIfRequested(_ allow: Bool) {
        if allow, state == .corruptPreserved {
            allowCorruptOverwrite = true
        }
    }

    private func setState(_ next: PrivateFilePersistenceState) {
        guard state != next else { return }
        state = next
        onStateChange?(next)
    }

    private func scheduleSave() {
        guard pendingSaveTask == nil else { return }
        let delay = policy.saveDelay
        pendingSaveTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                // Cancelled because a flush or immediate write took over.
                return
            }
            // A flush can cancel after sleep ends and before this resumes; clearing `pendingSaveTask`
            // without checking cancellation could drop a newer scheduled save.
            guard !Task.isCancelled, let self else { return }
            pendingSaveTask = nil
            persistImmediately()
        }
    }

    private func prepareWrite(operationSuffix: String) -> PreparedWrite? {
        guard canPersist, hasUnsavedChanges, let targetURL = storageURL else { return nil }
        guard let encodeSnapshot else {
            assertionFailure("CoalescedPrivateFileWriter.encodeSnapshot must be configured before persistence runs")
            return nil
        }
        guard let data = encodeSnapshot() else {
            logger.error("Refused invalid \(self.policy.label, privacy: .public) snapshot: operation=\(self.policy.operationPrefix, privacy: .public)-\(operationSuffix, privacy: .public)")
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
        guard let prepared = prepareWrite(operationSuffix: "save") else { return }
        let box = outcomeBox
        let policy = policy
        ioQueue.async { [weak self] in
            let outcome = PrivateFileStore.write(
                prepared.data,
                to: prepared.targetURL,
                tempPrefix: policy.tempPrefix,
                maxBytes: policy.maxBytes
            )
            let record = WriteRecord(generation: prepared.generation, revision: prepared.revision, outcome: outcome)
            box.record(record)
            Task { @MainActor [weak self] in
                self?.applyOutcome(record, operationSuffix: "save")
            }
        }
    }

    private func applyOutcome(_ record: WriteRecord, operationSuffix: String) {
        // Unsafe refusal is terminal for the session even if another in-flight write succeeded meanwhile.
        guard state != .refusedUnsafe,
              record.outcome == .unsafe || record.generation > lastAppliedWriteGeneration
        else { return }
        lastAppliedWriteGeneration = max(lastAppliedWriteGeneration, record.generation)

        switch record.outcome {
        case .unsafe:
            allowCorruptOverwrite = false
            pendingSaveTask?.cancel()
            pendingSaveTask = nil
            setState(.refusedUnsafe)
            logger.error("Refused unsafe \(self.policy.label, privacy: .public) path: operation=\(self.policy.operationPrefix, privacy: .public)-\(operationSuffix, privacy: .public)")
        case .written:
            persistedRevision = max(persistedRevision, record.revision)
            allowCorruptOverwrite = false
            setState(.healthy)
            if !hasUnsavedChanges {
                pendingSaveTask?.cancel()
                pendingSaveTask = nil
            }
        case .failed:
            logger.error("Failed to save \(self.policy.label, privacy: .public) file: operation=\(self.policy.operationPrefix, privacy: .public)-\(operationSuffix, privacy: .public)")
        }
    }
}
