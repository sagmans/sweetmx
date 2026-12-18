// AppKit menu bar items and informational dialogs for SweetMX release update notices.
//
// Observes `UpdateController` state snapshots to surface a prominent notice item when a newer
// release is known, hosts the `Updates` submenu (`Check for Updates Now` and the automatic-check
// toggle), and renders install-path-specific guidance (`brew upgrade --cask` vs GitHub Releases).

import AppKit

/// Builds and updates the `Updates` submenu and top-level release notice item.
final class UpdateMenu: NSObject, NSMenuItemValidation {
    /// User-facing upgrade guidance rendered in the update notice dialog.
    struct NoticeContent: Equatable {
        let title: String
        let message: String
        /// Validated `brew upgrade --cask` command for Homebrew installs, or `nil` for standalone downloads.
        let copyableCommand: String?
        /// Fixed GitHub release tag URL built from the validated `ReleaseVersion`.
        let releasePageURL: URL
    }

    /// Dialog variant presented to the user from a menu action or manual update check.
    enum AlertKind: Equatable {
        case updateAvailable(NoticeContent)
        case upToDate(current: ReleaseVersion)
    }

    private struct AlertAction {
        let title: String
        let handler: () -> Void
    }

    private enum Title {
        static let updatesMenu = "Updates"
        static let checkNow = "Check for Updates Now"
        static let checkNowHelp = "Checks GitHub Releases now for a newer version of SweetMX."
        static let automaticCheck = "Check for Updates Automatically"
        static let automaticCheckHelp = "Checks GitHub Releases at most once a day. Sends no personal or device information."
        static let checkingStatus = "Checking for Updates…"
        static let versionUnavailable = "Version Unavailable"
        static let updateAvailablePrefix = "Update Available: SweetMX "
        static let noticeEllipsis = "…"
        static let upToDateTitle = "SweetMX Is Up to Date"
        static let copyCommandButton = "Copy Command"
        static let openReleaseButton = "Open Release Page"
        static let laterButton = "Later"
        static let okButton = "OK"
    }

    private enum Symbol {
        static let updateAvailable = "arrow.down.circle.fill"
    }

    private let controller: UpdateController
    private let workspace: WorkspaceProtocol
    private let copyToPasteboard: @MainActor (String) -> Void
    /// Optional presentation seam so tests assert `AlertKind` without blocking on `NSAlert.runModal()`.
    private let presentAlert: ((AlertKind) -> Void)?
    private let noticeIcon: NSImage?

    /// Prevents overlapping clicks from starting duplicate install-source resolutions or stacked alerts.
    private var pendingNoticeTask: Task<Void, Never>?
    /// Guards against re-entrant `NSAlert.runModal()` presentations while an update dialog is open.
    private var isShowingModal = false

    /// Prominent top-level menu bar item shown only while a newer stable release is available.
    let noticeItem = NSMenuItem(title: "", action: #selector(openUpdateNotice), keyEquivalent: "")
    /// Submenu hosting status, manual check trigger, and the opt-out automatic-check switch.
    let menuItem = NSMenuItem(title: Title.updatesMenu, action: nil, keyEquivalent: "")

    private let statusItem = NSMenuItem(title: "", action: #selector(openUpdateNotice), keyEquivalent: "")
    private let checkNowItem = NSMenuItem(title: Title.checkNow, action: #selector(checkForUpdatesNow), keyEquivalent: "")
    private let automaticCheckItem = NSMenuItem(title: Title.automaticCheck, action: #selector(toggleAutomaticChecks), keyEquivalent: "")

    init(
        controller: UpdateController,
        workspace: WorkspaceProtocol = SystemWorkspace(),
        copyToPasteboard: @escaping @MainActor (String) -> Void = UpdateMenu.writePlainTextToPasteboard,
        presentAlert: ((AlertKind) -> Void)? = nil
    ) {
        self.controller = controller
        self.workspace = workspace
        self.copyToPasteboard = copyToPasteboard
        self.presentAlert = presentAlert
        noticeIcon = NSImage(systemSymbolName: Symbol.updateAvailable, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(hierarchicalColor: .controlAccentColor))
        super.init()

        configureItems()
        wireController()
        render(controller.currentState)
    }

    isolated deinit {
        pendingNoticeTask?.cancel()
    }

    /// Reconciles menu state with external preference edits right before AppKit displays the menu.
    func refreshOnMenuOpen() {
        controller.refreshFromPreferences()
    }

    /// Disables manual check while running or unversioned, enables `statusItem` only when idle with an
    /// update, and keeps the top-level `noticeItem` clickable whenever a newer release is known.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let state = controller.currentState
        if menuItem === checkNowItem {
            return !state.isChecking && state.currentVersion != nil
        }
        if menuItem === statusItem {
            guard !state.isChecking, state.currentVersion != nil,
                  case .updateAvailable = state.availability
            else {
                return false
            }
            return true
        }
        if menuItem === noticeItem {
            guard state.currentVersion != nil,
                  case .updateAvailable = state.availability
            else {
                return false
            }
            return true
        }
        return true
    }

    /// Builds localized dialog copy and action metadata for an available release.
    static func noticeContent(
        current: ReleaseVersion,
        latest: ReleaseVersion,
        source: InstallSource
    ) -> NoticeContent {
        let title = "SweetMX \(latest.canonical) Is Available"
        let message = if let command = source.upgradeCommand {
            """
            You are using SweetMX \(current.canonical) (installed with Homebrew). \
            Update in Terminal with:

            \(command)

            Your clips, recent apps, scratchpad notes, and settings stay.
            """
        } else {
            """
            You are using SweetMX \(current.canonical). Download SweetMX \
            \(latest.canonical) from GitHub Releases and replace SweetMX.app in \
            Applications.

            Your clips, recent apps, scratchpad notes, and settings stay.
            """
        }
        return NoticeContent(
            title: title,
            message: message,
            copyableCommand: source.upgradeCommand,
            releasePageURL: latest.releasePageURL
        )
    }

    /// Builds the menu tooltip without fabricating an install channel before Caskroom checks finish.
    static func menuToolTip(latest: ReleaseVersion, source: InstallSource?) -> String {
        guard let source else {
            return "SweetMX \(latest.canonical) is available."
        }
        if let command = source.upgradeCommand {
            return "SweetMX \(latest.canonical) is available. Update with: \(command)"
        }
        return "SweetMX \(latest.canonical) is available on GitHub Releases."
    }

    /// Builds the `NSAlert` describing how to update for the detected install path.
    static func makeNoticeAlert(for content: NoticeContent) -> NSAlert {
        makeAlert(
            title: content.title,
            message: content.message,
            buttonTitles: noticeActions(for: content, onCopy: nil, onOpen: nil).map(\.title)
        )
    }

    /// Builds the `NSAlert` confirming the running version is current after a manual check.
    static func makeUpToDateAlert(for current: ReleaseVersion) -> NSAlert {
        makeAlert(
            title: Title.upToDateTitle,
            message: upToDateMessage(for: current),
            buttonTitles: [Title.okButton]
        )
    }

    // MARK: - Setup & Rendering

    private static func upToDateMessage(for current: ReleaseVersion) -> String {
        "SweetMX \(current.canonical) is the latest release."
    }

    private static func noticeActions(
        for content: NoticeContent,
        onCopy: ((String) -> Void)?,
        onOpen: ((URL) -> Void)?
    ) -> [AlertAction] {
        var actions: [AlertAction] = []
        if let command = content.copyableCommand {
            actions.append(AlertAction(title: Title.copyCommandButton) { onCopy?(command) })
        }
        actions.append(AlertAction(title: Title.openReleaseButton) { onOpen?(content.releasePageURL) })
        actions.append(AlertAction(title: Title.laterButton) {})
        return actions
    }

    private static func makeAlert(title: String, message: String, buttonTitles: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        for buttonTitle in buttonTitles {
            alert.addButton(withTitle: buttonTitle)
        }
        return alert
    }

    private func configureItems() {
        noticeItem.target = self
        noticeItem.isHidden = true

        statusItem.target = self
        checkNowItem.target = self
        checkNowItem.toolTip = Title.checkNowHelp
        automaticCheckItem.target = self
        automaticCheckItem.toolTip = Title.automaticCheckHelp

        let submenu = NSMenu(title: Title.updatesMenu)
        submenu.addItem(statusItem)
        submenu.addItem(checkNowItem)
        submenu.addItem(.separator())
        submenu.addItem(automaticCheckItem)
        menuItem.submenu = submenu
    }

    private func wireController() {
        controller.onStateChange = { [weak self] state in
            self?.render(state)
        }
        controller.onManualOutcome = { [weak self] outcome in
            self?.handleManualOutcome(outcome)
        }
    }

    private func render(_ state: UpdateController.State) {
        automaticCheckItem.state = state.isAutomaticCheckEnabled ? .on : .off

        switch (state.currentVersion, state.availability) {
        case let (_?, .updateAvailable(latest, source)):
            let noticeTitle = "\(Title.updateAvailablePrefix)\(latest.canonical)\(Title.noticeEllipsis)"
            let tip = Self.menuToolTip(latest: latest, source: source)
            noticeItem.isHidden = false
            noticeItem.title = noticeTitle
            noticeItem.image = noticeIcon
            noticeItem.toolTip = tip

            statusItem.title = state.isChecking ? Title.checkingStatus : noticeTitle
            statusItem.toolTip = state.isChecking ? nil : tip
        default:
            noticeItem.isHidden = true
            noticeItem.image = nil
            noticeItem.toolTip = nil
            statusItem.title = statusLineTitle(for: state)
            statusItem.toolTip = nil
        }
    }

    private func statusLineTitle(for state: UpdateController.State) -> String {
        if state.isChecking {
            return Title.checkingStatus
        }
        guard let current = state.currentVersion else {
            return Title.versionUnavailable
        }
        if state.availability == .upToDate {
            return "SweetMX \(current.canonical) (Up to Date)"
        }
        return "Current Version: \(current.canonical)"
    }

    // MARK: - Actions & Dialogs

    @objc private func checkForUpdatesNow() {
        controller.checkNow()
    }

    @objc private func toggleAutomaticChecks() {
        controller.setAutomaticCheckEnabled(!controller.isAutomaticCheckEnabled)
    }

    /// Waits for install-source detection before presenting so clicking a cached update right after
    /// launch never shows standalone download instructions for a Homebrew-managed install.
    @objc private func openUpdateNotice() {
        guard pendingNoticeTask == nil, !isShowingModal else { return }
        pendingNoticeTask = Task { [weak self] in
            guard let self else { return }
            defer { pendingNoticeTask = nil }
            guard let resolved = await controller.resolveAvailableUpdate(),
                  !Task.isCancelled
            else {
                return
            }
            presentUpdateNotice(current: resolved.current, latest: resolved.latest, source: resolved.source)
        }
    }

    private func handleManualOutcome(_ outcome: UpdateController.ManualOutcome) {
        switch outcome {
        case let .updateAvailable(current, latest, source):
            presentUpdateNotice(current: current, latest: latest, source: source)
        case let .upToDate(current):
            presentUpToDate(current)
        }
    }

    private func presentUpdateNotice(
        current: ReleaseVersion,
        latest: ReleaseVersion,
        source: InstallSource
    ) {
        let content = Self.noticeContent(current: current, latest: latest, source: source)
        if let presentAlert {
            presentAlert(.updateAvailable(content))
            return
        }
        let actions = Self.noticeActions(
            for: content,
            onCopy: { [weak self] command in self?.copyToPasteboard(command) },
            onOpen: { [weak self] url in self?.workspace.open(url) }
        )
        presentModal(title: content.title, message: content.message, actions: actions)
    }

    private func presentUpToDate(_ current: ReleaseVersion) {
        if let presentAlert {
            presentAlert(.upToDate(current: current))
            return
        }
        presentModal(
            title: Title.upToDateTitle,
            message: Self.upToDateMessage(for: current),
            actions: [AlertAction(title: Title.okButton) {}]
        )
    }

    private func presentModal(title: String, message: String, actions: [AlertAction]) {
        guard !isShowingModal else { return }
        isShowingModal = true
        // Present after AppKit finishes menu event tracking, matching other menu alerts.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { isShowingModal = false }
            let alert = Self.makeAlert(title: title, message: message, buttonTitles: actions.map(\.title))
            // Bring the menu-bar-only app forward so the modal dialog receives focus.
            NSApp.activate()
            let response = alert.runModal()
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            if actions.indices.contains(index) {
                actions[index].handler()
            }
        }
    }

    /// Writes plain `.string` only so copied commands never carry rich-text attributes.
    private static func writePlainTextToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
