// Stateless startup session replay and live Accessibility window-inventory reconciliation for
// `TilingRun`. Uses `AccessibleWindow.classify()` so `AXFullScreen` is queried once per window.

import Foundation
import WMCore

/// Reconciles live Accessibility windows against `TilingWorld`, handling initial session replay,
/// per-app rules, native full-screen slots, and closed/minimized departures.
enum WindowReconciler {
    /// Classification of one window discovered during initial startup scan.
    enum DiscoveredKind {
        /// Standard resizable window with a verified live frame.
        case tileable(Rect)
        /// Native full-screen window; frame is optional because another Space may decline reads.
        case fullScreen(Rect?)
    }

    /// One tileable or native-full-screen window discovered during startup before replay or fresh tiling.
    struct DiscoveredWindow {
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

    /// Initial Accessibility window inventory paired with confirmed non-managed IDs and forced-float
    /// processes so startup replay never defers windows the user intentionally minimized or floated.
    struct InitialDiscovery {
        let windows: [DiscoveredWindow]
        /// Present non-tileable, non-full-screen window IDs belonging to visible (unhidden) apps.
        let confirmedNonManagedIDs: Set<WindowID>
        /// Processes excluded from tiling by a `float = true` rule at startup.
        let forcedFloatProcessIDs: Set<pid_t>
    }

    /// Output of preparing an initial session replay before applying layout effects.
    struct ReplayPlan {
        let state: WMState
        let effects: [Effect]
        /// True when a non-empty snapshot loaded before any managed window existed on screen.
        let preserveEmptySession: Bool
        /// Same-boot live windows omitted from initial AX discovery, kept for deferred restoration.
        let deferredSession: DeferredSession?
    }

    /// The windows of one app, sorted in a single Accessibility attribute pass by what tiling does
    /// with them.
    private struct Listing {
        let present: [WindowID: AccessibleWindow]
        let tileable: [AccessibleWindow]
        let fullScreenWindows: [AccessibleWindow]
        /// Listed windows minimized to the Dock (`AXMinimized == true`), tracked separately from
        /// on-screen floating windows so only true screen departures trigger close-fallback recovery.
        let minimizedWindows: Set<WindowID>
        /// Windows definitively classified as minimized or floating (excluding `.unsupported` errors
        /// so transient Accessibility failures never permanently prune deferred session entries).
        let confirmedNonManaged: Set<WindowID>
        /// True when the app is hidden (`Cmd+H`); its listed windows must not be treated as
        /// permanently non-managed during deferred session discovery.
        let isAppHidden: Bool

        init(of application: AccessibleApplication) throws(AccessibilityFailure) {
            let listed = try application.windows()
            guard try !application.isHidden() else {
                // Keep `present` populated while clearing `tileable` so hidden-app windows float
                // instead of being mistaken for closed windows.
                var hiddenPresent: [WindowID: AccessibleWindow] = Dictionary(minimumCapacity: listed.count)
                for window in listed where hiddenPresent[window.id] == nil {
                    hiddenPresent[window.id] = window
                }
                present = hiddenPresent
                tileable = []
                fullScreenWindows = []
                // App-wide hide (Cmd+H) floats every window without recording single-window departures.
                minimizedWindows = []
                confirmedNonManaged = []
                isAppHidden = true
                return
            }
            var present: [WindowID: AccessibleWindow] = Dictionary(minimumCapacity: listed.count)
            var tileable: [AccessibleWindow] = []
            var fullScreenWindows: [AccessibleWindow] = []
            var minimizedWindows: Set<WindowID> = []
            var confirmedNonManaged: Set<WindowID> = []
            for window in listed {
                let classification: WindowClassification
                var classifiedDefinitively = true
                do {
                    classification = try window.classify()
                } catch .gone {
                    continue
                } catch .unsupported {
                    classification = .floating
                    classifiedDefinitively = false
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
                    confirmedNonManaged.insert(window.id)
                case .floating:
                    if classifiedDefinitively {
                        confirmedNonManaged.insert(window.id)
                    }
                }
            }
            self.present = present
            self.tileable = tileable
            self.fullScreenWindows = fullScreenWindows
            self.minimizedWindows = minimizedWindows
            self.confirmedNonManaged = confirmedNonManaged
            isAppHidden = false
        }
    }

    private struct InitialFrame {
        let original: Rect
        let isInPlace: Bool
        let display: DisplayID?
    }

    struct ReconcileBatch {
        var inputs: [Input] = []
        var unfloated: [(id: WindowID, processID: pid_t, display: DisplayID?)] = []
        var found: [(window: AccessibleWindow, processID: pid_t, frame: Rect)] = []
        var foundFullScreen: [(window: AccessibleWindow, processID: pid_t, frame: Rect?)] = []
        var exitedFullScreen: Set<WindowID> = []
        var nonManagedPending: Set<WindowID> = []
        /// Visible active-workspace windows closed or minimized during this pass, grouped by PID.
        var departedVisible: [pid_t: Set<WindowID>] = [:]
    }

    /// Physical display owning `frame`, or `nil` when `frame` is unusable or rests at a hiding
    /// corner so callers fail closed instead of pinning untrusted or hidden frames to the primary
    /// display.
    static func visibleDisplay(for frame: Rect, on display: Display) -> DisplayID? {
        guard frame.isUsable, !display.isHidden(frame, tolerance: AccessibleWindow.frameTolerance) else {
            return nil
        }
        return display.displayID(containing: frame)
    }

    /// Lists every live tileable and native-full-screen window of `targetProcesses` in deterministic
    /// left-to-right, top-to-bottom order ahead of initial session replay, recording forced-float
    /// apps and confirmed non-managed windows of visible apps.
    static func discoverInitialWindows(_ targetProcesses: [pid_t], in world: TilingWorld) -> InitialDiscovery {
        var tileableFound: [(entry: DiscoveredWindow, frame: Rect)] = []
        var fullScreenFound: [DiscoveredWindow] = []
        var confirmedNonManagedIDs: Set<WindowID> = []
        var forcedFloatProcessIDs: Set<pid_t> = []

        for processID in targetProcesses {
            guard let application = world.processes.application(for: processID) else { continue }
            if world.processes.appRule(for: processID, rules: world.configuration.rules) == .float {
                forcedFloatProcessIDs.insert(processID)
                continue
            }
            guard let listing = world.processes.attempt(processID, { () throws(AccessibilityFailure) in try Listing(of: application) }) else {
                continue
            }

            let bundleID = world.processes.bundleIdentifier(for: processID)
            for window in listing.tileable {
                if let frame = world.processes.attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) {
                    let entry = DiscoveredWindow(window: window, processID: processID, bundleIdentifier: bundleID, kind: .tileable(frame))
                    tileableFound.append((entry, frame))
                }
            }
            for window in listing.fullScreenWindows {
                let frame = world.processes.attempt(processID) { () throws(AccessibilityFailure) in try window.frame() }
                fullScreenFound.append(DiscoveredWindow(window: window, processID: processID, bundleIdentifier: bundleID, kind: .fullScreen(frame)))
            }
            if !listing.isAppHidden {
                confirmedNonManagedIDs.formUnion(listing.confirmedNonManaged)
            }
        }

        tileableFound.sort { ($0.frame.x, $0.frame.y, $0.entry.window.id) < ($1.frame.x, $1.frame.y, $1.entry.window.id) }
        fullScreenFound.sort { $0.window.id < $1.window.id }
        return InitialDiscovery(
            windows: tileableFound.map(\.entry) + fullScreenFound,
            confirmedNonManagedIDs: confirmedNonManagedIDs,
            forcedFloatProcessIDs: forcedFloatProcessIDs
        )
    }

    /// Replays `session` against `discovery.windows` in a single pass, populating `world.placements`,
    /// registering destroy observers, and deferring same-boot WindowServer-live windows absent from AX.
    static func buildInitialSessionReplay(
        _ session: WMSessionSnapshot,
        discovery: InitialDiscovery,
        in world: inout TilingWorld
    ) -> ReplayPlan? {
        let discovered = discovery.windows
        let display = world.configuration.display
        let rules = world.configuration.rules
        let liveWindows = discovered.map { sessionLiveWindow(for: $0, in: world) }
        guard let result = WMState.replaying(
            session,
            displays: display.screens,
            gaps: world.configuration.gaps,
            currentBootSessionID: PrivateFileStore.currentBootSessionID,
            liveWindows: liveWindows
        ) else { return nil }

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
            trackDiscoveredWindow(entry, savedOriginal: savedOriginal, in: &world)
        }

        let deferredSession = DeferredSessionReconciler.makeDeferredSession(
            session: session,
            discovery: discovery,
            result: result,
            rules: rules
        )
        let initialEffects = Presentation(of: world.state).effects(to: Presentation(of: result.state))
        return ReplayPlan(
            state: result.state,
            effects: initialEffects,
            preserveEmptySession: discovered.isEmpty && !session.windows.isEmpty,
            deferredSession: deferredSession
        )
    }

    /// Reconciles live window inventory for `targetProcesses`, steps layout changes in `world`, and
    /// returns visible active-workspace windows that closed or minimized during this pass.
    static func reconcileWindows(_ targetProcesses: [pid_t], in world: inout TilingWorld, onUntrackFocus: (WindowID) -> Void) -> [pid_t: Set<WindowID>] {
        var batch = ReconcileBatch()
        for processID in targetProcesses {
            reconcileProcess(processID, in: &world, onUntrackFocus: onUntrackFocus, into: &batch)
        }
        var deferredPrune: DeferredSession.PruneOutcome = .unchanged
        if world.deferredSession != nil {
            if !batch.nonManagedPending.isEmpty {
                deferredPrune = deferredPrune.merging(world.dropDeferredWindows(batch.nonManagedPending))
            }
            deferredPrune = deferredPrune.merging(world.pruneClosedDeferredWindows())
            if let deferred = world.deferredSession,
               DeferredSessionReconciler.hasAppearingPending(in: batch, deferred: deferred)
            {
                switch DeferredSessionReconciler.tryApplyDeferredBatch(&batch, in: &world) {
                case .applied:
                    return batch.departedVisible
                case let .fellThrough(pruneOutcome):
                    deferredPrune = deferredPrune.merging(pruneOutcome)
                }
            }
        }
        if !batch.unfloated.isEmpty || !batch.found.isEmpty {
            // Fold pre-creation transitions (closes, floats, full-screen enter/exit) so rule
            // placement evaluates against the post-transition active workspace without stepping
            // sibling creations from this same batch into `placementState`.
            let placementState = batch.inputs.reduce(world.state) { reduce($0, $1).state }
            for entry in batch.unfloated {
                batch.inputs.append(creationInput(for: entry.id, processID: entry.processID, display: entry.display, in: placementState, world: world))
            }
            // Left to right, then top to bottom: tiling keeps the order the windows already had.
            for (window, processID, frame) in batch.found.sorted(by: { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) }) {
                let first = firstFrame(of: window.id, now: frame, display: world.configuration.display)
                world.placements.track(window.id, WindowPlacementStore.Tracked(window: window, processID: processID, original: first.original, knownSize: frame.size, placement: first.isInPlace ? .tiled(settled: nil) : .hidden))
                world.processes.watchWindow(window, processID: processID)
                batch.inputs.append(creationInput(for: window.id, processID: processID, display: first.display, in: placementState, world: world))
            }
        }
        world.step(batch.inputs, deferredPrune: deferredPrune)
        return batch.departedVisible
    }

    private static func reconcileProcess(_ processID: pid_t, in world: inout TilingWorld, onUntrackFocus: (WindowID) -> Void, into batch: inout ReconcileBatch) {
        guard let application = world.processes.application(for: processID) else { return }
        if world.processes.appRule(for: processID, rules: world.configuration.rules) == .float {
            reconcileForcedFloat(processID, in: &world, onUntrackFocus: onUntrackFocus, into: &batch)
            return
        }
        guard let listing = world.processes.attempt(processID, { () throws(AccessibilityFailure) in try Listing(of: application) }) else { return }

        let tileable = Set(listing.tileable.map(\.id))
        if let deferred = world.deferredSession {
            if !listing.isAppHidden {
                for id in listing.confirmedNonManaged where deferred.contains(id, processID: processID) {
                    batch.nonManagedPending.insert(id)
                }
            }
            for window in listing.fullScreenWindows where world.placements.entry(for: window.id) == nil && deferred.contains(window.id, processID: processID) {
                let frame = world.processes.attempt(processID) { () throws(AccessibilityFailure) in try window.frame() }
                batch.foundFullScreen.append((window: window, processID: processID, frame: frame))
            }
        }
        for id in world.placements.windows(of: processID) where !tileable.contains(id) {
            reconcileUntiledWindow(id, listing: listing, in: &world, onUntrackFocus: onUntrackFocus, into: &batch)
        }
        for window in listing.tileable {
            reconcileTileableWindow(window, processID: processID, in: &world, onUntrackFocus: onUntrackFocus, into: &batch)
        }
    }

    private static func reconcileForcedFloat(_ processID: pid_t, in world: inout TilingWorld, onUntrackFocus: (WindowID) -> Void, into batch: inout ReconcileBatch) {
        if let deferred = world.deferredSession {
            for (id, pid) in deferred.pendingWindows where pid == processID {
                batch.nonManagedPending.insert(id)
            }
        }
        for id in world.placements.windows(of: processID) {
            if probeAbsent(id, in: world) == .gone {
                dropDeparted(id, in: &world, onUntrackFocus: onUntrackFocus, into: &batch)
            } else if world.placements.placement(of: id) != .floating {
                batch.inputs += world.placements.float(id, display: world.configuration.display, processes: world.processes, onUntrackFocus: onUntrackFocus)
            }
        }
    }

    private static func reconcileUntiledWindow(_ id: WindowID, listing: Listing, in world: inout TilingWorld, onUntrackFocus: (WindowID) -> Void, into batch: inout ReconcileBatch) {
        let processID = world.placements.entry(for: id)?.processID
        if let liveWindow = listing.present[id] {
            syncTrackedWindow(liveWindow, in: &world)
            if listing.fullScreenWindows.contains(where: { $0.id == id }) {
                batch.inputs += world.placements.enterFullScreen(id, onUntrackFocus: onUntrackFocus)
            } else {
                let recordDeparture = listing.minimizedWindows.contains(id) && world.placements.isVisibleOnCurrentWorkspace(id, in: world.state)
                let floated = world.placements.float(id, display: world.configuration.display, processes: world.processes, onUntrackFocus: onUntrackFocus)
                batch.inputs += floated
                if recordDeparture, !floated.isEmpty, let processID {
                    batch.departedVisible[processID, default: []].insert(id)
                }
            }
            return
        }
        switch probeAbsent(id, in: world) {
        case .gone:
            dropDeparted(id, in: &world, onUntrackFocus: onUntrackFocus, into: &batch)
        case .fullScreen:
            batch.inputs += world.placements.enterFullScreen(id, onUntrackFocus: onUntrackFocus)
        case .alive, nil:
            break
        }
    }

    private static func dropDeparted(_ id: WindowID, in world: inout TilingWorld, onUntrackFocus: (WindowID) -> Void, into batch: inout ReconcileBatch) {
        let processID = world.placements.entry(for: id)?.processID
        let wasVisible = world.placements.isVisibleOnCurrentWorkspace(id, in: world.state)
        guard let input = world.placements.drop(id, processes: world.processes, onUntrackFocus: onUntrackFocus) else { return }
        batch.inputs.append(input)
        if wasVisible, let processID {
            batch.departedVisible[processID, default: []].insert(id)
        }
    }

    /// Probes a tracked window absent from `kAXWindowsAttribute` (or owned by a forced-float app)
    /// so closed retained windows drop cleanly while stalls, denials, and other-Space windows fail closed.
    private static func probeAbsent(_ id: WindowID, in world: TilingWorld) -> RetainedWindowState? {
        guard let known = world.placements.entry(for: id) else { return nil }
        guard WindowServer.ownerPID(of: id) == known.processID else { return .gone }
        guard let state = world.placements.attempt(on: id, via: world.processes, { window throws(AccessibilityFailure) in try window.probeRetained() }) else {
            return nil
        }
        if state != .gone {
            world.processes.watchWindow(known.window, processID: known.processID)
        }
        return state
    }

    private static func reconcileTileableWindow(_ window: AccessibleWindow, processID: pid_t, in world: inout TilingWorld, onUntrackFocus: (WindowID) -> Void, into batch: inout ReconcileBatch) {
        if let known = world.placements.entry(for: window.id) {
            if !known.window.hasSameElement(as: window), known.placement.isManagedInTree || known.processID != processID {
                // A fresh `AXUIElement` under a tracked ID means either PID reuse or a reopened
                // retained window; drop the stale record before re-discovering its current frame.
                if let input = world.placements.drop(window.id, processes: world.processes, onUntrackFocus: onUntrackFocus) {
                    batch.inputs.append(input)
                }
            } else {
                syncTrackedWindow(window, in: &world)
                guard !known.placement.isManagedInTree else { return }
                world.placements.prepareForRetile(window.id)
                if known.placement == .fullScreen, world.state.isFullScreen(window.id) {
                    batch.exitedFullScreen.insert(window.id)
                    batch.inputs.append(.event(.exitedFullScreen(window.id)))
                } else {
                    let targetDisplay = world.processes.attempt(processID) { () throws(AccessibilityFailure) in try window.frame() }
                        .flatMap { visibleDisplay(for: $0, on: world.configuration.display) }
                    batch.unfloated.append((id: window.id, processID: processID, display: targetDisplay))
                }
                return
            }
        }
        if let frame = world.processes.attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) {
            batch.found.append((window, processID, frame))
        }
    }

    private static func syncTrackedWindow(_ window: AccessibleWindow, in world: inout TilingWorld) {
        guard let known = world.placements.entry(for: window.id) else { return }
        world.placements.syncElement(window)
        world.processes.watchWindow(window, processID: known.processID)
    }

    static func sessionLiveWindow(for entry: DiscoveredWindow, in world: TilingWorld) -> SessionLiveWindow {
        SessionLiveWindow(
            id: entry.window.id,
            processID: entry.processID,
            bundleIdentifier: entry.bundleIdentifier,
            display: entry.frame.flatMap { visibleDisplay(for: $0, on: world.configuration.display) },
            ruleWorkspace: world.processes.appRule(for: entry.processID, rules: world.configuration.rules)?.workspaceCoord,
            isFullScreen: entry.isFullScreen
        )
    }

    static func trackDiscoveredWindow(_ entry: DiscoveredWindow, savedOriginal: Rect?, in world: inout TilingWorld) {
        let display = world.configuration.display
        let id = entry.window.id
        switch entry.kind {
        case let .fullScreen(frame):
            let fallback = frame.flatMap { $0.isUsable ? $0 : nil } ?? display.tilingArea
            let original = StrandedWindows.adopt(id, clampTo: display)?.original ?? savedOriginal ?? fallback
            world.placements.track(id, WindowPlacementStore.Tracked(window: entry.window, processID: entry.processID, original: original, knownSize: nil, placement: .fullScreen))
        case let .tileable(frame):
            let first = firstFrame(of: id, now: frame, savedOriginal: savedOriginal, display: display)
            world.placements.track(id, WindowPlacementStore.Tracked(window: entry.window, processID: entry.processID, original: first.original, knownSize: frame.size, placement: first.isInPlace ? .tiled(settled: nil) : .hidden))
        }
        world.processes.watchWindow(entry.window, processID: entry.processID)
    }

    /// Generates `.created` inputs for unfloated windows and newly appearing unmatched windows
    /// against `placementState` so merged deferred arrivals reuse normal rule placement.
    static func creationInput(for id: WindowID, processID: pid_t, display: DisplayID?, in placementState: WMState, world: TilingWorld) -> Input {
        guard let ruleWorkspace = world.processes.appRule(for: processID, rules: world.configuration.rules)?.workspaceCoord else {
            return .event(.created(id, workspace: nil, display: display))
        }
        let targetIdentity = world.processes.appIdentity(for: processID)
        let targetWorkspace = placementState.placementWorkspace(ruleWorkspace: ruleWorkspace) { candidateID in
            guard candidateID != id, let known = world.placements.entry(for: candidateID), known.placement != .floating else { return false }
            return world.processes.appIdentity(for: known.processID) == targetIdentity
        }
        return .event(.created(id, workspace: targetWorkspace, display: display))
    }

    /// Resolves the pre-tiling frame to restore at stop, preferring stranded/deferred rescue records
    /// over saved session frames, then live visible frames, and falling back to the primary tiling
    /// area origin when discovered already parked at a hiding corner with no saved original.
    private static func firstFrame(of id: WindowID, now frame: Rect, savedOriginal: Rect? = nil, display: Display) -> InitialFrame {
        if let recorded = StrandedWindows.adopt(id, clampTo: display) {
            return InitialFrame(original: recorded.original, isInPlace: !recorded.needsReveal, display: visibleDisplay(for: recorded.original, on: display))
        }
        let currentlyHidden = display.isHidden(frame, tolerance: AccessibleWindow.frameTolerance)
        if let savedOriginal, savedOriginal.isUsable {
            return InitialFrame(original: savedOriginal, isInPlace: !currentlyHidden, display: visibleDisplay(for: savedOriginal, on: display))
        }
        if !currentlyHidden {
            return InitialFrame(original: frame, isInPlace: true, display: visibleDisplay(for: frame, on: display))
        }
        let area = display.tilingArea
        return InitialFrame(original: Rect(x: area.x, y: area.y, width: frame.width, height: frame.height), isInPlace: false, display: nil)
    }
}
