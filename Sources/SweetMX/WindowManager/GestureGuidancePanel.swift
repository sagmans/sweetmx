// Non-blocking first-enable notice and UI copy explaining which macOS 4-finger trackpad gestures
// conflict with SweetMX's window manager bindings, with a one-click jump to Trackpad settings.
//
// Uses a floating non-modal NSPanel rather than `NSAlert.runModal()` so showing guidance never
// blocks hotkeys, tiling reconciliation, or the launcher.

import AppKit
import SwiftUI
import WMPlatform

/// Opens System Settings directly at Trackpad -> More Gestures.
enum TrackpadSettingsLink {
    static let moreGesturesURL = URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension?MoreGestures")

    static func open() {
        guard let url = moreGesturesURL else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Human-facing menu tooltips and notice body text for conflicting macOS trackpad settings.
///
/// Kept in the `SweetMX` UI layer alongside `WindowManagerMenu` so `WMPlatform` carries typed
/// conflict values without app-specific UI prose.
enum GestureConflictCopy {
    private static let settingsPath = "System Settings → Trackpad → More Gestures"

    /// One-line summary suitable for a menu tooltip naming every active conflicting setting.
    static func tooltipText(for conflicts: [SystemGestureConflict]) -> String {
        let names = conflicts.map(\.settingName).joined(separator: ", ")
        let hasThreeFingerOption = conflicts.contains(where: \.supportsThreeFingerAlternative)
        let action = hasThreeFingerOption ? "turn off or move to 3 fingers" : "turn off"
        return "In \(settingsPath), \(action): \(names)."
    }

    /// Multi-line guidance list suitable for the first-enable notice panel.
    static func noticeBody(for conflicts: [SystemGestureConflict]) -> String {
        let bullets = conflicts.map { conflict -> String in
            let suffix = conflict.supportsThreeFingerAlternative ? "set to Off (or 3 fingers)" : "turn off"
            return "• \(conflict.settingName) — \(suffix)"
        }.joined(separator: "\n")
        return "Open \(settingsPath) and disable these conflicting 4-finger gestures so macOS does not intercept SweetMX:\n\n\(bullets)"
    }
}

/// Non-blocking floating guidance panel presented once when the user first turns on the window
/// manager while conflicting macOS 4-finger gestures are still enabled.
final class GestureGuidancePanel: NSObject, NSWindowDelegate {
    private enum Copy {
        static let windowTitle = "Trackpad Gesture Setup"
        static let heading = "Turn Off Conflicting macOS Gestures"
        static let symbol = "hand.draw.fill"
        static let openSettings = "Open Trackpad Settings"
        static let dismiss = "Dismiss"
    }

    private enum Metrics {
        static let width: CGFloat = 440
        static let padding: CGFloat = 20
        static let spacing: CGFloat = 12
        static let buttonSpacing: CGFloat = 10
        static let iconSize: CGFloat = 22
    }

    private var panel: NSPanel?

    /// Presents the non-blocking guidance panel listing every active conflict.
    func show(conflicts: [SystemGestureConflict]) {
        guard !conflicts.isEmpty else { return }
        close()

        let content = GestureGuidanceView(
            bodyText: GestureConflictCopy.noticeBody(for: conflicts),
            onOpenSettings: { [weak self] in
                TrackpadSettingsLink.open()
                self?.close()
            },
            onDismiss: { [weak self] in
                self?.close()
            }
        )
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = Copy.windowTitle
        // Non-activating floating level keeps the notice visible without stealing focus from user work.
        panel.level = .floating
        // Keep ownership with `self.panel` so clicking the close button never double-releases the window.
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = host
        panel.center()
        panel.orderFront(nil)
        self.panel = panel
    }

    /// Closes the guidance panel if currently displayed, clearing the delegate first to avoid re-entrant cleanup.
    func close() {
        let current = panel
        panel = nil
        current?.delegate = nil
        current?.close()
    }

    /// Identity check ensures closing a superseded panel never clears a newer one.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSPanel, closing === panel else { return }
        panel = nil
    }

    private struct GestureGuidanceView: View {
        let bodyText: String
        let onOpenSettings: () -> Void
        let onDismiss: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: Metrics.spacing) {
                HStack(spacing: Metrics.buttonSpacing) {
                    Image(systemName: Copy.symbol)
                        .font(.system(size: Metrics.iconSize))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(Copy.heading)
                        .font(.headline)
                }
                Text(bodyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    // Wrap within the fixed width so `host.fittingSize` measures the full bullet list height.
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Metrics.buttonSpacing) {
                    Spacer()
                    Button(Copy.dismiss, action: onDismiss)
                        .keyboardShortcut(.cancelAction)
                    Button(Copy.openSettings, action: onOpenSettings)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(Metrics.padding)
            .frame(width: Metrics.width)
        }
    }
}
