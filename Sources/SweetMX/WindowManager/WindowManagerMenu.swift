// Status menu presentation layer for window manager toggle, reload, config error, gesture, and permission items.
//
// Keeps menu state derived strictly from `WindowManagerController`, `WMConfigController`, and
// `GestureCoordinator` callbacks so displayed items never drift from runtime status.

import AppKit

/// The window manager in the status menu: the on and off switch, and a line that says why tiling
/// is not running when the user asked for it.
///
/// Its own type, like `LoginItemMenu`. It only shows what `WindowManagerController` reports and
/// passes the user's choice to it, so the menu can never show a state the controller is not in.
final class WindowManagerMenu: NSObject {
    private enum Title {
        static let toggle = "Window Manager"
        static let help = "Tiles the windows on this desktop. Turn it off to get every window back as it was."
        static let reload = "Reload Window Manager Config"
        static let reloadHelp = "Reads window-manager.toml again and replaces active shortcuts if valid."
        static let configError = "Window Manager Config Error"
        static let gestureGuidance = "Turn Off Conflicting System Gestures…"
        static let gestureUnavailable = "Trackpad Gestures Unavailable"
        static let gestureUnavailableHelp = "The macOS multitouch framework could not be loaded. Trackpad gestures are off, and all keyboard shortcuts keep working."
        static let permission = "Window Manager Needs Permission…"
        /// Names the parent pane only: the permission sits under "Accessibility" on macOS 26 and
        /// under "Device Control & Data Access" on macOS 27.
        static let permissionHelp = "Allow SweetMX in Privacy & Security settings, then turn the window manager on again."
    }

    /// Opens the Privacy & Security settings at the permission that lets an app control the Mac.
    private static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

    private let controller: WindowManagerController
    let item = NSMenuItem(title: Title.toggle, action: #selector(toggleEnabled), keyEquivalent: "")
    /// Informational line showing the active workspace name, grid cell, and zoom depth while on.
    let workspaceItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// Shown while tiling is on so the user can reload `window-manager.toml` even if its reload
    /// hotkey is unbound or a broken initial config left no hotkeys registered.
    let reloadItem = NSMenuItem(title: Title.reload, action: #selector(reloadConfig), keyEquivalent: "")
    /// Informational line shown only when the last config load or reload failed; tooltip holds the
    /// exact line number and reason.
    let configErrorItem = NSMenuItem(title: Title.configError, action: nil, keyEquivalent: "")
    /// Shown while tiling is on with active gesture bindings and conflicting macOS 4-finger settings.
    let gestureGuidanceItem = NSMenuItem(title: Title.gestureGuidance, action: #selector(openTrackpadSettings), keyEquivalent: "")
    /// Shown only when the private touch framework failed to load; keyboard bindings stay active.
    let gestureUnavailableItem = NSMenuItem(title: Title.gestureUnavailable, action: nil, keyEquivalent: "")
    /// Shown only while tiling is wanted and not allowed, so the cause is in the menu the user
    /// opens to see why windows stopped moving.
    let permissionItem = NSMenuItem(title: Title.permission, action: #selector(openSettings), keyEquivalent: "")

    /// Wires menu items to controller callbacks; `onWorkspaceChange` lets the host update the status-bar title.
    init(controller: WindowManagerController, onWorkspaceChange: @escaping () -> Void = {}) {
        self.controller = controller
        super.init()
        item.target = self
        item.toolTip = Title.help
        workspaceItem.isEnabled = false
        reloadItem.target = self
        reloadItem.toolTip = Title.reloadHelp
        configErrorItem.isEnabled = false
        gestureGuidanceItem.target = self
        gestureUnavailableItem.isEnabled = false
        gestureUnavailableItem.toolTip = Title.gestureUnavailableHelp
        permissionItem.target = self
        permissionItem.toolTip = Title.permissionHelp
        controller.onStatusChange = { [weak self] in self?.show($0) }
        controller.config.onConfigErrorChange = { [weak self] in self?.showConfigError($0) }
        controller.gestures.onNoticeChange = { [weak self] in self?.showGestureNotice($0) }
        controller.onWorkspaceIndicatorChange = { [weak self] indicator in
            self?.showWorkspace(indicator)
            onWorkspaceChange()
        }
        show(controller.status)
        showConfigError(controller.config.lastConfigError)
        showGestureNotice(controller.gestures.notice)
        showWorkspace(controller.workspaceIndicator)
    }

    /// Re-checks live macOS trackpad preferences when the status menu opens so disabled system
    /// gestures clear the guidance item immediately.
    func refreshOnMenuOpen() {
        controller.refreshGestureConflicts()
    }

    @objc private func toggleEnabled() {
        // A click is the user's own act, so the system may ask for the permission now. A click
        // while the permission is missing turns tiling off: the user must be able to take the
        // choice back without giving the permission first.
        if controller.status == .off {
            controller.enable(interactive: true)
        } else {
            controller.disable()
        }
    }

    @objc private func reloadConfig() {
        _ = controller.reloadConfig()
    }

    @objc private func openSettings() {
        guard let url = Self.settingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openTrackpadSettings() {
        TrackpadSettingsLink.open()
    }

    private func show(_ status: WindowManagerController.Status) {
        // The dash says "chosen, not running", which the line below explains.
        item.state = switch status {
        case .on: .on
        case .needsPermission: .mixed
        case .off: .off
        }
        reloadItem.isHidden = status != .on
        permissionItem.isHidden = status != .needsPermission
    }

    /// Keeps `configErrorItem`'s title compact while preserving the exact line and reason in its tooltip.
    private func showConfigError(_ error: String?) {
        configErrorItem.isHidden = error == nil
        configErrorItem.toolTip = error
    }

    private func showGestureNotice(_ notice: GestureNotice) {
        switch notice {
        case .none:
            gestureGuidanceItem.isHidden = true
            gestureGuidanceItem.toolTip = nil
            gestureUnavailableItem.isHidden = true
        case let .conflicts(conflicts):
            gestureGuidanceItem.isHidden = conflicts.isEmpty
            gestureGuidanceItem.toolTip = conflicts.isEmpty ? nil : GestureConflictCopy.tooltipText(for: conflicts)
            gestureUnavailableItem.isHidden = true
        case .unavailable:
            gestureGuidanceItem.isHidden = true
            gestureGuidanceItem.toolTip = nil
            gestureUnavailableItem.isHidden = false
        }
    }

    /// Updates the dropdown workspace status item; hidden when tiling is off.
    private func showWorkspace(_ indicator: WindowManagerController.WorkspaceIndicator?) {
        workspaceItem.isHidden = indicator == nil
        workspaceItem.title = indicator?.menuStatusLine ?? ""
    }
}
