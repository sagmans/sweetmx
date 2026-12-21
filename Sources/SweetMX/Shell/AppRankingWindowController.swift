// Lazy window controller presenting the standalone App Ranking Inspector from the status menu
// or context-menu detail sheets.
//
// Defers `NSWindow` and SwiftUI hosting allocation until first open so launcher startup and idle
// CPU budgets remain untouched, and keeps bulk Clear All behind a sheet-modal Cancel-default alert.

import AppKit
import SwiftUI

/// Owns the lazily constructed `AppRankingInspectorView` window and its Clear All confirmation sheet.
final class AppRankingWindowController: NSObject, NSWindowDelegate {
    private let model: LauncherModel
    private let iconCache: AppIconCache

    private var window: NSWindow?
    private var hasPositioned = false

    init(
        model: LauncherModel,
        iconCache: AppIconCache
    ) {
        self.model = model
        self.iconCache = iconCache
        super.init()
    }

    /// Refreshes decayed weights against the current clock and brings the inspector window to the front.
    func show() {
        model.apps.usageStore.refreshWeights()
        let inspectorWindow = ensureWindow()
        if !hasPositioned, let screen = NSScreen.activeUnderPointer {
            centerWindow(inspectorWindow, on: screen)
            hasPositioned = true
        }
        NSApp.activate()
        inspectorWindow.makeKeyAndOrderFront(nil)
    }

    /// Refreshes decayed weights and relative timestamps whenever the user switches back to this window.
    func windowDidBecomeKey(_: Notification) {
        model.apps.usageStore.refreshWeights()
    }

    private func ensureWindow() -> NSWindow {
        if let window {
            return window
        }
        let created = NSWindow(
            contentRect: NSRect(origin: .zero, size: DesignTokens.Layout.rankingWindowDefaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        created.title = DesignTokens.Copy.rankingWindowTitle
        created.minSize = DesignTokens.Layout.rankingWindowMinSize
        // Retained across hide/close cycles so reopening keeps position and avoids re-creating the window.
        created.isReleasedWhenClosed = false
        created.delegate = self
        created.setAccessibilityIdentifier(DesignTokens.Identifier.rankingWindow)
        created.setAccessibilityLabel(DesignTokens.Copy.rankingWindowTitle)

        let rootView = AppRankingWindowContent(
            apps: model.apps,
            onReset: { [weak model] path in model?.resetRanking(bundlePath: path) },
            onRequestClearAll: { [weak self] in self?.presentClearAllConfirmation() }
        )
        .environment(\.appIcons, iconCache)

        created.contentView = NSHostingView(rootView: rootView)
        window = created
        return created
    }

    private func centerWindow(_ targetWindow: NSWindow, on screen: NSScreen) {
        let visible = screen.visibleFrame
        let size = targetWindow.frame.size
        let x = min(max(visible.midX - size.width / 2, visible.minX), max(visible.minX, visible.maxX - size.width))
        let y = min(max(visible.midY - size.height / 2, visible.minY), max(visible.minY, visible.maxY - size.height))
        targetWindow.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// Presents a Cancel-default destructive confirmation sheet so Clear All never runs without consent.
    private func presentClearAllConfirmation() {
        guard let inspectorWindow = window, inspectorWindow.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = DesignTokens.Copy.rankingClearAllTitle
        alert.informativeText = DesignTokens.Copy.rankingClearAllExplanation
        let cancel = alert.addButton(withTitle: DesignTokens.Copy.cancel)
        alert.addButton(withTitle: DesignTokens.Copy.rankingClearAllConfirm).hasDestructiveAction = true
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        cancel.keyEquivalent = DesignTokens.Keys.cancelKeyEquivalent
        alert.beginSheetModal(for: inspectorWindow) { [weak model] response in
            guard response == .alertSecondButtonReturn else { return }
            model?.clearAllRanking()
        }
    }
}

/// Bridges observable `AppSearchModel` index updates into pure-value `AppRankingInspectorView` inputs.
private struct AppRankingWindowContent: View {
    @Bindable var apps: AppSearchModel
    let onReset: (String) -> Void
    let onRequestClearAll: () -> Void

    var body: some View {
        AppRankingInspectorView(
            usageStore: apps.usageStore,
            installedApps: apps.installedApplications,
            verifiedInstalledPaths: apps.verifiedInstalledPaths,
            onReset: onReset,
            onCleanUninstalled: { apps.pruneStaleRankingIfScanComplete() },
            onRequestClearAll: onRequestClearAll
        )
    }
}
