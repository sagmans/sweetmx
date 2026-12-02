// Window discovery, per-app rule placement, native full-screen tracking, and drag/resize settling
// for `TilingRun`. Uses `AccessibleWindow.classify()` so `AXFullScreen` is queried once per window.

import Foundation
import WMCore

extension TilingRun {
    /// The windows of one app, sorted in a single Accessibility attribute pass by what tiling does
    /// with them.
    private struct Listing {
        /// Every window the app lists on this desktop.
        let present: Set<WindowID>
        let tileable: [AccessibleWindow]
        /// Listed windows currently in macOS native full screen (`AXFullScreen == true`).
        let fullScreen: Set<WindowID>

        init(of application: AccessibleApplication) throws(AccessibilityFailure) {
            let listed = try application.windows()
            present = Set(listed.map(\.id))
            guard try !application.isHidden() else {
                tileable = []
                fullScreen = []
                return
            }
            var tileable: [AccessibleWindow] = []
            var fullScreen: Set<WindowID> = []
            for window in listed {
                do {
                    switch try window.classify() {
                    case .tileable:
                        tileable.append(window)
                    case .fullScreen:
                        fullScreen.insert(window.id)
                    case .floating:
                        break
                    }
                } catch .stalled {
                    throw .stalled
                } catch {
                    // A window that closed while it was read, or one that reports nothing usable.
                    continue
                }
            }
            self.tileable = tileable
            self.fullScreen = fullScreen
        }
    }

    /// Compares what the run holds with the windows the apps have now, and tells the model the
    /// difference. A window leaves only when it is known why: closed, native full screen, floating
    /// by per-app rule, or no longer a window to tile.
    func reconcile(
        _ processes: [pid_t],
        trigger: FocusTracker.Trigger = .passive,
        initialDiscovery: Bool = false
    ) {
        guard phase.isActive else { return }
        var inputs: [Input] = []
        var found: [(window: AccessibleWindow, processID: pid_t, frame: Rect)] = []
        for processID in processes {
            reconcileProcess(processID, inputs: &inputs, found: &found)
        }
        // Left to right, then top to bottom: tiling keeps the order the windows already had.
        for (window, processID, frame) in found.sorted(by: { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) }) {
            let first = firstFrame(of: window.id, now: frame)
            // A window that may be at the corner stays on record as hidden until a move brings it in.
            tracked[window.id] = Tracked(window: window, processID: processID, original: first.frame,
                                         knownSize: frame.size,
                                         placement: first.isInPlace ? .tiled(settled: nil) : .hidden)
            _ = attempt(processID) { () throws(AccessibilityFailure) in try applications[processID]?.observer?.watch(window) }
            inputs.append(creationInput(for: window.id, processID: processID, frame: first.isInPlace ? frame : nil, initialDiscovery: initialDiscovery))
        }
        step(inputs, raise: false)
        followSystemFocus(trigger: trigger)
    }

    private func reconcileProcess(
        _ processID: pid_t,
        inputs: inout [Input],
        found: inout [(window: AccessibleWindow, processID: pid_t, frame: Rect)]
    ) {
        guard let watched = applications[processID], let listing = attempt(processID, { () throws(AccessibilityFailure) in
            try Listing(of: watched.application)
        }) else { return }

        if appRule(for: processID) == .float {
            reconcileForcedFloat(processID, listing: listing, inputs: &inputs)
            return
        }
        let tileable = Set(listing.tileable.map(\.id))
        for id in windows(of: processID) where !tileable.contains(id) {
            inputs += reconcileUntiledWindow(id, listing: listing)
        }
        for window in listing.tileable {
            reconcileTileableWindow(window, processID: processID, inputs: &inputs, found: &found)
        }
    }

    private func reconcileForcedFloat(_ processID: pid_t, listing: Listing, inputs: inout [Input]) {
        for id in windows(of: processID) {
            if !listing.present.contains(id), !WindowServer.holds(id) {
                if let input = drop(id) {
                    inputs.append(input)
                }
            } else if tracked[id]?.placement != .floating {
                inputs += float(id)
            }
        }
    }

    private func reconcileUntiledWindow(_ id: WindowID, listing: Listing) -> [Input] {
        if listing.fullScreen.contains(id) {
            return enterFullScreen(id)
        }
        if listing.present.contains(id) {
            return float(id)
        }
        if !WindowServer.holds(id) {
            return drop(id).map { [$0] } ?? []
        }
        // A window moved to a dedicated macOS native full-screen Space disappears from the
        // desktop Space's kAXWindowsAttribute while staying alive in WindowServer; probe its
        // retained AXUIElement directly so remaining siblings reclaim its screen space.
        if let known = tracked[id], known.placement.isManagedInTree,
           attempt(on: id, { window throws(AccessibilityFailure) in try window.isFullScreen() }) == true
        {
            return enterFullScreen(id)
        }
        return []
    }

    private func reconcileTileableWindow(
        _ window: AccessibleWindow,
        processID: pid_t,
        inputs: inout [Input],
        found: inout [(window: AccessibleWindow, processID: pid_t, frame: Rect)]
    ) {
        if let known = tracked[window.id] {
            if known.placement == .fullScreen {
                tracked[window.id]?.knownSize = nil
                tracked[window.id]?.placement = .tiled(settled: nil)
                if state.isFullScreen(window.id) {
                    inputs.append(.event(.exitedFullScreen(window.id)))
                } else {
                    inputs.append(creationInput(for: window.id, processID: processID, frame: nil, initialDiscovery: false))
                }
            } else if known.placement == .floating {
                tracked[window.id]?.knownSize = nil
                tracked[window.id]?.placement = .tiled(settled: nil)
                inputs.append(creationInput(for: window.id, processID: processID, frame: nil, initialDiscovery: false))
            }
        } else if let frame = attempt(processID, { () throws(AccessibilityFailure) in try window.frame() }) {
            found.append((window, processID, frame))
        }
    }

    private func creationInput(
        for id: WindowID,
        processID: pid_t,
        frame: Rect?,
        initialDiscovery: Bool
    ) -> Input {
        if case let .workspace(_, coord) = appRule(for: processID) {
            return .event(.createdInWorkspace(id, coord))
        }
        if initialDiscovery,
           configuration.display.monitors.count > 1,
           let frame,
           let coord = state.workspaceCoord(for: configuration.display.displayID(containing: frame))
        {
            return .event(.createdInWorkspace(id, coord))
        }
        return .event(.created(id))
    }

    /// The frame to give a new window back at the end. It is the frame the window has now,
    /// with two exceptions: a window an earlier stop or crash rescue could not restore keeps the
    /// frame on record, and any other window found parked at the hiding corner gets a place on the
    /// screen. `isInPlace` is false when the window may still sit at the hiding corner.
    private func firstFrame(of id: WindowID, now frame: Rect) -> (frame: Rect, isInPlace: Bool) {
        if let recorded = StrandedWindows.adopt(id) {
            return (recorded.original, !recorded.needsReveal)
        }
        guard configuration.display.hidingCorner.holds(frame, tolerance: AccessibleWindow.frameTolerance) else { return (frame, true) }
        let area = configuration.display.tilingArea
        return (Rect(x: area.x, y: area.y, width: frame.width, height: frame.height), false)
    }

    /// Removes a managed window from the tiling tree while macOS holds it in native full screen,
    /// keeping its `FullScreenSlot` in `WMState` so exiting full screen returns it to the exact
    /// slot. Floating windows stay floating so they can never be orphaned without a slot.
    private func enterFullScreen(_ id: WindowID) -> [Input] {
        guard let known = tracked[id], known.placement.isManagedInTree else { return [] }
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .fullScreen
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
            guard run.phase.isActive, run.pendingSettle.contains(processID) else { return }
            guard !WindowServer.isDragging else {
                run.settleLater(processID)
                return
            }
            run.pendingSettle.remove(processID)
            run.settle(processID)
        }
    }

    /// Puts back every tiled window of an app that moved away from its settled frame, routing any
    /// native full-screen or floating classification change through `reconcile` so transitions live
    /// in one place without extra `AXFullScreen` IPC on stationary windows.
    private func settle(_ processID: pid_t) {
        guard phase.isActive else { return }
        var moved: [(id: WindowID, previousSettled: Rect?)] = []
        var needsReconcile = false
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
                    moved.append((id: id, previousSettled: settled))
                }
            case .hidden, .floating:
                continue
            }
        }
        if needsReconcile {
            reconcile([processID])
        }
        // Only re-place windows that `reconcile` did not already move to a new settled frame.
        let remainingMoved = moved.compactMap { entry -> WindowID? in
            guard tracked[entry.id]?.placement == .tiled(settled: entry.previousSettled) else { return nil }
            return entry.id
        }
        replace(remainingMoved)
    }
}
