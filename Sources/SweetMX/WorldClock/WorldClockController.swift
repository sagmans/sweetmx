// Floating window lifecycle, active-screen placement, key routing, and live minute ticker for World Clock.
//
// Lazily owns `WorldClockPanel` and its SwiftUI host, runs a single minute-aligned `Task` solely
// while open in live mode, cancels fades cleanly on rapid toggles, and dismisses on click-outside.

import AppKit
import OSLog
import SwiftUI

/// Coordinates presentation, active-screen anchoring, key translation, and live updates for World Clock.
final class WorldClockController: NSObject, NSWindowDelegate {
    private static let logCategory = "world-clock-shell"

    /// Observable state shared with `WorldClockView` and test suites.
    let model: WorldClockModel
    /// Non-activating panel retained across hide/show cycles; internal for direct key-routing tests.
    let panel: WorldClockPanel

    private let screenProvider: @MainActor () -> NSScreen?
    private let logger = Logger(subsystem: LogSubsystem.name, category: WorldClockController.logCategory)
    private var closeTask: Task<Void, Never>?
    private var minuteTickerTask: Task<Void, Never>?

    /// True while a World Clock session is logically open (turns false immediately when hide starts).
    var isVisible: Bool {
        model.isPresented
    }

    /// True while the minute-aligned live ticker task is actively scheduled.
    var isMinuteTickerRunning: Bool {
        minuteTickerTask != nil
    }

    init(
        model: WorldClockModel = WorldClockModel(),
        screenProvider: @escaping @MainActor () -> NSScreen? = { NSScreen.activeUnderPointer }
    ) {
        self.model = model
        self.screenProvider = screenProvider
        panel = WorldClockPanel(contentRect: NSRect(origin: .zero, size: WorldClockTokens.Layout.panelSize))
        super.init()

        let host = NSHostingView(rootView: WorldClockView(model: model))
        // Panel geometry is fixed to `WorldClockTokens.Layout.panelSize`; SwiftUI must not resize the window.
        host.sizingOptions = []
        panel.contentView = host
        panel.setAccessibilityIdentifier(WorldClockTokens.Identifier.window)
        panel.setAccessibilityLabel(WorldClockTokens.Copy.windowLabel)
        panel.setAccessibilityHelp(WorldClockTokens.Copy.windowHelp)
        panel.delegate = self
        panel.keyHandler = { [weak self] key in self?.handle(key) ?? false }
        model.onDismiss = { [weak self] in self?.hide() }
        model.onPreviewStateChanged = { [weak self] in self?.handlePreviewStateChange() }
    }

    isolated deinit {
        closeTask?.cancel()
        minuteTickerTask?.cancel()
    }

    /// Opens the panel when hidden or closes it when logically presented.
    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    /// Cancels any pending close fade, resets to live mode on the active screen, and takes key focus.
    func show() {
        closeTask?.cancel()
        closeTask = nil
        panel.ignoresMouseEvents = false
        panel.dropsKeyEvents = false

        model.open(now: Date(), timeZone: .current)
        guard positionPanel() else {
            logger.error("World Clock show failed: no screen available")
            hide()
            return
        }

        panel.makeKeyAndOrderFront(nil)
        panel.makeKey()
        syncMinuteTicker()
    }

    /// Ends the session immediately, cancels live ticks, and fades the panel out safely.
    func hide() {
        stopMinuteTicker()
        model.close()

        guard panel.isVisible, closeTask == nil else { return }
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? DesignTokens.Motion.reducedFade
            : DesignTokens.Motion.closeDuration
        panel.ignoresMouseEvents = true
        panel.dropsKeyEvents = true
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            closeTask = nil
            panel.orderOut(nil)
        }
    }

    /// Click-outside dismissal whenever the user focuses another window or application.
    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, model.isPresented else { return }
        hide()
    }

    /// Computes seconds remaining until the top of the next minute with a small margin past the boundary.
    static func secondsUntilNextMinute(from date: Date) -> TimeInterval {
        let second = Calendar(identifier: .gregorian).component(.second, from: date)
        let remaining = WorldClockTokens.Timing.secondsPerMinute - Double(second)
        return max(
            WorldClockTokens.Timing.minimumTickerDelaySeconds,
            remaining + WorldClockTokens.Timing.tickerPostMinuteMarginSeconds
        )
    }

    // MARK: - Key Routing & Live Ticker

    private func handle(_ key: WorldClockKey) -> Bool {
        guard model.isPresented else {
            return true
        }
        switch key {
        case .escape:
            return model.handleEscape()
        case .up:
            guard model.hasActiveSearchResults else { return false }
            model.moveSearchSelection(by: -1)
            return true
        case .down:
            guard model.hasActiveSearchResults else { return false }
            model.moveSearchSelection(by: 1)
            return true
        case .confirm:
            guard model.hasActiveSearchResults else { return false }
            model.confirmSearchSelection()
            return true
        case .focusSearch:
            model.requestSearchFocus()
            return true
        }
    }

    private func handlePreviewStateChange() {
        if model.isPresented, !model.isPreviewing {
            model.tickLiveClock(now: Date())
        }
        syncMinuteTicker()
    }

    private func syncMinuteTicker() {
        if model.isPresented, !model.isPreviewing {
            startMinuteTickerIfNeeded()
        } else {
            stopMinuteTicker()
        }
    }

    private func startMinuteTickerIfNeeded() {
        guard minuteTickerTask == nil else { return }
        minuteTickerTask = Task { [weak self] in
            while !Task.isCancelled {
                let delay = Self.secondsUntilNextMinute(from: Date())
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, model.isPresented, !model.isPreviewing else {
                    break
                }
                model.tickLiveClock(now: Date())
            }
            self?.minuteTickerTask = nil
        }
    }

    private func stopMinuteTicker() {
        minuteTickerTask?.cancel()
        minuteTickerTask = nil
    }

    @discardableResult
    private func positionPanel() -> Bool {
        guard let screen = screenProvider() else { return false }
        let size = WorldClockTokens.Layout.panelSize
        let area = screen.visibleFrame
        let topEdge = area.maxY - area.height * DesignTokens.Layout.verticalAnchor
        let origin = NSPoint(x: area.midX - size.width / 2, y: topEdge - size.height)
        let clampedX = min(max(origin.x, area.minX), max(area.minX, area.maxX - size.width))
        let clampedY = min(max(origin.y, area.minY), max(area.minY, area.maxY - size.height))
        panel.setFrame(NSRect(origin: NSPoint(x: clampedX, y: clampedY), size: size), display: true)
        return true
    }
}
