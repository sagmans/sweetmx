// Observable presentation and document state for Quick Scratchpad.
//
// Bridges `ScratchpadStore` and `MarkdownSyntax` to SwiftUI chrome (`ScratchpadView`) and the
// native AppKit editor (`ScratchpadTextView`), keeping text revisions, task counters, banner
// states, and undoable external edits synchronized without feedback loops.

import Foundation
import Observation

/// Observable state container for Quick Scratchpad's single Markdown document and recovery UI.
@Observable
final class ScratchpadModel {
    /// Severity of a non-blocking status banner above the scratchpad editor.
    enum BannerSeverity: Equatable, Sendable {
        case warning
        case error
    }

    /// User-facing banner strings kept centralized so state, UI, and verification never drift.
    enum BannerCopy {
        static let overLimit = "Over 512 KiB limit — trim to save"
        static let corrupt = "Scratchpad file contains invalid UTF-8 and is locked read-only."
        static let refusedUnsafe = "Scratchpad file failed security or 512 KiB size checks and is locked read-only."
    }

    /// Non-blocking inline recovery or limit banner derived from `loadState`.
    struct Banner: Equatable, Sendable {
        let severity: BannerSeverity
        let message: String
        let canRetry: Bool
        let canStartFresh: Bool
    }

    let store: ScratchpadStore

    /// Current Markdown document text mirrored in the editor.
    private(set) var text = ""
    /// Incremented only when text is replaced from outside user typing (initial load, retry,
    /// `Start Fresh`, or fixture setup) so `ScratchpadTextView` never re-applies its own keystrokes.
    private(set) var externalTextRevision = 0
    /// Current fail-closed storage state from `ScratchpadStore`.
    private(set) var loadState: ScratchpadStore.LoadState = .loading
    /// Live task completion and clearable counts derived from `text`.
    private(set) var taskSummary = MarkdownSyntax.TaskSummary(completed: 0, total: 0, clearable: 0)
    /// Whether the scratchpad panel is currently presented, driving open/close transitions.
    var isPresented = false

    /// Registered by the active editor to apply `Clear Done` as a single native `⌘Z`-undoable edit.
    @ObservationIgnored var onApplyClearDone: ((_ updatedText: String) -> Void)?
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
        switch loadState {
        case .active, .overLimit: true
        case .loading, .corrupt, .refusedUnsafe: false
        }
    }

    /// Whether the inline recovery banner offers a `Retry` action.
    var canRetry: Bool {
        loadState == .corrupt || loadState == .refusedUnsafe
    }

    /// Whether the inline recovery banner offers an explicit `Start Fresh` reset action.
    var canStartFresh: Bool {
        loadState == .corrupt
    }

    /// Whether the footer shows the `Clear Done` button (hidden when zero clearable tasks exist).
    var canClearDone: Bool {
        isEditable && taskSummary.clearable > 0
    }

    /// Banner text when the editor is over limit, corrupt, or refused for safety; nil when healthy.
    var bannerMessage: String? {
        banner?.message
    }

    /// Full banner metadata for rendering severity and available recovery actions.
    var banner: Banner? {
        switch loadState {
        case .loading, .active:
            nil
        case .overLimit:
            Banner(severity: .warning, message: BannerCopy.overLimit, canRetry: false, canStartFresh: false)
        case .corrupt:
            Banner(severity: .error, message: BannerCopy.corrupt, canRetry: true, canStartFresh: true)
        case .refusedUnsafe:
            Banner(severity: .error, message: BannerCopy.refusedUnsafe, canRetry: true, canStartFresh: false)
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

    /// Records text edited directly inside `ScratchpadTextView` without bumping `externalTextRevision`.
    func userDidEditText(_ newText: String) {
        guard isEditable else { return }
        text = newText
        taskSummary = MarkdownSyntax.taskSummary(in: newText)
        store.updateText(newText)
    }

    /// Clears every safely clearable completed task through the editor's native undo stack when
    /// attached, or directly through the model when headless.
    func clearDoneTasks() {
        guard isEditable else { return }
        let result = MarkdownSyntax.clearCompletedTasks(in: text)
        guard result.removedCount > 0 else { return }
        if let onApplyClearDone {
            onApplyClearDone(result.text)
        } else {
            text = result.text
            taskSummary = MarkdownSyntax.taskSummary(in: result.text)
            externalTextRevision &+= 1
            store.updateText(result.text)
        }
    }

    /// Replaces document text and state for offline visual snapshots without touching disk.
    func applyFixture(text newText: String, loadState state: ScratchpadStore.LoadState = .active) {
        text = newText
        loadState = state
        taskSummary = MarkdownSyntax.taskSummary(in: newText)
        externalTextRevision &+= 1
    }

    /// Synchronously persists any dirty valid edit to disk.
    func flushSynchronously() {
        store.flushSynchronously()
    }

    private func handleStoreChange(text updatedText: String, state: ScratchpadStore.LoadState, replacedText: Bool) {
        loadState = state
        if replacedText {
            text = updatedText
            taskSummary = MarkdownSyntax.taskSummary(in: updatedText)
            externalTextRevision &+= 1
        }
    }
}
