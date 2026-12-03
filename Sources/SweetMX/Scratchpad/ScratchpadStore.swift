// Hardened fail-closed persistence for Quick Scratchpad (`scratchpad.md`).
//
// Reads and writes plain UTF-8 Markdown under `~/Library/Application Support/SweetMX/scratchpad.md`
// through `WMPlatform.PrivateFileStore` (`0700` dir, `0600` file, `O_NOFOLLOW`, `st_nlink == 1`,
// `fsync`, `renameat`). Coalesces rapid edits on a dedicated serial queue off the typing hot path,
// tracks monotonic content and load generations so in-flight writes can neither drop newer edits
// nor clobber freshly recovered state, and pauses writes fail-closed above 512 KiB.

import Foundation
import OSLog
import WMPlatform

/// Durable, fail-closed storage controller for Quick Scratchpad's single Markdown file.
final class ScratchpadStore {
    nonisolated static let fileName = "scratchpad.md"
    nonisolated static let bytesPerKiB = 1024
    nonisolated static let maxKiB = 512
    nonisolated static let maxBytes = maxKiB * bytesPerKiB
    nonisolated static let tempPrefix = ".scratchpad-"
    nonisolated static let autosaveDelay: Duration = .milliseconds(200)

    private nonisolated static let ioQueueLabel = "com.sagmans.sweetmx.scratchpad.io"
    private nonisolated static let logCategory = "scratchpad-store"

    /// Fail-closed persistence state driving editability and recovery banners.
    enum LoadState: Equatable, Sendable {
        case loading
        case active
        case overLimit(byteCount: Int)
        case corrupt
        case refusedUnsafe

        /// Whether edits are permitted in memory in this state (even while over-limit writes pause).
        var isEditable: Bool {
            switch self {
            case .active, .overLimit: true
            case .loading, .corrupt, .refusedUnsafe: false
            }
        }
    }

    private struct WriteTicket: Sendable {
        let data: Data
        let contentRevision: UInt64
        let writeGeneration: UInt64
        let loadGeneration: UInt64
    }

    /// Serial-queue-confined record of the most recent completed write so `flushSynchronously`
    /// can adopt an already in-flight result without double-writing or missing a failure.
    private final nonisolated class CompletedWriteBox: @unchecked Sendable {
        var latest: (writeGeneration: UInt64, outcome: PrivateFileStore.WriteOutcome)?
    }

    let fileURL: URL
    private let ioQueue = DispatchQueue(label: ScratchpadStore.ioQueueLabel, qos: .utility)
    private let completedWrite = CompletedWriteBox()
    private let logger = Logger(subsystem: LogSubsystem.name, category: ScratchpadStore.logCategory)

    private(set) var loadState: LoadState = .loading
    private(set) var latestText = ""
    private var hasUnsavedChanges = false
    private var autosaveTask: Task<Void, Never>?
    /// Monotonic epoch bumped whenever disk state is loaded, retried, or reset so stale callbacks drop.
    private var loadGeneration: UInt64 = 0
    /// Monotonic revision bumped on every text mutation so an earlier write cannot clear newer edits.
    private var contentRevision: UInt64 = 0
    /// Latest async ticket currently executing on `ioQueue`, if any.
    private var lastDispatchedTicket: WriteTicket?
    private var writeGeneration: UInt64 = 0
    private var lastAppliedWriteGeneration: UInt64 = 0
    private var inFlightWriteCount = 0

    /// Called whenever disk state or loaded text changes outside direct user keystrokes.
    var onStateChange: ((_ text: String, _ state: LoadState, _ replacedText: Bool) -> Void)?

    init(fileURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileURL = fileURL ?? AppDataLocation.directoryURL(fileManager: fileManager).appendingPathComponent(Self.fileName)
    }

    /// Isolated so teardown cancels any scheduled autosave cleanly on the main actor.
    isolated deinit {
        autosaveTask?.cancel()
        autosaveTask = nil
    }

    /// Loads `scratchpad.md` off the main actor so panel startup never blocks UI presentation.
    func loadAsync() {
        loadGeneration &+= 1
        lastDispatchedTicket = nil
        let generation = loadGeneration
        let targetURL = fileURL
        let maxBytes = Self.maxBytes
        loadState = .loading

        ioQueue.async { [weak self] in
            let outcome = PrivateFileStore.readDecoded(from: targetURL, maxBytes: maxBytes) {
                String(data: $0, encoding: .utf8)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.loadGeneration == generation else { return }
                    self.applyDecodedOutcome(outcome)
                }
            }
        }
    }

    /// Re-reads `scratchpad.md` synchronously when in a non-active state (or clean) to recover
    /// from external fixes such as `chmod 600` or trimming an oversized file on disk.
    @discardableResult
    func retryLoad() -> LoadState {
        guard !hasUnsavedChanges || !loadState.isEditable else {
            return loadState
        }
        autosaveTask?.cancel()
        autosaveTask = nil
        loadGeneration &+= 1
        lastDispatchedTicket = nil
        let targetURL = fileURL
        let maxBytes = Self.maxBytes
        let outcome = ioQueue.sync {
            PrivateFileStore.readDecoded(from: targetURL, maxBytes: maxBytes) {
                String(data: $0, encoding: .utf8)
            }
        }
        applyDecodedOutcome(outcome)
        return loadState
    }

    /// Explicitly overwrites a `.corrupt` file with a fresh empty `0600` scratchpad.
    ///
    /// Refused in every state other than `.corrupt` so unsafe paths can never be silently replaced.
    @discardableResult
    func startFresh() -> Bool {
        guard loadState == .corrupt else { return false }
        autosaveTask?.cancel()
        autosaveTask = nil
        loadGeneration &+= 1
        lastDispatchedTicket = nil
        let targetURL = fileURL
        let outcome = ioQueue.sync {
            PrivateFileStore.write(Data(), to: targetURL, tempPrefix: Self.tempPrefix, maxBytes: Self.maxBytes)
        }
        switch outcome {
        case .written:
            contentRevision &+= 1
            latestText = ""
            hasUnsavedChanges = false
            loadState = .active
            logger.info("Reset corrupt scratchpad after explicit confirmation: operation=scratchpad-start-fresh")
            onStateChange?(latestText, loadState, true)
            return true
        case .unsafe:
            loadState = .refusedUnsafe
            logger.error("Refused unsafe scratchpad path during start-fresh: operation=scratchpad-start-fresh")
            onStateChange?(latestText, loadState, false)
            return false
        case .failed:
            logger.error("Failed to reset corrupt scratchpad: operation=scratchpad-start-fresh")
            return false
        }
    }

    /// Records edited text and schedules a coalesced disk write when within the 512 KiB limit.
    func updateText(_ newText: String) {
        guard loadState.isEditable else { return }
        let byteCount = newText.utf8.count
        latestText = newText
        contentRevision &+= 1

        if byteCount > Self.maxBytes {
            autosaveTask?.cancel()
            autosaveTask = nil
            hasUnsavedChanges = true
            let nextState = LoadState.overLimit(byteCount: byteCount)
            if loadState != nextState {
                loadState = nextState
                logger.notice("Paused scratchpad saves over size limit: operation=scratchpad-edit bytes=\(byteCount, privacy: .public)")
                onStateChange?(latestText, loadState, false)
            }
            return
        }

        let previousState = loadState
        loadState = .active
        hasUnsavedChanges = true
        scheduleAutosave()
        if previousState != .active {
            onStateChange?(latestText, loadState, false)
        }
    }

    /// Synchronously flushes any pending valid edit and drains in-flight writes before hide, sleep,
    /// or process termination. Never touches disk when `.loading`, `.corrupt`, `.refusedUnsafe`, or
    /// `.overLimit`.
    func flushSynchronously() {
        autosaveTask?.cancel()
        autosaveTask = nil

        if loadState == .active, hasUnsavedChanges {
            if let inFlight = lastDispatchedTicket,
               inFlight.contentRevision == contentRevision,
               inFlight.loadGeneration == loadGeneration,
               inFlightWriteCount > 0
            {
                let box = completedWrite
                let completed = ioQueue.sync { box.latest }
                if let completed, completed.writeGeneration == inFlight.writeGeneration {
                    handleWriteOutcome(completed.outcome, ticket: inFlight, operation: "scratchpad-flush")
                    if completed.outcome != .failed {
                        return
                    }
                }
            }
            guard let ticket = prepareWriteTicket() else { return }
            let targetURL = fileURL
            let box = completedWrite
            let outcome = ioQueue.sync {
                let result = PrivateFileStore.write(ticket.data, to: targetURL, tempPrefix: Self.tempPrefix, maxBytes: Self.maxBytes)
                box.latest = (ticket.writeGeneration, result)
                return result
            }
            handleWriteOutcome(outcome, ticket: ticket, operation: "scratchpad-flush")
            return
        }

        if inFlightWriteCount > 0 {
            ioQueue.sync {}
        }
    }

    // MARK: - Internals

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.autosaveDelay)
            guard let self, !Task.isCancelled else { return }
            autosaveTask = nil
            dispatchPendingWrite()
        }
    }

    private func prepareWriteTicket() -> WriteTicket? {
        guard loadState == .active, hasUnsavedChanges else { return nil }
        let data = Data(latestText.utf8)
        guard data.count <= Self.maxBytes else {
            loadState = .overLimit(byteCount: data.count)
            onStateChange?(latestText, loadState, false)
            return nil
        }
        writeGeneration &+= 1
        let ticket = WriteTicket(
            data: data,
            contentRevision: contentRevision,
            writeGeneration: writeGeneration,
            loadGeneration: loadGeneration
        )
        lastDispatchedTicket = ticket
        return ticket
    }

    private func dispatchPendingWrite() {
        guard let ticket = prepareWriteTicket() else { return }
        let targetURL = fileURL
        let box = completedWrite
        inFlightWriteCount += 1

        ioQueue.async { [weak self] in
            let outcome = PrivateFileStore.write(ticket.data, to: targetURL, tempPrefix: Self.tempPrefix, maxBytes: Self.maxBytes)
            box.latest = (ticket.writeGeneration, outcome)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inFlightWriteCount = max(0, self.inFlightWriteCount - 1)
                    self.handleWriteOutcome(outcome, ticket: ticket, operation: "scratchpad-autosave")
                }
            }
        }
    }

    private func handleWriteOutcome(_ outcome: PrivateFileStore.WriteOutcome, ticket: WriteTicket, operation: String) {
        guard ticket.loadGeneration == loadGeneration,
              ticket.writeGeneration > lastAppliedWriteGeneration
        else { return }
        lastAppliedWriteGeneration = ticket.writeGeneration

        switch outcome {
        case .written:
            if ticket.contentRevision == contentRevision {
                hasUnsavedChanges = false
            }
        case .unsafe:
            autosaveTask?.cancel()
            autosaveTask = nil
            loadState = .refusedUnsafe
            logger.error("Refused unsafe scratchpad path: operation=\(operation, privacy: .public)")
            onStateChange?(latestText, loadState, false)
        case .failed:
            if lastDispatchedTicket?.writeGeneration == ticket.writeGeneration {
                lastDispatchedTicket = nil
            }
            logger.error("Failed to persist scratchpad: operation=\(operation, privacy: .public)")
        }
    }

    private func applyDecodedOutcome(_ outcome: PrivateFileStore.DecodedOutcome<String>) {
        contentRevision &+= 1
        lastDispatchedTicket = nil
        hasUnsavedChanges = false

        switch outcome {
        case .missing:
            latestText = ""
            loadState = .active
            onStateChange?(latestText, loadState, true)
        case let .valid(content):
            latestText = content
            loadState = .active
            onStateChange?(latestText, loadState, true)
        case .corrupt:
            latestText = ""
            loadState = .corrupt
            logger.error("Locked corrupt scratchpad read-only: operation=scratchpad-load")
            onStateChange?(latestText, loadState, true)
        case .unsafe:
            latestText = ""
            loadState = .refusedUnsafe
            logger.error("Refused unsafe scratchpad file: operation=scratchpad-load")
            onStateChange?(latestText, loadState, true)
        }
    }
}
