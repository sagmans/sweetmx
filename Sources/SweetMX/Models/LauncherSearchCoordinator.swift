// Async search generation, activation dispatch, publish selection policy, and background refresh wiring.
//
// Extracted from `LauncherModel` so race-sensitive task generation, Return-key waiting, pointer
// activation validation, and NotificationCenter refresh observers live behind one dedicated
// coordinator with no circular dependency on the root observable facade.

import Foundation
import OSLog

/// Coordinates in-flight asynchronous searches, selection-preservation handoff, Return/pointer
/// activation, and background index/clipboard refresh notifications for `LauncherModel`.
final class LauncherSearchCoordinator {
    /// The search a query change started. Awaiting it is how a caller knows the rows are final.
    private(set) var inFlightSearch: Task<Void, Never>?
    /// Whether the next published result set should preserve selection by row identity.
    var preservesSelectionOnPublish = false

    private let apps: AppSearchModel
    private let clips: ClipboardModel
    /// Whether the search in flight keeps the selection when it publishes; nil when none is pending. A
    /// typed query must never inherit a refresh's preserve flag, or it would keep the old query's row.
    private var pendingSearchPreserves: Bool?
    /// Identifies the newest search, so a superseded search finishing late cannot clear the pending state
    /// that belongs to the search that replaced it.
    private var searchGeneration = 0
    /// Set while a Return waits for a search. A second Return meanwhile is ignored, because two waiters
    /// would each act and a doubled paste is lost. Cleared by cancellation so a later session starts clean.
    private var pendingActivation: UUID?
    private var observers: [NSObjectProtocol] = []
    /// Logs superseded searches and stale pointer clicks using counts/modes only (never queries, clips, or paths).
    private let logger = Logger(
        subsystem: LogSubsystem.name,
        category: "launcher"
    )

    init(apps: AppSearchModel, clips: ClipboardModel) {
        self.apps = apps
        self.clips = clips
    }

    /// Isolated so teardown removes main-actor notification observers cleanly.
    isolated deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Starts observing background clipboard history, app index, and pasteboard read-access notifications.
    func observeBackgroundUpdates(
        onRefresh: @escaping @MainActor @Sendable (SearchMode) -> Void,
        onReadAccessChange: @escaping @MainActor @Sendable (ObjectIdentifier?) -> Void
    ) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        // Delivered on the main queue, which the compiler cannot see through the Sendable blocks.
        observers = [
            center.addObserver(forName: ClipboardManager.historyDidUpdate, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onRefresh(.clipboard) }
            },
            center.addObserver(forName: ApplicationIndexer.didUpdate, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onRefresh(.applications) }
            },
            center.addObserver(forName: ClipboardManager.readAccessDidChange, object: nil, queue: .main) { notification in
                let senderID = (notification.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated { onReadAccessChange(senderID) }
            },
        ]
    }

    /// Starts an application or clipboard search, cancelling any earlier in-flight search first.
    func startSearch(
        mode: SearchMode,
        query: String,
        preservingSelection: Bool,
        immediately: Bool
    ) {
        inFlightSearch?.cancel()
        inFlightSearch = nil
        // A refresh landing while a typed search is pending joins that search, which goes to the top.
        let preserving = preservingSelection && (pendingSearchPreserves ?? true)
        pendingSearchPreserves = nil
        preservesSelectionOnPublish = preserving
        searchGeneration &+= 1
        let generation = searchGeneration

        let queryLength = query.count
        let started = ContinuousClock.now
        switch mode {
        case .applications where query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            apps.resetSearchCache()
            apps.showRecents()
            preservesSelectionOnPublish = false
        case .applications:
            if immediately {
                apps.searchImmediately(query)
                preservesSelectionOnPublish = false
            } else {
                pendingSearchPreserves = preserving
                inFlightSearch = Task { [apps, weak self] in
                    await apps.search(query)
                    self?.searchFinished(generation, queryLength: queryLength, started: started)
                }
            }
        case .clipboard:
            if immediately {
                clips.searchImmediately(query)
                preservesSelectionOnPublish = false
            } else {
                pendingSearchPreserves = preserving
                inFlightSearch = Task { [clips, weak self] in
                    await clips.search(query)
                    self?.searchFinished(generation, queryLength: queryLength, started: started)
                }
            }
        }
    }

    /// Resolves the post-publish row index, preserving `selectedRowID` only when the publish was a
    /// background refresh rather than a fresh user query.
    func nextSelectionAfterPublish(
        previousCount: Int,
        resultCount: Int,
        selectedRowID: AnyHashable?,
        rowIDs: [AnyHashable]
    ) -> Int? {
        let preserving = preservesSelectionOnPublish
        preservesSelectionOnPublish = false
        guard preserving else { return resultCount == 0 ? nil : 0 }
        if previousCount == 0 {
            return resultCount == 0 ? nil : 0
        }
        if let selectedRowID, let index = rowIDs.firstIndex(of: selectedRowID) {
            return index
        }
        return nil
    }

    /// Cancels any active search and waiting Return activation, invalidating stale submodel publishes.
    func cancelWork() {
        inFlightSearch?.cancel()
        inFlightSearch = nil
        pendingSearchPreserves = nil
        // Hide, Esc and mode changes all pass here, so a waiting Return cannot outlive the state it was for.
        pendingActivation = nil
        apps.invalidatePendingSearch()
        clips.invalidatePendingSearch()
    }

    /// Runs `perform` immediately when no search is pending, or waits until the active search settles
    /// in the same mode without allowing duplicate Return presses to double-fire.
    func activateWhenReady(
        currentMode: @escaping () -> SearchMode?,
        perform: @escaping () -> Void
    ) {
        guard pendingSearchPreserves != nil, inFlightSearch != nil else {
            // A waiter may still hold the token for one more hop after its search published. Taking the
            // token here makes that waiter stand down, or this press and the waiter would both act.
            pendingActivation = nil
            perform()
            return
        }
        guard pendingActivation == nil, let modeAtPress = currentMode() else { return }
        let token = UUID()
        pendingActivation = token
        Task { [weak self] in
            var awaited: Task<Void, Never>?
            while let self, pendingSearchPreserves != nil, let search = inFlightSearch, search != awaited {
                awaited = search
                await search.value
            }
            guard let self else { return }
            // Cancelled or mode-switched meanwhile means the user moved on; acting now would hit another list.
            guard pendingActivation == token else { return }
            // Every exit releases the guard, or the next Return would be ignored forever.
            pendingActivation = nil
            guard currentMode() == modeAtPress else { return }
            perform()
        }
    }

    /// Launches the app or pastes the clip identified by `id` in `mode`. When `logIfMissing` is true
    /// (pointer double-click), cancels in-flight searches first so a landing refresh cannot redirect the click.
    func activateItem(
        id: AnyHashable,
        mode: SearchMode,
        cancelPending: Bool,
        onCompleted: @escaping () -> Void
    ) {
        if cancelPending {
            cancelWork()
        }
        switch mode {
        case .clipboard:
            guard let clipID = id.base as? UUID,
                  clips.replay(id: clipID, pasteAutomatically: true, dismiss: onCompleted)
            else {
                if cancelPending {
                    logStaleActivation(mode: mode)
                }
                return
            }
        case .applications:
            guard let bundlePath = id.base as? String,
                  !cancelPending || apps.rows.contains(where: { $0.id == bundlePath })
            else {
                logStaleActivation(mode: mode)
                return
            }
            Task { [apps] in _ = await apps.launch(bundlePath: bundlePath) }
        }
    }

    /// Only the mode is logged: the id is a clip or a bundle path, and neither may reach the log.
    private func logStaleActivation(mode: SearchMode) {
        logger.info("Pointer activation skipped: row no longer listed, mode=\(String(describing: mode), privacy: .public)")
    }

    /// A superseded search must not clear the flag of the search that replaced it.
    ///
    /// A superseded or cancelled search is logged once, so slow searches that keep being replaced while
    /// the user types can be seen. Counts only: the query text is what the user searched for and never
    /// reaches the log.
    private func searchFinished(_ generation: Int, queryLength: Int, started: ContinuousClock.Instant) {
        guard generation == searchGeneration, !Task.isCancelled else {
            let elapsed = started.duration(to: .now) / .milliseconds(1)
            logger.debug("Search superseded: queryLength=\(queryLength, privacy: .public) elapsedMs=\(elapsed, privacy: .public)")
            return
        }
        pendingSearchPreserves = nil
    }
}
