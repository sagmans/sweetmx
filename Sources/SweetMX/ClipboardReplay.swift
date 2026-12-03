import AppKit
import OSLog
import SwiftUI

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

/// Keep ownership of the clipboard and the intended app tied to a single replay.
final class ClipboardReplay {
    /// Posted when Return-paste is blocked by the missing permission, so the menu bar can keep
    /// pointing at the relaunch after the short toast is gone.
    static let pastePermissionNeeded = Notification.Name("sweetmx.clipboardReplay.pastePermissionNeeded")

    private let workspace: WorkspaceProtocol
    private let pasteboard: PasteboardProtocol
    private let eventSource: EventSourceProtocol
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

    /// Supplies an active in-process text target (such as Quick Scratchpad) when key before opening.
    var inProcessTargetProvider: (() -> (any InProcessPasteTarget)?)?

    private var origin: NSRunningApplication?
    private var activeInProcessTarget: (any InProcessPasteTarget)?
    private var pendingPaste: DispatchWorkItem?
    private var feedback: ClipboardPasteFeedback?

    init(workspace: WorkspaceProtocol, pasteboard: PasteboardProtocol, eventSource: EventSourceProtocol) {
        self.workspace = workspace
        self.pasteboard = pasteboard
        self.eventSource = eventSource
    }

    /// Capture focus before showing SweetMX so switching modes cannot replace the target.
    func begin() {
        pendingPaste?.cancel()
        pendingPaste = nil
        feedback?.hide()
        if let target = inProcessTargetProvider?(), target.isActivePasteTarget {
            activeInProcessTarget = target
            origin = nil
        } else {
            activeInProcessTarget = nil
            origin = workspace.frontmostApplication
        }
    }

    func end() {
        origin = nil
        activeInProcessTarget = nil
    }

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
    /// inserting text directly and falling back to copy-only + toast without ever posting `⌘V`.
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

/// Keep fallback instructions visible without taking focus from the destination.
private final class ClipboardPasteFeedback {
    private let bottomInset: CGFloat = 32
    private let state = PasteToastState()
    private let host: NSHostingView<PasteToastView>
    private let panel = NSPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    private var dismissal: Task<Void, Never>?

    init() {
        host = NSHostingView(rootView: PasteToastView(state: state))
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        // The glass capsule is not rectangular, so a window shadow or background would show square corners.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.contentView = host
    }

    func show(_ message: String, kind: PasteToastKind) {
        hide()
        guard let frame = NSScreen.main?.visibleFrame else { return }
        state.message = message
        state.kind = kind

        // The panel must fit the wrapped text. The observed message reaches the view only on its next
        // update, so layout is forced first; otherwise the previous message's size would be measured.
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        panel.setContentSize(size)
        panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + bottomInset))

        panel.orderFrontRegardless()
        state.visible = true
        if kind == .confirmation {
            state.bounces &+= 1
        }

        // VoiceOver users get no focus change from a non-activating panel, so the notice is announced.
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )

        dismissal = Task { @MainActor [weak self] in
            // Cancellation is the normal way out (a newer notice or `hide()`), so the sleep's error carries
            // nothing to log; the guard below stops the fade.
            try? await Task.sleep(for: kind.lifetime)
            guard !Task.isCancelled else { return }
            await self?.fadeOut()
        }
    }

    /// Fades first so the notice never vanishes abruptly, then removes the panel once the fade is done.
    private func fadeOut() async {
        state.visible = false
        // Cancelled only when a new notice takes over, which the guard below handles.
        try? await Task.sleep(for: .seconds(PasteToastMetrics.fadeOut))
        guard !Task.isCancelled, !state.visible else { return }
        panel.orderOut(nil)
    }

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        state.visible = false
        panel.orderOut(nil)
    }
}
