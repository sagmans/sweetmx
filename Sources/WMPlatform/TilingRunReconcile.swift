// Window discovery, per-app rule placement, native full-screen tracking, and drag/resize settling
// for `TilingRun`. Uses `AccessibleWindow.classify()` so `AXFullScreen` is queried once per window.

import Foundation
import WMCore

extension TilingRun {
    /// The windows of one app, sorted in a single Accessibility attribute pass by what tiling does
    /// with them.
    private struct Listing {
        /// Every live window the app lists on this desktop, keyed by `WindowID`.
        let present: [WindowID: AccessibleWindow]
        let tileable: [AccessibleWindow]
        /// Listed windows currently in macOS native full screen (`AXFullScreen == true`).
        let fullScreenWindows: [AccessibleWindow]
        /// Listed windows minimized to the Dock (`AXMinimized == true`), tracked separately from
        /// on-screen floating windows so only true screen departures trigger close-fallback recovery.
        let minimizedWindows: Set<WindowID>

        init(of application: AccessibleApplication) throws(AccessibilityFailure) {
            let listed = try application.windows()
            guard try !application.isHidden() else {
                var hiddenPresent: [WindowID: AccessibleWindow] = Dictionary(minimumCapacity: listed.count)
                for window in listed where hiddenPresent[window.id] == nil {
                    hiddenPresent[window.id] = window
                }
                present = hiddenPresent
                tileable = []
                fullScreenWindows = []
                // App-wide hide (Cmd+H) floats every window without recording single-window departures.
                minimizedWindows = []
                return
            }
            var present: [WindowID: AccessibleWindow] = Dictionary(minimumCapacity: listed.count)
            var tileable: [AccessibleWindow] = []
            var fullScreenWindows: [AccessibleWindow] = []
            var minimizedWindows: Set<WindowID> = []
            for window in listed {
                let classification: WindowClassification
                do {
                    classification = try window.classify()
                } catch .gone {
                    // Closed between `kAXWindowsAttribute` and `classify()`; leave out of `present`
                    // so reconciliation drops it instead of floating a destroyed element.
                    continue
                } catch .unsupported {
                    // A window that reports nothing usable stays in `present` so tiling floats it.
                    classification = .floating
                }
                if present[window.id] == nil {
                    present[window.id] = window
                }
                switch classification {
                case .tileable:
                    tileable.append(window)
                case .fullScreen:
                    fullScreenWindows.append(window)
                case .minimized:
                    minimizedWindows.insert(window.id)
                case .floating:
                    break
                }
            }
            self.present = present
            self.tileable = tileable
            self.fullScreenWindows = fullScreenWindows
            self.minimizedWindows = minimizedWindows
        }
    }

    private enum DiscoveredKind {
        case tileable(Rect)
        case fullScreen(Rect?)
    }

    private struct DiscoveredWindow {
        let window: AccessibleWindow
        let processID: pid_t
        let bundleIdentifier: String?
        let kind: DiscoveredKind

        var frame: Rect? {
            switch kind {
            case let .tileable(rect): rect
            case let .fullScreen(rect): rect
            }
        }

        var isFullScreen: Bool {
            if case .fullScreen = kind {
                return true
            }
            return false
        }
    }

    /// Replays `session` against every live tileable and native-full-screen window of `processes`
    /// in a single pass so windows move directly to their restored workspaces without flashing onto
    /// Workspace 1. Returns false when replay fails closed so the caller falls back to fresh tiling.
    func replayInitialSession(_ session: WMSessionSnapshot, processes: [pid_t]) -> Bool {
        guard ensureActiveUnlocked() else { return false }
        let discovered = discoverInitialWindows(processes)
        guard ensureActiveUnlocked() else { return false }
        let liveWindows = buildLiveWindowInputs(discovered)

        guard let result = WMState.replaying(
            session,
            displays: configuration.display.screens,
            gaps: configuration.gaps,
            currentBootSessionID: PrivateFileStore.currentBootSessionID,
            liveWindows: liveWindows
        ) else { return false }

        for entry in discovered {
            let id = entry.window.id
            // Only adopt a saved pre-tiling frame for an exact same-boot `(windowID, processID)`
            // match; a restarted app under a new PID keeps its own live pre-tiling frame.
            let savedOriginal: Rect? = if result.isSameBoot,
                                          let matched = result.matchedWindows[id],
                                          matched.id == id,
                                          matched.processID == entry.processID,
                                          let frame = matched.originalFrame,
                                          frame.isUsable
            {
                frame
            } else {
                nil
            }
            switch entry.kind {
            case let .fullScreen(frame):
                let fallback = frame.flatMap { $0.isUsable ? $0 : nil } ?? configuration.display.tilingArea
                let original = StrandedWindows.adopt(id, clampTo: configuration.display)?.original
                    ?? savedOriginal
                    ?? fallback
                tracked[id] = Tracked(
                    window: entry.window,
                    processID: entry.processID,
                    original: original,
                    knownSize: nil,
                    placement: .fullScreen
                )
            case let .tileable(frame):
                let first = firstFrame(of: id, now: frame, savedOriginal: savedOriginal)
                tracked[id] = Tracked(
                    window: entry.window,
                    processID: entry.processID,
                    original: first.original,
                    knownSize: frame.size,
                    placement: first.isInPlace ? .tiled(settled: nil) : .hidden
                )
            }
            watchWindow(entry.window, processID: entry.processID)
        }

        let initialEffects = Presentation(of: state).effects(to: Presentation(of: result.state))
        state = result.state
        let limits = apply(initialEffects, raise: true, outgoingFocus: nil)
        if !limits.isEmpty {
            step(limits, raise: false)
        } else {
            publishCrashRescue()
            publishWorkspaceSummary()
        }
        // Protect a non-empty persisted session until a real window opens or the user issues a
        // command (for example right after macOS login before apps open windows).
        preservingEmptyStartupSession = discovered.isEmpty && !session.windows.isEmpty
        if !preservingEmptyStartupSession {
            scheduleSessionSave(immediate: true)
        }
        return true
    }

    private func discoverInitialWindows(_ processes: [pid_t]) -> [DiscoveredWindow] {
        var tileableFound: [(entry: DiscoveredWindow, frame: Rect)] = []
        var fullScreenFound: [DiscoveredWindow] = []

        for processID in processes {
            guard let watched = applications[processID], appRule(for: processID) != .float, let listing = attempt(processID, { () throws(AccessibilityFailure) in
                try Listing(of: watched.application)
            }) else { continue }

            for window in listing.tileable {
                if let frame = attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) {
                    let entry = DiscoveredWindow(
                        window: window,
                        processID: processID,
                        bundleIdentifier: watched.bundleIdentifier,
                        kind: .tileable(frame)
                    )
                    tileableFound.append((entry, frame))
                }
            }
            for window in listing.fullScreenWindows {
                let frame = attempt(processID) { () throws(AccessibilityFailure) in try window.frame() }
                fullScreenFound.append(DiscoveredWindow(
                    window: window,
                    processID: processID,
                    bundleIdentifier: watched.bundleIdentifier,
                    kind: .fullScreen(frame)
                ))
            }
        }

        tileableFound.sort {
            ($0.frame.x, $0.frame.y, $0.entry.window.id) < ($1.frame.x, $1.frame.y, $1.entry.window.id)
        }
        fullScreenFound.sort { $0.window.id < $1.window.id }
        return tileableFound.map(\.entry) + fullScreenFound
    }

    private func buildLiveWindowInputs(_ discovered: [DiscoveredWindow]) -> [SessionLiveWindow] {
        discovered.map { entry in
            SessionLiveWindow(
                id: entry.window.id,
                processID: entry.processID,
                bundleIdentifier: entry.bundleIdentifier,
                display: entry.frame.flatMap(visibleDisplay(for:)),
                ruleWorkspace: appRule(for: entry.processID)?.workspaceCoord,
                isFullScreen: entry.isFullScreen
            )
        }
    }

    /// Initial frame, hiding-corner status, and physical display resolved when adopting a window.
    private struct InitialFrame {
        let original: Rect
        let isInPlace: Bool
        let display: DisplayID?
    }

    /// Accumulates one reconcile pass so pre-creation transitions (`destroyed`, full-screen
    /// enter/exit) fold into a pure `WMState` snapshot before workspace-pinned creations resolve.
    private struct ReconcileBatch {
        var inputs: [Input] = []
        var unfloated: [(id: WindowID, processID: pid_t, display: DisplayID?)] = []
        var found: [(window: AccessibleWindow, processID: pid_t, frame: Rect)] = []
        /// Visible active-workspace windows closed or minimized during this pass, grouped by
        /// owning process so close-fallback arming and focus recovery stay scoped per PID.
        var departedVisible: [pid_t: Set<WindowID>] = [:]
    }

    /// Compares what the run holds with the windows the apps have now, and tells the model the
    /// difference. A window leaves only when it is known why: closed, native full screen, floating
    /// by per-app rule, or no longer a window to tile.
    func reconcile(
        _ processes: [pid_t],
        trigger: FocusTracker.Trigger = .passive
    ) {
        if handleVisibleDepartures(reconcileWindows(processes)) {
            return
        }
        followSystemFocus(trigger: trigger)
    }

    /// Reconciles the window inventory of `processes` and steps layout changes without running
    /// system-focus resolution, so activation retries can update tracked windows before probing.
    /// Returns visible active-workspace windows that closed or minimized during this pass, grouped
    /// by owning process, so every caller handles close-fallback protection explicitly.
    func reconcileWindows(_ processes: [pid_t]) -> [pid_t: Set<WindowID>] {
        guard ensureActiveUnlocked() else { return [:] }
        var batch = ReconcileBatch()
        for processID in processes {
            reconcileProcess(processID, into: &batch)
        }
        if !batch.unfloated.isEmpty || !batch.found.isEmpty {
            // Fold pre-creation transitions (closes, floats, full-screen enter/exit) so rule
            // placement evaluates against the post-transition active workspace without stepping
            // sibling creations from this same batch into `placementState`.
            let placementState = batch.inputs.reduce(state) { current, input in
                reduce(current, input).state
            }
            for entry in batch.unfloated {
                batch.inputs.append(creationInput(
                    for: entry.id,
                    processID: entry.processID,
                    display: entry.display,
                    in: placementState
                ))
            }
            // Left to right, then top to bottom: tiling keeps the order the windows already had.
            for (window, processID, frame) in batch.found.sorted(by: { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) }) {
                let first = firstFrame(of: window.id, now: frame)
                // A window that may be at the corner stays on record as hidden until a move brings it in.
                tracked[window.id] = Tracked(window: window, processID: processID, original: first.original,
                                             knownSize: frame.size,
                                             placement: first.isInPlace ? .tiled(settled: nil) : .hidden)
                watchWindow(window, processID: processID)
                batch.inputs.append(creationInput(
                    for: window.id,
                    processID: processID,
                    display: first.display,
                    in: placementState
                ))
            }
        }
        step(batch.inputs, raise: false)
        return batch.departedVisible
    }

    private func reconcileProcess(_ processID: pid_t, into batch: inout ReconcileBatch) {
        guard let watched = applications[processID] else { return }
        if appRule(for: processID) == .float {
            reconcileForcedFloat(processID, into: &batch)
            return
        }
        guard let listing = attempt(processID, { () throws(AccessibilityFailure) in
            try Listing(of: watched.application)
        }) else { return }

        let tileable = Set(listing.tileable.map(\.id))
        for id in windows(of: processID) where !tileable.contains(id) {
            reconcileUntiledWindow(id, processID: processID, listing: listing, into: &batch)
        }
        for window in listing.tileable {
            reconcileTileableWindow(window, processID: processID, into: &batch)
        }
    }

    private func reconcileForcedFloat(_ processID: pid_t, into batch: inout ReconcileBatch) {
        for id in windows(of: processID) {
            if probeAbsent(id) == .gone {
                dropDeparted(id, into: &batch)
            } else if tracked[id]?.placement != .floating {
                batch.inputs += float(id)
            }
        }
    }

    private func reconcileUntiledWindow(
        _ id: WindowID,
        processID: pid_t,
        listing: Listing,
        into batch: inout ReconcileBatch
    ) {
        if let liveWindow = listing.present[id] {
            syncTrackedWindow(liveWindow)
            if listing.fullScreenWindows.contains(where: { $0.id == id }) {
                batch.inputs += enterFullScreen(id)
            } else {
                let recordDeparture = listing.minimizedWindows.contains(id) && isVisibleOnCurrentWorkspace(id)
                let floated = float(id)
                batch.inputs += floated
                if recordDeparture, !floated.isEmpty {
                    batch.departedVisible[processID, default: []].insert(id)
                }
            }
            return
        }
        switch probeAbsent(id) {
        case .gone:
            dropDeparted(id, into: &batch)
        case .fullScreen:
            batch.inputs += enterFullScreen(id)
        case .alive, nil:
            break
        }
    }

    /// Drops a closed window from `tracked` and records its departure when it was visible on
    /// `state.currentCoord`, avoiding duplicated visibility and batch bookkeeping across callers.
    private func dropDeparted(_ id: WindowID, into batch: inout ReconcileBatch) {
        let processID = tracked[id]?.processID
        let wasVisible = isVisibleOnCurrentWorkspace(id)
        guard let input = drop(id) else { return }
        batch.inputs.append(input)
        if wasVisible, let processID {
            batch.departedVisible[processID, default: []].insert(id)
        }
    }

    /// Probes a tracked window absent from `kAXWindowsAttribute` (or owned by a forced-float app)
    /// through `attempt(on:)` so closed retained windows drop cleanly without `.gone` retry loops
    /// while stalls, denials, and live windows on other Spaces fail closed.
    private func probeAbsent(_ id: WindowID) -> RetainedWindowState? {
        guard let known = tracked[id] else { return nil }
        guard WindowServer.ownerPID(of: id) == known.processID else { return .gone }
        guard let state = attempt(on: id, { window throws(AccessibilityFailure) in try window.probeRetained() }) else {
            return nil
        }
        if state != .gone {
            watchWindow(known.window, processID: known.processID)
        }
        return state
    }

    private func reconcileTileableWindow(
        _ window: AccessibleWindow,
        processID: pid_t,
        into batch: inout ReconcileBatch
    ) {
        if let known = tracked[window.id] {
            if !known.window.hasSameElement(as: window),
               known.placement.isManagedInTree || known.processID != processID
            {
                if let input = drop(window.id) {
                    batch.inputs.append(input)
                }
            } else {
                syncTrackedWindow(window)
                guard !known.placement.isManagedInTree else { return }
                tracked[window.id]?.knownSize = nil
                tracked[window.id]?.placement = .tiled(settled: nil)
                if known.placement == .fullScreen, state.isFullScreen(window.id) {
                    batch.inputs.append(.event(.exitedFullScreen(window.id)))
                } else {
                    let display = attempt(processID) { () throws(AccessibilityFailure) in try window.frame() }
                        .flatMap(visibleDisplay(for:))
                    batch.unfloated.append((id: window.id, processID: processID, display: display))
                }
                return
            }
        }
        if let frame = attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) {
            batch.found.append((window, processID, frame))
        }
    }

    /// Keeps `tracked[window.id]` bound to the live `AXUIElement` and guarantees destroy
    /// notifications are registered (including when an observer attaches after initial discovery).
    private func syncTrackedWindow(_ window: AccessibleWindow) {
        guard let known = tracked[window.id] else { return }
        if !known.window.hasSameElement(as: window) {
            tracked[window.id]?.window = window
        }
        watchWindow(window, processID: known.processID)
    }

    private func watchWindow(_ window: AccessibleWindow, processID: pid_t) {
        guard let observer = applications[processID]?.observer, !observer.isWatching(window) else { return }
        _ = attempt(processID) { () throws(AccessibilityFailure) in
            try observer.watch(window)
        }
    }

    private func creationInput(
        for id: WindowID,
        processID: pid_t,
        display: DisplayID?,
        in placementState: WMState
    ) -> Input {
        guard let ruleWorkspace = appRule(for: processID)?.workspaceCoord else {
            return .event(.created(id, workspace: nil, display: display))
        }
        let targetIdentity = appIdentity(for: processID)
        let targetWorkspace = placementState.placementWorkspace(ruleWorkspace: ruleWorkspace) { candidateID in
            guard candidateID != id,
                  let known = tracked[candidateID],
                  known.placement != .floating
            else { return false }
            return appIdentity(for: known.processID) == targetIdentity
        }
        return .event(.created(id, workspace: targetWorkspace, display: display))
    }

    private func appIdentity(for processID: pid_t) -> AppIdentity {
        AppIdentity(bundleIdentifier: applications[processID]?.bundleIdentifier, processID: processID)
    }

    /// Physical display owning `frame`, or `nil` when `frame` is unusable or rests at a hiding
    /// corner so callers fail closed instead of pinning untrusted or hidden frames to the primary
    /// display.
    private func visibleDisplay(for frame: Rect) -> DisplayID? {
        guard frame.isUsable, !configuration.display.isHidden(frame, tolerance: AccessibleWindow.frameTolerance) else {
            return nil
        }
        return configuration.display.displayID(containing: frame)
    }

    /// The frame to give a new window back at the end. It is the frame the window has now,
    /// with two exceptions: a window an earlier stop or crash rescue could not restore keeps the
    /// frame on record, and any other window found parked at the hiding corner gets a place on the
    /// screen. `isInPlace` is false when the window may still sit at the hiding corner, and
    /// `display` identifies which physical display should own the window (`nil` falls back to
    /// `focusedDisplay`).
    private func firstFrame(
        of id: WindowID,
        now frame: Rect,
        savedOriginal: Rect? = nil
    ) -> InitialFrame {
        if let recorded = StrandedWindows.adopt(id, clampTo: configuration.display) {
            return InitialFrame(
                original: recorded.original,
                isInPlace: !recorded.needsReveal,
                display: visibleDisplay(for: recorded.original)
            )
        }
        let currentlyHidden = configuration.display.isHidden(frame, tolerance: AccessibleWindow.frameTolerance)
        if let savedOriginal, savedOriginal.isUsable {
            return InitialFrame(
                original: savedOriginal,
                isInPlace: !currentlyHidden,
                display: visibleDisplay(for: savedOriginal)
            )
        }
        if !currentlyHidden {
            return InitialFrame(original: frame, isInPlace: true, display: visibleDisplay(for: frame))
        }
        let area = configuration.display.tilingArea
        return InitialFrame(
            original: Rect(x: area.x, y: area.y, width: frame.width, height: frame.height),
            isInPlace: false,
            display: nil
        )
    }

    /// Removes a managed window from the tiling tree while macOS holds it in native full screen,
    /// keeping its `FullScreenSlot` in `WMState` so exiting full screen returns it to the exact
    /// slot. Floating windows stay floating so they can never be orphaned without a slot.
    private func enterFullScreen(_ id: WindowID) -> [Input] {
        guard let known = tracked[id], known.placement.isManagedInTree else { return [] }
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .fullScreen
        tracked[id]?.retriedOrigin = false
        tracked[id]?.rehideAttempts = 0
        focusTracker.forget(id)
        return [.event(.enteredFullScreen(id))]
    }

    /// A window that is still there but not one to tile now leaves the model and stays known.
    /// One that sits at the corner goes back to where it was first: nobody could find it there,
    /// and the model no longer says it is hidden. When that move fails the window stays as it
    /// is, and the next look at its app tries again.
    private func float(_ id: WindowID) -> [Input] {
        guard let known = tracked[id], known.placement != .floating else { return [] }
        if known.placement == .hidden {
            let safeOrigin = configuration.display.clampToVisible(known.original).origin
            guard attempt(on: id, { window throws(AccessibilityFailure) in try window.move(to: safeOrigin) }) != nil else { return [] }
        }
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .floating
        tracked[id]?.retriedOrigin = false
        tracked[id]?.rehideAttempts = 0
        focusTracker.forget(id)
        return [.event(.destroyed(id))]
    }

    /// The window closed. Returns the news for the model, when the model held the window.
    func drop(_ id: WindowID) -> Input? {
        guard let known = tracked.removeValue(forKey: id) else { return nil }
        applications[known.processID]?.observer?.forget(id)
        focusTracker.forget(id)
        return known.placement == .floating ? nil : .event(.destroyed(id))
    }

    // MARK: - Drag & Resize Settling

    func settleLater(_ processID: pid_t) {
        later(.now() + Timing.settleDelay) { run in
            guard run.pendingSettle.contains(processID) else { return }
            guard run.ensureActiveUnlocked() else {
                run.pendingSettle.remove(processID)
                return
            }
            guard !WindowServer.isDragging else {
                run.settleLater(processID)
                return
            }
            run.pendingSettle.remove(processID)
            run.settle(processID)
        }
    }

    /// Reconciles tiled windows of an app that moved away from their settled frames: reassigns a
    /// genuine user drag across monitors to the target display's tree, routes native full-screen or
    /// floating transitions through `reconcile`, and snaps same-display drags and resizes back into
    /// their tiles.
    private func settle(_ processID: pid_t) {
        guard ensureActiveUnlocked() else { return }
        var moved: [(id: WindowID, previousSettled: Rect?, actual: Rect)] = []
        var escapedHidden: [WindowID] = []
        var needsReconcile = false
        var focusCache: HiddenAuditFocusCache = (nil, [:])
        for id in windows(of: processID) {
            guard let placement = tracked[id]?.placement else { continue }
            switch placement {
            case .fullScreen:
                if attempt(on: id, { window throws(AccessibilityFailure) in try window.classify() }) == .tileable {
                    needsReconcile = true
                }
            case let .tiled(settled):
                guard let actual = attempt(on: id, { window throws(AccessibilityFailure) in try window.frame() }) else { continue }
                tracked[id]?.knownSize = actual.size
                guard actual != settled else { continue }
                if attempt(on: id, { window throws(AccessibilityFailure) in try window.classify() }) != .tileable {
                    needsReconcile = true
                } else {
                    moved.append((id: id, previousSettled: settled, actual: actual))
                }
            case .hidden:
                switch auditHiddenWindow(id, focusCache: &focusCache) {
                case .ok:
                    break
                case .needsReconcile:
                    needsReconcile = true
                case .escaped:
                    escapedHidden.append(id)
                }
            case .floating:
                continue
            }
        }
        if needsReconcile {
            reconcile([processID])
        }
        if configuration.display.monitors.count > 1 {
            let crossDisplayInputs = moved.compactMap { entry -> Input? in
                guard tracked[entry.id]?.placement == .tiled(settled: entry.previousSettled) else { return nil }
                return crossDisplayMove(for: entry.id, from: entry.previousSettled, to: entry.actual)
            }
            if !crossDisplayInputs.isEmpty {
                step(crossDisplayInputs, raise: false)
            }
        }
        // Only re-place windows that neither `reconcile` nor a cross-display drag already settled.
        let snapBack = moved.compactMap { entry -> WindowID? in
            guard tracked[entry.id]?.placement == .tiled(settled: entry.previousSettled) else { return nil }
            return entry.id
        }
        let stillHidden = escapedHidden.filter { tracked[$0]?.placement == .hidden }
        replace(snapBack + stillHidden)
    }

    /// Returns `.movedToDisplay` when `actual` reflects a genuine translation onto a different
    /// connected monitor rather than an in-place edge/corner resize or async min-size refusal.
    ///
    /// Relies on frame translation geometry rather than `kAXWindowMovedNotification` because
    /// AppKit emits only `kAXWindowResizedNotification` when moving a tall window onto a shorter
    /// display clamps its height simultaneously.
    private func crossDisplayMove(for id: WindowID, from settled: Rect?, to actual: Rect) -> Input? {
        guard let settled,
              Self.wasTranslated(from: settled, to: actual, tolerance: AccessibleWindow.frameTolerance),
              let sourceDisplay = state.displayID(of: id),
              let targetDisplay = visibleDisplay(for: actual),
              targetDisplay != sourceDisplay
        else { return nil }
        return .event(.movedToDisplay(id, targetDisplay))
    }

    /// True when both edges along at least one axis shifted in the same direction beyond
    /// `tolerance`, distinguishing real window translation from edge/corner resizes or symmetric
    /// in-place expansion.
    private static func wasTranslated(from settled: Rect, to actual: Rect, tolerance: Double) -> Bool {
        func axisShifted(_ startDelta: Double, _ endDelta: Double) -> Bool {
            abs(startDelta) > tolerance && abs(endDelta) > tolerance && (startDelta > 0) == (endDelta > 0)
        }
        return axisShifted(actual.x - settled.x, actual.maxX - settled.maxX)
            || axisShifted(actual.y - settled.y, actual.maxY - settled.maxY)
    }
}
