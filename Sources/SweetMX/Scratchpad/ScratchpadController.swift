// Lifecycle, display placement, geometry persistence, and paste-target controller for Quick Scratchpad.
//
// Constructs `ScratchpadPanel` and `ScratchpadTextView` lazily on first `show()` so startup and idle
// budgets stay untouched until used. Reopens or summons onto the active display under the pointer
// clamped to `visibleFrame`, persists normalized `(relX, relY, width, height)` in `UserDefaults`,
// flushes synchronously on hide/sleep/exit, and acts as an `InProcessPasteTarget` for Clipboard History.

import AppKit
import OSLog
import SwiftUI

/// Coordinates Quick Scratchpad presentation, geometry persistence, flushing, and paste handoff.
final class ScratchpadController: NSObject, NSWindowDelegate, InProcessPasteTarget {
    private static let logCategory = "scratchpad-shell"

    /// Observable document and banner state shared with `ScratchpadView`.
    let model: ScratchpadModel
    private let preferences: UserDefaults
    /// Injectable display resolver defaulting to the screen under the pointer.
    private let screenProvider: @MainActor () -> NSScreen?
    private let logger = Logger(subsystem: LogSubsystem.name, category: ScratchpadController.logCategory)

    /// Lazily instantiated floating panel retained across hide/show cycles.
    private(set) var panel: ScratchpadPanel?
    private weak var textView: ScratchpadTextView?
    private var didStartInitialLoad = false
    private var closeTask: Task<Void, Never>?
    private var frameSaveTask: Task<Void, Never>?
    private var sleepObserver: NSObjectProtocol?
    /// Suppresses `windowDidMove`/`windowDidResize` saves during programmatic positioning on `show()`.
    private var isApplyingProgrammaticFrame = false

    /// True when the scratchpad panel currently holds key focus and should receive clipboard replays.
    var isActivePasteTarget: Bool {
        model.isPresented && panel?.isKeyWindow == true
    }

    #if DEBUG
        /// Read-only access to the hosted editor for isolated debug dogfood geometry measurements.
        var debugTextView: ScratchpadTextView? {
            textView
        }
    #endif

    init(
        model: ScratchpadModel = ScratchpadModel(),
        preferences: UserDefaults = .standard,
        screenProvider: @escaping @MainActor () -> NSScreen? = { NSScreen.activeUnderPointer }
    ) {
        self.model = model
        self.preferences = preferences
        self.screenProvider = screenProvider
        super.init()
        self.model.onDismiss = { [weak self] in self?.hide() }
        observeSystemSleep()
    }

    isolated deinit {
        closeTask?.cancel()
        frameSaveTask?.cancel()
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
    }

    /// Global shortcut toggle: hidden → open; visible & key → hide; visible & unfocused → summon & focus.
    func toggle() {
        if model.isPresented, panel?.isKeyWindow == true {
            hide()
        } else {
            show()
        }
    }

    /// Lazily creates the panel, re-checks any prior safety/corrupt lock, positions on the active display,
    /// and focuses the editor immediately.
    func show() {
        closeTask?.cancel()
        closeTask = nil

        if !didStartInitialLoad {
            didStartInitialLoad = true
            model.loadInitialAsync()
        } else {
            model.recheckOnShowIfNeeded()
        }

        let activePanel = ensurePanel()
        // Re-enable input in case `show()` cancels an in-flight close fade.
        activePanel.ignoresMouseEvents = false
        activePanel.dropsKeyEvents = false

        // Commit any debounced drag/resize before repositioning so a quick summon within 250 ms never snaps back.
        flushPendingFrameSave()

        guard positionPanel(activePanel) else {
            logger.error("Scratchpad show failed: no screen available")
            hide()
            return
        }

        model.isPresented = true
        activePanel.makeKeyAndOrderFront(nil)
        activePanel.makeKey()
        focusEditor(in: activePanel)
    }

    /// Synchronously flushes valid edits and fades the floating panel out cleanly.
    func hide() {
        flushPendingPersistence()
        model.isPresented = false

        guard let activePanel = panel, activePanel.isVisible, closeTask == nil else { return }
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? DesignTokens.Motion.reducedFade
            : DesignTokens.Motion.closeDuration
        // Ignore pointer/key input while fading out so closing panels never swallow typing or clicks.
        activePanel.ignoresMouseEvents = true
        activePanel.dropsKeyEvents = true
        closeTask = Task { [weak self, weak activePanel] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            closeTask = nil
            activePanel?.orderOut(nil)
        }
    }

    /// Synchronously commits active IME composition and persists any pending frame or document edits
    /// before hide, sleep, or exit.
    func flushPendingPersistence() {
        textView?.commitMarkedTextIfNeeded()
        flushPendingFrameSave()
        model.flushSynchronously()
    }

    // MARK: - InProcessPasteTarget

    func insertPastedText(_ text: String) -> Bool {
        guard model.isPresented, model.isEditable, let textView else { return false }
        return textView.insertPastedText(text)
    }

    func restoreKeyFocus() {
        guard model.isPresented, let activePanel = panel else { return }
        activePanel.makeKeyAndOrderFront(nil)
        activePanel.makeKey()
        focusEditor(in: activePanel)
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, !isApplyingProgrammaticFrame else { return }
        scheduleFrameSave()
    }

    func windowDidResize(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, !isApplyingProgrammaticFrame else { return }
        scheduleFrameSave()
    }

    // MARK: - Placement & Persistence Helpers

    private func ensurePanel() -> ScratchpadPanel {
        if let panel {
            return panel
        }
        let created = ScratchpadPanel(contentRect: NSRect(origin: .zero, size: ScratchpadTokens.Layout.defaultSize))
        let rootView = ScratchpadView(model: model) { [weak self] editor in
            self?.textView = editor
        }
        let host = NSHostingView(rootView: rootView)
        // Let the resizable NSPanel govern frame bounds instead of SwiftUI intrinsic sizing feedback.
        host.sizingOptions = []
        created.contentView = host
        created.setAccessibilityIdentifier(ScratchpadTokens.Identifier.window)
        created.setAccessibilityLabel(ScratchpadTokens.Copy.windowLabel)
        created.setAccessibilityHelp(ScratchpadTokens.Copy.windowHelp)
        created.delegate = self
        created.onEscape = { [weak self] in self?.hide() }
        panel = created
        return created
    }

    private func focusEditor(in activePanel: ScratchpadPanel) {
        if let textView {
            activePanel.makeFirstResponder(textView)
            return
        }
        // On first lazy creation, NSHostingView mounts the NSViewRepresentable on the next layout pass.
        activePanel.contentView?.layoutSubtreeIfNeeded()
        if let textView {
            activePanel.makeFirstResponder(textView)
        }
    }

    @discardableResult
    private func positionPanel(_ activePanel: ScratchpadPanel) -> Bool {
        guard let screen = screenProvider() else { return false }
        let saved = loadSavedFrame()
        let rect = Self.resolvedFrame(saved: saved, in: screen.visibleFrame)
        isApplyingProgrammaticFrame = true
        activePanel.setFrame(rect, display: true)
        isApplyingProgrammaticFrame = false
        return true
    }

    private func scheduleFrameSave() {
        frameSaveTask?.cancel()
        frameSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ScratchpadTokens.Timing.frameSaveDelay)
            guard let self, !Task.isCancelled else { return }
            frameSaveTask = nil
            saveCurrentFrameIfVisible()
        }
    }

    private func flushPendingFrameSave() {
        guard let task = frameSaveTask else { return }
        task.cancel()
        frameSaveTask = nil
        saveCurrentFrameIfVisible()
    }

    private func saveCurrentFrameIfVisible() {
        guard let activePanel = panel, activePanel.isVisible,
              let screen = activePanel.screen ?? screenProvider()
        else { return }
        let normalized = Self.normalizedFrame(for: activePanel.frame, in: screen.visibleFrame)
        guard let data = normalized.encodedData() else { return }
        preferences.set(data, forKey: ScratchpadFrame.preferenceKey)
    }

    private func loadSavedFrame() -> ScratchpadFrame? {
        guard let data = preferences.data(forKey: ScratchpadFrame.preferenceKey) else { return nil }
        return ScratchpadFrame.decode(from: data)
    }

    /// Flushes dirty notes and pending frame geometry before macOS sleeps (`queue: .main` matches isolation).
    private func observeSystemSleep() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingPersistence()
            }
        }
    }

    /// Computes a clamped screen rect from saved normalized geometry (or calm right-upper-third defaults).
    static func resolvedFrame(saved: ScratchpadFrame?, in visibleArea: NSRect) -> NSRect {
        let fallback = ScratchpadFrame(
            relX: ScratchpadTokens.Layout.defaultRelX,
            relY: ScratchpadTokens.Layout.defaultRelY,
            width: Double(ScratchpadTokens.Layout.defaultSize.width),
            height: Double(ScratchpadTokens.Layout.defaultSize.height)
        )
        let source = (saved?.isValid == true ? saved : nil) ?? fallback
        let minSize = ScratchpadTokens.Layout.minSize
        let maxSize = ScratchpadTokens.Layout.maxSize

        let maxW = max(1, min(maxSize.width, visibleArea.width))
        let maxH = max(1, min(maxSize.height, visibleArea.height))
        let minW = min(minSize.width, maxW)
        let minH = min(minSize.height, maxH)
        let width = min(max(CGFloat(source.width), minW), maxW)
        let height = min(max(CGFloat(source.height), minH), maxH)

        let availX = max(0, visibleArea.width - width)
        let availY = max(0, visibleArea.height - height)
        let originX = visibleArea.minX + availX * CGFloat(source.relX)
        let originY = visibleArea.maxY - height - availY * CGFloat(source.relY)
        let clampedX = min(max(originX, visibleArea.minX), max(visibleArea.minX, visibleArea.maxX - width))
        let clampedY = min(max(originY, visibleArea.minY), max(visibleArea.minY, visibleArea.maxY - height))
        return NSRect(x: floor(clampedX), y: floor(clampedY), width: floor(width), height: floor(height))
    }

    /// Converts an absolute window frame inside `visibleArea` into a normalized `ScratchpadFrame`.
    ///
    /// Falls back to default anchors when the panel fills an axis to avoid dividing by zero.
    static func normalizedFrame(for frame: NSRect, in visibleArea: NSRect) -> ScratchpadFrame {
        let limits = ScratchpadFrame.Limit.self
        let width = min(max(Double(frame.width), limits.widthRange.lowerBound), limits.widthRange.upperBound)
        let height = min(max(Double(frame.height), limits.heightRange.lowerBound), limits.heightRange.upperBound)
        let availX = max(0, visibleArea.width - frame.width)
        let availY = max(0, visibleArea.height - frame.height)
        let minAnchor = limits.anchorRange.lowerBound
        let maxAnchor = limits.anchorRange.upperBound
        let relX = availX > 0
            ? min(max(Double((frame.minX - visibleArea.minX) / availX), minAnchor), maxAnchor)
            : ScratchpadTokens.Layout.defaultRelX
        let relY = availY > 0
            ? min(max(Double((visibleArea.maxY - frame.maxY) / availY), minAnchor), maxAnchor)
            : ScratchpadTokens.Layout.defaultRelY
        return ScratchpadFrame(relX: relX, relY: relY, width: width, height: height)
    }
}
