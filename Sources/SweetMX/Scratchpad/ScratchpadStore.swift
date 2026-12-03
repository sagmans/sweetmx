// Hardened fail-closed persistence for Quick Scratchpad (`scratchpad.md`).
//
// Reads and writes plain UTF-8 Markdown under `~/Library/Application Support/SweetMX/scratchpad.md`
// through `WMPlatform.PrivateFileStore` (`0700` dir, `0600` file, `O_NOFOLLOW`, `st_nlink == 1`,
// `fsync`, `renameat`). Coalesces rapid edits on a dedicated serial queue off the typing hot path,
// pauses writes fail-closed when content exceeds 512 KiB, and never clobbers corrupt or unsafe
// files on disk without an explicit user action.

import Foundation
import OSLog
import WMPlatform

/// Durable, fail-closed storage controller for Quick Scratchpad's single Markdown file.
final class ScratchpadStore {
    nonisolated static let fileName = "scratchpad.md"
    nonisolated static let maxBytes = 512 * 1024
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
    }

    private enum ReadClassification: Sendable {
        case loaded(String)
        case corrupt
        case refusedUnsafe
    }

    let fileURL: URL
    private let ioQueue = DispatchQueue(label: ScratchpadStore.ioQueueLabel, qos: .utility)
    private let logger = Logger(subsystem: LogSubsystem.name, category: ScratchpadStore.logCategory)

    private(set) var loadState: LoadState = .loading
    private(set) var latestText = ""
    private var hasUnsavedChanges = false
    private var autosaveTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var writeGeneration: UInt64 = 0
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
        let generation = loadGeneration
        let targetURL = fileURL
        let maxBytes = Self.maxBytes
        loadState = .loading

        ioQueue.async { [weak self] in
            let classification = Self.readAndClassify(from: targetURL, maxBytes: maxBytes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.loadGeneration == generation else { return }
                    self.applyReadClassification(classification)
                }
            }
        }
    }

    /// Re-reads `scratchpad.md` synchronously when in a non-active state (or clean) to recover
    /// from external fixes such as `chmod 600` or trimming an oversized file on disk.
    @discardableResult
    func retryLoad() -> LoadState {
        guard !hasUnsavedChanges || !isEditableState else {
            return loadState
        }
        autosaveTask?.cancel()
        autosaveTask = nil
        loadGeneration &+= 1
        let targetURL = fileURL
        let maxBytes = Self.maxBytes
        let classification = ioQueue.sync {
            Self.readAndClassify(from: targetURL, maxBytes: maxBytes)
        }
        applyReadClassification(classification)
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
        let targetURL = fileURL
        let outcome = ioQueue.sync {
            PrivateFileStore.write(Data(), to: targetURL, tempPrefix: Self.tempPrefix, maxBytes: Self.maxBytes)
        }
        switch outcome {
        case .written:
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
        guard isEditableState else { return }
        let byteCount = newText.utf8.count
        latestText = newText

        if byteCount > Self.maxBytes {
            autosaveTask?.cancel()
            autosaveTask = nil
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
            let data = Data(latestText.utf8)
            guard data.count <= Self.maxBytes else {
                loadState = .overLimit(byteCount: data.count)
                onStateChange?(latestText, loadState, false)
                return
            }
            writeGeneration &+= 1
            let generation = writeGeneration
            let targetURL = fileURL
            let outcome = ioQueue.sync {
                PrivateFileStore.write(data, to: targetURL, tempPrefix: Self.tempPrefix, maxBytes: Self.maxBytes)
            }
            handleWriteOutcome(outcome, generation: generation, operation: "scratchpad-flush")
            return
        }

        if inFlightWriteCount > 0 {
            ioQueue.sync {}
        }
    }

    // MARK: - Internals

    private var isEditableState: Bool {
        switch loadState {
        case .active, .overLimit: true
        case .loading, .corrupt, .refusedUnsafe: false
        }
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.autosaveDelay)
            guard let self, !Task.isCancelled else { return }
            autosaveTask = nil
            dispatchPendingWrite()
        }
    }

    private func dispatchPendingWrite() {
        guard loadState == .active, hasUnsavedChanges else { return }
        let data = Data(latestText.utf8)
        guard data.count <= Self.maxBytes else {
            loadState = .overLimit(byteCount: data.count)
            onStateChange?(latestText, loadState, false)
            return
        }

        writeGeneration &+= 1
        let generation = writeGeneration
        let targetURL = fileURL
        inFlightWriteCount += 1

        ioQueue.async { [weak self] in
            let outcome = PrivateFileStore.write(data, to: targetURL, tempPrefix: Self.tempPrefix, maxBytes: Self.maxBytes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inFlightWriteCount = max(0, self.inFlightWriteCount - 1)
                    self.handleWriteOutcome(outcome, generation: generation, operation: "scratchpad-autosave")
                }
            }
        }
    }

    private func handleWriteOutcome(_ outcome: PrivateFileStore.WriteOutcome, generation: UInt64, operation: String) {
        switch outcome {
        case .written:
            if generation == writeGeneration {
                hasUnsavedChanges = false
            }
        case .unsafe:
            autosaveTask?.cancel()
            autosaveTask = nil
            loadState = .refusedUnsafe
            logger.error("Refused unsafe scratchpad path: operation=\(operation, privacy: .public)")
            onStateChange?(latestText, loadState, false)
        case .failed:
            logger.error("Failed to persist scratchpad: operation=\(operation, privacy: .public)")
        }
    }

    private func applyReadClassification(_ classification: ReadClassification) {
        switch classification {
        case let .loaded(content):
            latestText = content
            hasUnsavedChanges = false
            loadState = .active
            onStateChange?(latestText, loadState, true)
        case .corrupt:
            latestText = ""
            hasUnsavedChanges = false
            loadState = .corrupt
            logger.error("Locked corrupt scratchpad read-only: operation=scratchpad-load")
            onStateChange?(latestText, loadState, true)
        case .refusedUnsafe:
            latestText = ""
            hasUnsavedChanges = false
            loadState = .refusedUnsafe
            logger.error("Refused unsafe scratchpad file: operation=scratchpad-load")
            onStateChange?(latestText, loadState, true)
        }
    }

    private nonisolated static func readAndClassify(from url: URL, maxBytes: Int) -> ReadClassification {
        switch PrivateFileStore.read(from: url, maxBytes: maxBytes) {
        case .missing:
            return .loaded("")
        case .unsafe:
            return .refusedUnsafe
        case let .loaded(data):
            guard let text = String(data: data, encoding: .utf8) else {
                return .corrupt
            }
            return .loaded(text)
        }
    }
}
