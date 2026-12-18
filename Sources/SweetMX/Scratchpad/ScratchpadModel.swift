// Observable presentation and document state for Quick Scratchpad.
//
// Bridges `ScratchpadStore` and `MarkdownSyntax` to SwiftUI chrome (`ScratchpadView`) and the
// native AppKit editor (`ScratchpadTextView`), keeping text revisions, emptiness transitions,
// task counters, banner states, and undoable external edits synchronized without per-keystroke
// SwiftUI view invalidation.

import Foundation
import Observation

/// Observable state container for Quick Scratchpad's single Markdown document and recovery UI.
@Observable
final class ScratchpadModel {
    /// Severity of a non-blocking status banner above the scratchpad editor.
    enum BannerSeverity: Equatable, Sendable {
        /// Recoverable in-memory limit pause (`overLimit`) where editing stays unlocked.
        case warning
        /// Read-only disk lock (`corrupt` or `refusedUnsafe`) requiring user recovery.
        case error
    }

    /// Non-blocking inline recovery or limit banner derived from `loadState`.
    struct Banner: Sendable {
        /// Controls banner tint and SF Symbol selection.
        let severity: BannerSeverity
        /// User-facing explanation of why persistence paused or locked read-only.
        let message: String
        /// Enables retrying disk reads after external repairs.
        let canRetry: Bool
        /// Exposed strictly for `.corrupt` files, never `.refusedUnsafe` paths.
        let canStartFresh: Bool
    }

    /// Backing fail-closed persistence controller for `scratchpad.md`.
    let store: ScratchpadStore

    /// Current Markdown document text mirrored in the editor. Ignored by `@Observable` so normal
    /// typing does not re-evaluate `ScratchpadView.body` on every keystroke; SwiftUI observes
    /// `isEmpty`, `taskSummary`, `loadState`, and `externalTextRevision` instead.
    @ObservationIgnored private(set) var text = ""
    /// Tracks whether `text` is empty so SwiftUI only re-renders the placeholder on empty transitions.
    private(set) var isEmpty = true
    /// Incremented only when text is replaced from outside user typing (initial load, retry, or
    /// `Start Fresh`) so `ScratchpadTextView` never re-applies its own keystrokes.
    private(set) var externalTextRevision = 0
    /// Current fail-closed storage state from `ScratchpadStore`.
    private(set) var loadState: ScratchpadStore.LoadState = .loading
    /// Live task completion and clearable counts derived from `text`.
    private(set) var taskSummary = MarkdownSyntax.TaskSummary(completed: 0, total: 0, clearable: 0)
    /// Whether the scratchpad panel is currently presented, driving open/close transitions.
    var isPresented = false

    /// Registered by the active editor to commit any active IME text and apply `Clear Done`
    /// as a single native `⌘Z`-undoable edit.
    @ObservationIgnored var onApplyClearDone: (() -> Void)?
    /// Set by the controller so header close button and `Esc` follow one dismiss path.
    @ObservationIgnored var onDismiss: () -> Void = {}

    init(store: ScratchpadStore = ScratchpadStore()) {
        self.store = store
        self.store.onStateChange = { [weak self] text, state, replacedText in
            self?.handleStoreChange(text: text, state: state, replacedText: replacedText)
        }
    }

    /// Whether the editor accepts typing, paste, checkbox toggles, and `Clear Done`.
    var isEditable: Bool {
        loadState.isEditable
    }

    /// Whether the footer shows the `Clear Done` button (hidden when zero clearable tasks exist).
    var canClearDone: Bool {
        isEditable && taskSummary.clearable > 0
    }

    /// Full banner metadata for rendering severity and available recovery actions.
    var banner: Banner? {
        switch loadState {
        case .loading, .active:
            nil
        case .overLimit:
            Banner(severity: .warning, message: ScratchpadTokens.Copy.overLimitBanner, canRetry: false, canStartFresh: false)
        case .corrupt:
            Banner(severity: .error, message: ScratchpadTokens.Copy.corruptBanner, canRetry: true, canStartFresh: true)
        case .refusedUnsafe:
            Banner(severity: .error, message: ScratchpadTokens.Copy.refusedUnsafeBanner, canRetry: true, canStartFresh: false)
        }
    }

    /// Starts the initial off-main-actor load of `scratchpad.md`.
    func loadInitialAsync() {
        store.loadAsync()
    }

    /// Automatically re-checks disk on `show()` if a prior read was blocked by safety or corruption,
    /// so external fixes (`chmod 600`, trimming) recover cleanly without restarting SweetMX.
    func recheckOnShowIfNeeded() {
        guard loadState == .refusedUnsafe || loadState == .corrupt else { return }
        _ = store.retryLoad()
    }

    /// Retries loading `scratchpad.md` from disk in response to the banner's `Retry` button.
    func retry() {
        _ = store.retryLoad()
    }

    /// Explicitly replaces a corrupt `scratchpad.md` with an empty file after user confirmation.
    func startFresh() {
        _ = store.startFresh()
    }

    /// Records text edited directly inside `ScratchpadTextView` using the editor's already-parsed
    /// task summary, avoiding both redundant Markdown parsing and spurious saves on summary-only refreshes.
    func userDidEditText(_ newText: String, taskSummary nextSummary: MarkdownSyntax.TaskSummary) {
        guard isEditable else { return }
        let textChanged = newText != text
        text = newText
        updateDerivedFlags(text: newText, summary: nextSummary)
        if textChanged {
            store.updateText(newText)
        }
    }

    /// Clears every safely clearable completed task through the editor's native undo stack when
    /// attached, or directly through the model when headless.
    func clearDoneTasks() {
        guard isEditable else { return }
        if let onApplyClearDone {
            onApplyClearDone()
            return
        }
        let result = MarkdownSyntax.clearCompletedTasks(in: text)
        guard result.removedCount > 0 else { return }
        text = result.text
        updateDerivedFlags(text: result.text, summary: MarkdownSyntax.taskSummary(in: result.text))
        externalTextRevision &+= 1
        store.updateText(result.text)
    }

    /// Synchronously persists any dirty valid edit to disk.
    func flushSynchronously() {
        store.flushSynchronously()
    }

    /// Mirrors store state transitions, bumping `externalTextRevision` only when disk replaces text.
    private func handleStoreChange(text updatedText: String, state: ScratchpadStore.LoadState, replacedText: Bool) {
        if loadState != state {
            loadState = state
        }
        if replacedText {
            text = updatedText
            updateDerivedFlags(text: updatedText, summary: MarkdownSyntax.taskSummary(in: updatedText))
            externalTextRevision &+= 1
        }
    }

    /// Updates observed flags only when values actually change to avoid redundant SwiftUI invalidation.
    private func updateDerivedFlags(text updatedText: String, summary nextSummary: MarkdownSyntax.TaskSummary) {
        let nextEmpty = updatedText.isEmpty
        if nextEmpty != isEmpty {
            isEmpty = nextEmpty
        }
        if nextSummary != taskSummary {
            taskSummary = nextSummary
        }
    }
}
