// Root observable launcher facade coordinating modes, selection, actions, and submodels.
//
// Delegates async search generation, Return-key readiness waiting, selection-preservation policy,
// and background refresh observers to `LauncherSearchCoordinator` while consuming leaf `LauncherTypes`.

import AppKit
import Observation
import OSLog

/// On-demand explanation pairing active-query match position with local pick history for detail sheets.
struct AppRankingExplanation: Equatable, Sendable {
    let bundlePath: String
    let match: SearchMatchPosition
    let effectiveWeight: Double
    let totalPicks: Int
    let lastPickedAt: Date?
}

/// Mode, query, selection and status for the launcher, in terms of intents rather than views.
///
/// Keys, focus and windows stay with the shell; it translates them into these intents and draws what
/// the models publish.
@Observable
final class LauncherModel {
    /// Which list the launcher shows. Changing it without `switchMode` would leave rows from the other list.
    var mode: SearchMode = .applications
    /// The text the user typed; kept here so Esc and refreshes act on what is on screen.
    var query = ""
    /// Spoken hint on the search field naming the global shortcuts, set by the shell once they are known.
    /// Lives on the model because the field is a view that can only read what the model publishes.
    var searchShortcutHelp = ""
    /// Index of the highlighted row, or nil when focus is on the search field.
    private(set) var selection: Int?
    /// Per-row view of `selection`, written together with it so a selection move invalidates only the
    /// row losing it and the row gaining it; see `RowSelectionFlags`.
    @ObservationIgnored let rowSelection = RowSelectionFlags()

    /// Application results and launching, split out so each list owns its own search.
    let apps: AppSearchModel
    /// Clipboard results, replay and capture state, split out for the same reason.
    let clips: ClipboardModel
    /// Uninstall seams, switch, move slot, waiting results and footer line, split out for the same reason.
    let uninstall: UninstallSession

    /// Whether the launcher is on screen, because background refreshes only matter while it is.
    private(set) var isPresented = false

    /// Set by the shell; called after a launch, a paste, or `escape()` so the shell can close the window
    /// and restore focus to an in-process panel only when the user cancelled out.
    @ObservationIgnored var onDismiss: (LauncherDismissReason) -> Void = { _ in }
    /// Set by the app delegate so context-menu detail sheets can open the standalone ranking inspector.
    @ObservationIgnored var onOpenRankingInspector: (() -> Void)?

    /// The search a query change started. Awaiting it is how a caller knows the rows are final.
    var inFlightSearch: Task<Void, Never>? {
        searchCoordinator.inFlightSearch
    }

    @ObservationIgnored private let searchCoordinator: LauncherSearchCoordinator
    @ObservationIgnored private let logger = Logger(subsystem: LogSubsystem.name, category: "launcher")
    /// Tracks the highlighted item across background reorders and open confirmation prompts.
    @ObservationIgnored private var selectedRowID: LauncherRowID?
    /// Suppresses intermediate `resultsPublished` callbacks during `resetResults` so mode switches
    /// settle on one initial selection instead of flashing empty or stale highlights.
    @ObservationIgnored private var isResettingResults = false

    init(
        apps: AppSearchModel,
        clips: ClipboardModel,
        uninstall: UninstallDependencies,
        uninstallSettings: UninstallSettings = UninstallSettings()
    ) {
        self.apps = apps
        self.clips = clips
        searchCoordinator = LauncherSearchCoordinator(apps: apps, clips: clips)
        self.uninstall = UninstallSession(dependencies: uninstall, settings: uninstallSettings)
        wireSubmodels()
        searchCoordinator.observeBackgroundUpdates(
            onRefresh: { [weak self] refreshedMode in
                if refreshedMode == .applications {
                    self?.apps.handleIndexUpdate()
                }
                self?.refreshPreservingSelection(in: refreshedMode)
            },
            onReadAccessChange: { [weak self] senderID in
                guard let self, let manager = self.clips.manager, senderID == ObjectIdentifier(manager) else { return }
                self.clips.refreshCaptureState()
            }
        )
    }

    /// Builds the production object graph from the same seams the window always took, so tests can
    /// substitute the workspace, pasteboard, event source and file system.
    convenience init(
        workspace: WorkspaceProtocol = SystemWorkspace(),
        pasteboard: PasteboardProtocol = SystemPasteboard(),
        eventSource: EventSourceProtocol = SystemEventSource(),
        fileSystem: FileSystemProtocol = SystemFileManager(),
        uninstallSettings: UninstallSettings = UninstallSettings()
    ) {
        let usesLiveSystem = fileSystem is SystemFileManager
        let apps = AppSearchModel(
            workspace: workspace,
            fileSystem: fileSystem,
            recents: RecentApplicationsStore(
                storageURL: usesLiveSystem ? RecentApplicationsStore.defaultStorageURL() : nil
            ),
            usageStore: AppUsageStore(
                storageURL: usesLiveSystem ? AppUsageStore.defaultStorageURL() : nil,
                preferences: usesLiveSystem ? .standard : nil
            )
        )
        self.init(
            apps: apps,
            clips: ClipboardModel(
                replay: ClipboardReplay(workspace: workspace, pasteboard: pasteboard, eventSource: eventSource)
            ),
            uninstall: .live(
                workspace: workspace,
                fileSystem: fileSystem,
                installedApps: { [weak apps] in apps?.searchService?.applicationSnapshot().applications }
            ),
            uninstallSettings: uninstallSettings
        )
    }

    // MARK: - Derived state

    /// Rows in the active list, so views and key handling agree on what can be selected.
    var resultCount: Int {
        mode == .clipboard ? clips.rows.count : apps.rows.count
    }

    /// Tells the user which list they are searching, since both modes share one field.
    var placeholder: String {
        mode == .clipboard
            ? DesignTokens.Copy.searchClipboardPlaceholder
            : DesignTokens.Copy.searchApplicationsPlaceholder
    }

    /// Footer guidance for the current mode; launch feedback must not leak into clipboard mode.
    var status: LauncherStatus? {
        switch mode {
        case .clipboard: clips.removalStatus ?? clips.accessStatus
        case .applications: apps.launchStatus ?? uninstall.status
        }
    }

    /// Explains an empty list while leaving the search field in place.
    var emptyMessage: String? {
        guard resultCount == 0 else { return nil }
        let hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch mode {
        case .clipboard: return hasQuery ? DesignTokens.Copy.emptyClipMatches : DesignTokens.Copy.emptyHistory
        case .applications: return hasQuery ? DesignTokens.Copy.emptyApps : nil
        }
    }

    // MARK: - Presentation

    /// Starts a fresh session: previous feedback, query and results never carry over, so each opening
    /// looks the same whatever the user did last time. Call before the window activates, because the
    /// paste target is whichever app has focus at this moment.
    func show(mode requested: SearchMode? = nil, inProcessPasteTarget: (any InProcessPasteTarget)? = nil) {
        // First, while the app the user copied from still has focus, so a pending copy is credited to it.
        clips.setPanelVisible(true)
        clips.clearRemovalStatus()
        clearAppStatus()
        clips.beginReplay(inProcessTarget: inProcessPasteTarget)
        enter(requested ?? .applications)
        isPresented = true
    }

    /// Changes mode while the launcher is open. The removal message and the uninstall line survive
    /// because they describe history and the app list, which a mode flip does not change.
    func switchMode(to newMode: SearchMode) {
        apps.clearLaunchStatus()
        enter(newMode)
    }

    /// The shell calls this when the launcher closes, so nothing in flight can touch a hidden launcher.
    func hide() {
        clearAppStatus()
        clips.endReplay()
        clips.setPanelVisible(false)
        searchCoordinator.cancelWork()
        isPresented = false
    }

    /// Esc clears a typed query before closing, so reopening never shows stale text with a stale row.
    func escape() {
        searchCoordinator.cancelWork()
        if !query.isEmpty {
            query = ""
            setSelection(nil)
        }
        onDismiss(.cancelled)
    }

    // MARK: - Searching

    /// Applies the field text and searches off the main actor; the rows arrive when the search finishes.
    func setQuery(_ text: String) {
        updateQuery(text)
        startSearch(preservingSelection: false, immediately: false)
    }

    /// Same as `setQuery` but the rows are final on return, for callers that cannot await.
    func setQueryImmediately(_ text: String) {
        updateQuery(text)
        startSearch(preservingSelection: false, immediately: true)
    }

    private func updateQuery(_ text: String) {
        if text != query {
            clearAppStatus()
        }
        query = text
    }

    private func startSearch(preservingSelection: Bool, immediately: Bool) {
        searchCoordinator.startSearch(mode: mode, query: query, preservingSelection: preservingSelection, immediately: immediately)
    }

    /// Re-runs the current query after the underlying data changed, keeping the user's row if it survives.
    private func refreshPreservingSelection(in refreshedMode: SearchMode) {
        guard isPresented, mode == refreshedMode else { return }
        startSearch(preservingSelection: true, immediately: false)
    }

    // MARK: - Selection

    /// Moves the highlight one step at a time. Up from the first row hands focus back to the search
    /// field (nil), and down from the last row stays put, so held keys never wrap unexpectedly.
    func moveSelection(by delta: Int) {
        guard resultCount > 0 else { return }

        let newIndex = (selection ?? -1) + delta
        if newIndex < 0 {
            setSelection(nil, animated: true)
        } else if newIndex < resultCount {
            setSelection(newIndex, animated: true)
        }
    }

    /// Highlights a row the user pointed at; anything outside the list means no row.
    func select(_ index: Int) {
        setSelection((0 ..< resultCount).contains(index) ? index : nil, animated: true)
    }

    private func setSelection(_ index: Int?, animated: Bool = false) {
        selection = index
        rowSelection.select(index, animated: animated)
        selectedRowID = index.flatMap(rowID(at:))
    }

    /// Maps a visible row index to its typed identity for selection retention and pointer actions.
    func rowID(at index: Int) -> LauncherRowID? {
        switch mode {
        case .clipboard: clips.rows.indices.contains(index) ? .clipboard(clips.rows[index].id) : nil
        case .applications: apps.rows.indices.contains(index) ? .application(apps.rows[index].id) : nil
        }
    }

    private var rowIDs: [LauncherRowID] {
        switch mode {
        case .clipboard: clips.rows.map { .clipboard($0.id) }
        case .applications: apps.rows.map { .application($0.id) }
        }
    }

    // MARK: - Actions

    /// Launches the highlighted app or pastes the highlighted clip, then dismisses on success.
    ///
    /// Return waits for any in-flight search so later list changes cannot redirect the action.
    func activateSelection() {
        searchCoordinator.activateWhenReady(
            currentMode: { [weak self] in self?.mode },
            perform: { [weak self] in self?.activateCurrentRow() }
        )
    }

    /// Launches the app or pastes the clip the pointer double-clicked, cancelling in-flight searches
    /// first so a landing refresh cannot redirect the click.
    func activate(id: LauncherRowID) {
        searchCoordinator.cancelWork()
        switch (mode, id) {
        case let (.applications, .application(bundlePath)) where apps.rows.contains { $0.id == bundlePath }:
            Task { [apps] in _ = await apps.launch(bundlePath: bundlePath) }
        case let (.clipboard, .clipboard(clipID)):
            if !clips.replay(id: clipID, pasteAutomatically: true, dismiss: { onDismiss(.completed) }) {
                logStalePointerActivation()
            }
        case (.applications, _), (.clipboard, _):
            logStalePointerActivation()
        }
    }

    private func activateCurrentRow() {
        guard let index = selection else { return }
        switch mode {
        case .clipboard where clips.rows.indices.contains(index):
            clips.replay(id: clips.rows[index].id, pasteAutomatically: true) { onDismiss(.completed) }
        case .applications where apps.rows.indices.contains(index):
            let bundlePath = apps.rows[index].id
            Task { [apps] in _ = await apps.launch(bundlePath: bundlePath) }
        case .clipboard, .applications:
            break
        }
    }

    /// Only the mode is logged: row IDs are clip UUIDs or bundle paths, and neither may reach the log.
    private func logStalePointerActivation() {
        logger.info("Pointer activation skipped: row no longer listed, mode=\(String(describing: self.mode), privacy: .public)")
    }

    /// Copies the highlighted clip without pasting. Returns whether the key press was consumed, which in
    /// clipboard mode is always so, because the shortcut is reserved there even with nothing highlighted.
    func copySelection() -> Bool {
        guard mode == .clipboard else { return false }
        if let id = selectedClipID {
            copyClip(id: id)
        }
        return true
    }

    /// Copies a specific clip without pasting. Menus bind to the id so live capture reordering rows
    /// between opening the menu and choosing an item cannot copy the wrong clip.
    func copyClip(id: UUID) {
        guard mode == .clipboard else { return }
        clips.replay(id: id, pasteAutomatically: false) { onDismiss(.completed) }
    }

    /// The selected clip's identity is stable across live history updates while a prompt is open.
    var selectedClipID: UUID? {
        guard mode == .clipboard, case let .clipboard(id) = selectedRowID else { return nil }
        return id
    }

    /// The highlighted app's bundle path, which is its row identity. Read from the selection so a prompt
    /// opened by key or menu always names the row the person sees highlighted.
    var selectedAppPath: String? {
        guard mode == .applications, case let .application(path) = selectedRowID else { return nil }
        return path
    }

    /// Highlights the row now showing the app at `path` and returns its index, or returns nil and changes
    /// nothing when that app is no longer listed. A menu chosen after results changed uses it to keep the
    /// highlight and the prompt on the same app.
    @discardableResult
    func selectApp(path: String) -> Int? {
        guard mode == .applications, let index = apps.rows.firstIndex(where: { $0.id == path }) else { return nil }
        select(index)
        return index
    }

    /// A confirmation only applies while its clipboard session is still open.
    func removeClips(_ removal: ClipboardHistoryRemoval) {
        guard isPresented, mode == .clipboard else { return }
        clips.remove(removal)
    }

    /// Reports a finished uninstall in the footer. Only app search shows it, because the app list is
    /// what changed.
    func showUninstallStatus(_ status: LauncherStatus) {
        guard isPresented, mode == .applications else { return }
        uninstall.show(status)
    }

    /// The one reset of the app-search footer, so every path that drops a launch failure drops the
    /// uninstall line with it.
    private func clearAppStatus() {
        apps.clearLaunchStatus()
        uninstall.clearStatus()
    }

    /// Pauses or resumes capture so the user can copy secrets without them entering history.
    func toggleCapture() {
        clips.toggleCapture()
    }

    // MARK: - Dependencies & Fixtures

    /// Resets ranking history for a single app and refreshes active app search results if typed.
    func resetRanking(bundlePath: String) {
        apps.usageStore.reset(bundlePath: bundlePath)
        refreshActiveAppQueryIfNeeded()
    }

    /// Clears all ranking history and refreshes active app search results if typed.
    func clearAllRanking() {
        apps.usageStore.clearAll()
        refreshActiveAppQueryIfNeeded()
    }

    /// Builds an on-demand match and pick explanation for the context-menu detail sheet.
    func rankingExplanation(for bundlePath: String) -> AppRankingExplanation {
        apps.usageStore.refreshWeights()
        let entry = apps.usageStore.entry(for: bundlePath)
        let now = apps.usageStore.currentDate()
        let match = apps.searchService?.matchPosition(query: query, bundlePath: bundlePath)
            ?? SearchMatchPosition(
                query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                tier: .none,
                score: 0,
                rank: nil,
                totalMatches: 0
            )
        return AppRankingExplanation(
            bundlePath: bundlePath,
            match: match,
            effectiveWeight: entry?.effectiveWeight(at: now) ?? 0,
            totalPicks: entry?.totalPicks ?? 0,
            lastPickedAt: entry?.lastPickedAt
        )
    }

    private func refreshActiveAppQueryIfNeeded() {
        guard mode == .applications, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        refreshPreservingSelection(in: .applications)
    }

    /// Supplies the index once it exists, because the launcher opens before indexing finishes; the cache
    /// is reset so results from any earlier service cannot leak in.
    func setSearchService(_ service: SearchService) {
        apps.searchService = service
        service.resetCache()
    }

    /// Supplies the history once it has loaded, for the same reason the launcher cannot wait for it.
    func setClipboardManager(_ manager: ClipboardManager) {
        clips.setManager(manager)
    }

    /// Shows precomputed application results, for snapshot fixtures that bypass the index.
    func setApplicationResults(_ results: [SearchResult]) {
        mode = .applications
        resetResults { apps.setResults(results) }
    }

    /// Shows precomputed clipboard matches, for snapshot fixtures that bypass the history.
    func setClipboardMatches(_ matches: [ClipboardSearchMatch], query: String = "") {
        mode = .clipboard
        resetResults { clips.setMatches(matches, query: query) }
    }

    // MARK: - Internals

    /// Resets the query and results for `newMode` as one step. Both sub-models publish during it, but only
    /// the finished state is announced, so a view never renders a half-switched launcher.
    private func enter(_ newMode: SearchMode) {
        searchCoordinator.cancelWork()
        mode = newMode
        query = ""
        resetResults {
            switch newMode {
            case .clipboard:
                apps.clear()
                clips.searchImmediately("")
            case .applications:
                clips.clear()
                apps.clear()
                apps.usageStore.refreshWeights()
                apps.showRecents()
            }
        }
    }

    /// Runs `publish`, then starts selection at the first row once the whole set is in.
    private func resetResults(_ publish: () -> Void) {
        isResettingResults = true
        publish()
        isResettingResults = false
        setSelection(resultCount == 0 ? nil : 0)
    }

    private func wireSubmodels() {
        apps.onPublish = { [weak self] previousCount in self?.resultsPublished(in: .applications, previousCount: previousCount) }
        clips.onPublish = { [weak self] previousCount in self?.resultsPublished(in: .clipboard, previousCount: previousCount) }
        clips.onRowsRemoved = { [weak self] in self?.selectAfterClipboardRemoval() }
        clips.onRemovalFailed = { [weak self] in self?.refreshPreservingSelection(in: .clipboard) }
        apps.onLaunched = { [weak self] in self?.onDismiss(.completed) }
        apps.onRecentsChanged = { [weak self] in
            guard let self, isPresented, mode == .applications,
                  query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            searchCoordinator.withPreservedSelection { apps.showRecents() }
        }
    }

    /// Keep a surviving selection by identity. For a deleted selection, prefer its successor and use
    /// its predecessor at the end of the list, so the next keypress has a visible target.
    private func selectAfterClipboardRemoval() {
        guard mode == .clipboard else { return }
        guard let selection else {
            rowSelection.select(nil, animated: false)
            return
        }
        let survivingIndex = clips.rows.firstIndex { $0.id == selectedClipID }
        let adjacentIndex = clips.rows.isEmpty ? nil : min(selection, clips.rows.count - 1)
        setSelection(survivingIndex ?? adjacentIndex)
    }

    /// Picks the selection for freshly published rows. A refresh keeps the user's row when it is still
    /// listed, because reordering must not change what Return acts on; a new query starts at the top.
    private func resultsPublished(in publishedMode: SearchMode, previousCount: Int) {
        guard publishedMode == mode, !isResettingResults else { return }
        setSelection(searchCoordinator.nextSelectionAfterPublish(
            previousCount: previousCount,
            resultCount: resultCount,
            selectedRowID: selectedRowID,
            rowIDs: rowIDs
        ))
    }
}
