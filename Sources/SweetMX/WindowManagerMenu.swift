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
        static let permission = "Window Manager Needs Permission…"
        /// Names the parent pane only: the permission sits under "Accessibility" on macOS 26 and
        /// under "Device Control & Data Access" on macOS 27.
        static let permissionHelp = "Allow SweetMX in Privacy & Security settings, then turn the window manager on again."
    }

    /// Opens the Privacy & Security settings at the permission that lets an app control the Mac.
    private static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

    private let controller: WindowManagerController
    let item = NSMenuItem(title: Title.toggle, action: #selector(toggleEnabled), keyEquivalent: "")
    /// Shown only while tiling is wanted and not allowed, so the cause is in the menu the user
    /// opens to see why windows stopped moving.
    let permissionItem = NSMenuItem(title: Title.permission, action: #selector(openSettings), keyEquivalent: "")

    init(controller: WindowManagerController) {
        self.controller = controller
        super.init()
        item.target = self
        item.toolTip = Title.help
        permissionItem.target = self
        permissionItem.toolTip = Title.permissionHelp
        controller.onStatusChange = { [weak self] in self?.show($0) }
        show(controller.status)
    }

    @objc private func toggleEnabled() {
        // A click is the user's own act, so the system may ask for the permission now. A click
        // while the permission is missing turns tiling off: the user must be able to take the
        // choice back without giving the permission first.
        controller.setEnabled(controller.status == .off, askForPermission: true)
    }

    @objc private func openSettings() {
        guard let url = Self.settingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    private func show(_ status: WindowManagerController.Status) {
        // The dash says "chosen, not running", which the line below explains.
        item.state = switch status {
        case .on: .on
        case .needsPermission: .mixed
        case .off: .off
        }
        permissionItem.isHidden = status != .needsPermission
    }
}
