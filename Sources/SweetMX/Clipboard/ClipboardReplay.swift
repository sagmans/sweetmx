// One-shot clipboard replay coordinating pasteboard ownership, target focus checks, and paste feedback.
//
// Routes replays either directly into an active non-activating `InProcessPasteTarget` (such as
// Quick Scratchpad) or through a delayed, verified `CGEvent` paste to the captured external app.

import AppKit
import OSLog

/// In-process non-activating text surface (such as Quick Scratchpad) that receives replayed
/// clipboard text directly without posting `CGEvent` keyboard shortcuts to background apps.
protocol InProcessPasteTarget: AnyObject {
    /// True when this surface currently owns key focus and should receive clipboard replays.
    var isActivePasteTarget: Bool { get }
    /// Inserts plain text at the current selection as one undoable edit; returns false if read-only.
    func insertPastedText(_ text: String) -> Bool
    /// Restores key focus to this surface after the launcher dismisses.
    func restoreKeyFocus()
}

/// Ties pasteboard ownership and the intended recipient to a single replay so a delayed paste never
/// lands in a different app or overwrites a newer clipboard copy.
final class ClipboardReplay {
    /// Posted when Return-paste is blocked by the missing permission, so the menu bar can keep
    /// pointing at the relaunch after the short toast is gone.
    static let pastePermissionNeeded = Notification.Name("sweetmx.clipboardReplay.pastePermissionNeeded")

    /// System seams injected so tests verify replay guards without changing focus or posting real keys.
    private let workspace: WorkspaceProtocol
    private let pasteboard: PasteboardProtocol
    private let eventSource: EventSourceProtocol
    /// Lets AppKit finish dismissing the launcher and returning focus before verifying the target and posting `⌘V`.
    private let pasteDelay = DispatchTimeInterval.milliseconds(100)
    private let manualPasteMessage = "Copied. Press ⌘V to paste."
    /// Names the parent pane only: the permission sits under "Accessibility" on macOS 26 and under
    /// "Device Control & Data Access" on macOS 27, and the app supports both. macOS applies a grant only
    /// at launch, so the text points to the menu bar relaunch item.
    private let permissionPasteMessage = "Copied. Allow SweetMX in Privacy & Security settings, then relaunch it from the menu bar to paste automatically."
    private let copiedMessage = "Copied to Clipboard."
    private let changedClipboardMessage = "Clipboard changed before paste."
    private let copyFailureMessage = "Couldn't copy the clip. Try again."
    private let logger = Logger(
        subsystem: LogSubsystem.name,
        category: "clipboardReplay"
    )

    /// External app that held focus when the launcher opened; cleared on `end()` or in-process capture.
    private var origin: NSRunningApplication?
    /// Active non-activating SweetMX surface receiving direct text insertions instead of `CGEvent` pastes.
    private var activeInProcessTarget: (any InProcessPasteTarget)?
    /// Delayed external paste work item so a new `begin()` cancels an un-fired paste.
    private var pendingPaste: DispatchWorkItem?
    /// Created lazily so replays that never display status text avoid AppKit toast setup.
    private var feedback: ClipboardPasteFeedback?

    init(workspace: WorkspaceProtocol, pasteboard: PasteboardProtocol, eventSource: EventSourceProtocol) {
        self.workspace = workspace
        self.pasteboard = pasteboard
        self.eventSource = eventSource
    }

    /// Capture focus before showing SweetMX so switching modes cannot replace the target.
    func begin(inProcessTarget: (any InProcessPasteTarget)? = nil) {
        pendingPaste?.cancel()
        pendingPaste = nil
        feedback?.hide()
        if let inProcessTarget {
            activeInProcessTarget = inProcessTarget
            origin = nil
        } else {
            activeInProcessTarget = nil
            origin = workspace.frontmostApplication
        }
    }

    /// Clears captured targets on dismiss without cancelling `pendingPaste`, which intentionally fires
    /// after `dismiss()` returns focus to the external target captured in `replay`.
    func end() {
        origin = nil
        activeInProcessTarget = nil
    }

    /// Writes the selected clip and either pastes directly into the captured in-process target or
    /// schedules a verified `⌘V` to `origin` after `dismiss()` returns focus.
    func replay(_ item: ClipboardItem, pasteAutomatically: Bool = true, dismiss: () -> Void) {
        if let inProcessTarget = activeInProcessTarget {
            replayInProcess(item, to: inProcessTarget, pasteAutomatically: pasteAutomatically, dismiss: dismiss)
            return
        }
        guard let ownership = writeReplayToPasteboard(item) else { return }

        let target = origin
        dismiss()

        // Copy-only requires pasteboard ownership but no permission to send keyboard events.
        guard pasteAutomatically else {
            showFeedback(copiedMessage, kind: .confirmation)
            return
        }

        // Give AppKit time to return focus without activating a possibly stale target.
        let request = DispatchWorkItem { [weak self] in
            self?.requestPaste(to: target, ownership: ownership)
        }
        pendingPaste = request
        DispatchQueue.main.asyncAfter(deadline: .now() + pasteDelay, execute: request)
    }

    /// Handles clipboard replay while an in-process panel (Quick Scratchpad) owns key focus,
    /// inserting text directly without touching the clipboard unless insertion fails, and falling
    /// back to copy-only + toast for read-only surfaces or images without ever posting `⌘V`.
    private func replayInProcess(
        _ item: ClipboardItem,
        to target: any InProcessPasteTarget,
        pasteAutomatically: Bool,
        dismiss: () -> Void
    ) {
        if item.contentType == .text, pasteAutomatically {
            dismiss()
            target.restoreKeyFocus()
            if target.insertPastedText(item.content) {
                return
            }
            if writeReplayToPasteboard(item) != nil {
                showFeedback(copiedMessage, kind: .confirmation)
            }
            return
        }

        guard writeReplayToPasteboard(item) != nil else { return }
        dismiss()
        target.restoreKeyFocus()
        showFeedback(copiedMessage, kind: .confirmation)
    }

    /// Materializes text or stored image bytes (surfacing missing/tampered image files here) and
    /// writes them with the original `sourceBundleID`, returning the new pasteboard change count.
    private func writeReplayToPasteboard(_ item: ClipboardItem) -> Int? {
        let representation: (data: Data, type: NSPasteboard.PasteboardType)?
        do {
            representation = item.contentType == .text
                ? (data: Data(item.content.utf8), type: NSPasteboard.PasteboardType.string)
                : try item.imageRepresentation()
        } catch {
            // The image file is read only now, so a file removed or changed since capture surfaces here.
            logger.error("Cannot read clipboard history image for replay: clip=\(item.id, privacy: .public) \(ClipboardImagePayload.failureSummary(error), privacy: .public)")
            showFeedback(copyFailureMessage, kind: .failure)
            return nil
        }
        guard let representation else {
            logger.error("Cannot replay clipboard history image with invalid or unsupported data")
            showFeedback(copyFailureMessage, kind: .failure)
            return nil
        }

        guard let ownership = pasteboard.replayData(representation.data, forType: representation.type, source: item.sourceBundleID) else {
            logger.error("Clipboard history replay could not take pasteboard ownership")
            showFeedback(copyFailureMessage, kind: .failure)
            return nil
        }
        return ownership
    }

    /// Posts `⌘V` only when pasteboard ownership is unchanged, keyboard-event permission is granted,
    /// and the original external app is still alive, non-self, and frontmost.
    private func requestPaste(to target: NSRunningApplication?, ownership: Int) {
        pendingPaste = nil
        let canPost = eventSource.canPostPaste
        guard pasteboard.changeCount == ownership else {
            logger.debug("Clipboard history paste skipped after the clipboard changed")
            showFeedback(changedClipboardMessage, kind: .failure)
            return
        }

        guard canPost else {
            // No prompt here: the menu bar asks macOS at launch, and a second prompt would nag.
            logger.info("Clipboard history paste unavailable: no permission to post keyboard events")
            showFeedback(permissionPasteMessage, kind: .guidance)
            NotificationCenter.default.post(name: Self.pastePermissionNeeded, object: self)
            return
        }

        guard let target,
              !target.isTerminated,
              target.processIdentifier > 0,
              target.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              target.isEqual(workspace.frontmostApplication),
              eventSource.postPaste(to: target.processIdentifier)
        else {
            logger.info("Clipboard history paste unavailable: no verified target; the clip is available for manual paste")
            showFeedback(manualPasteMessage, kind: .confirmation)
            return
        }
        logger.debug("Requested paste in the originating app")
    }

    private func showFeedback(_ message: String, kind: PasteToastKind) {
        let feedback = feedback ?? ClipboardPasteFeedback()
        self.feedback = feedback
        feedback.show(message, kind: kind)
    }
}
