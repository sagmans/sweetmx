// Coordinates trackpad gesture monitoring, action dispatch, and macOS gesture conflict guidance.
//
// Mirrors `KeyRegistry` beside `WindowManagerController` so touch device lifecycle, first-enable
// notice persistence, and mutually exclusive gesture menu state stay cohesive and out of the main
// tiling controller.

import Foundation
import WMCore
import WMPlatform

/// Mutually exclusive trackpad gesture status surfaced in the SweetMX menu so conflict guidance is
/// never shown when the multitouch framework itself is unavailable.
enum GestureNotice: Equatable {
    /// Gestures are inactive, hardware is absent, or no conflicting system gestures are enabled.
    case none
    /// One or more macOS 4-finger settings overlap active SweetMX gesture bindings.
    case conflicts([SystemGestureConflict])
    /// The private multitouch framework could not be loaded for this session.
    case unavailable

    var conflicts: [SystemGestureConflict] {
        if case let .conflicts(items) = self {
            return items
        }
        return []
    }
}

/// Owns `TouchMonitor`, active gesture bindings, conflict inspection, and the one-time guidance panel.
final class GestureCoordinator {
    /// Recorded once the first-enable conflicting-system-gesture guidance panel has been shown so
    /// subsequent restarts or toggles never nag.
    static let guidanceShownKey = "WindowManager.gestureGuidanceShown"

    /// Called on the main actor when a recognized trackpad gesture maps to a bound action.
    var onAction: ((TrackpadGesture, BindingAction, UInt64) -> Void)?
    /// Called whenever `notice` changes so the status menu stays synchronized.
    var onNoticeChange: ((GestureNotice) -> Void)?

    private(set) var notice: GestureNotice = .none {
        didSet {
            guard notice != oldValue else { return }
            onNoticeChange?(notice)
        }
    }

    var activeBindingsCount: Int {
        activeBindings.gestureEntries.count
    }

    var touchStatus: TouchMonitor.Status {
        touchMonitor.status
    }

    private let preferences: UserDefaults
    private let touchMonitor: TouchMonitor
    private let guidancePanel = GestureGuidancePanel()
    private var activeBindings: BindingTable = .empty
    /// Incremented on stop or unavailability so queued callbacks from an earlier session are ignored.
    private var sessionGeneration: UInt64 = 0
    /// Defers first-enable conflict guidance until the monitor confirms `.active`, avoiding prompts
    /// when no trackpad is attached or multitouch loading fails.
    private var pendingFirstEnableGuidance = false

    init(preferences: UserDefaults, logSubsystem: String) {
        self.preferences = preferences
        touchMonitor = TouchMonitor(logSubsystem: logSubsystem)
    }

    /// Applies `table`'s gesture bindings, starting or stopping `TouchMonitor` as needed and
    /// queuing one-time conflict guidance when `interactiveEnable` is true.
    func apply(_ table: BindingTable, interactiveEnable: Bool) {
        guard !table.gestureEntries.isEmpty else {
            stop()
            return
        }
        activeBindings = table

        // Avoid retrying a framework load that already failed permanently for this session.
        if touchMonitor.status.unavailableReason != nil {
            markUnavailable()
            return
        }
        if interactiveEnable, !preferences.bool(forKey: Self.guidanceShownKey) {
            pendingFirstEnableGuidance = true
        }
        if touchMonitor.status.isActive {
            refreshConflicts()
            presentGuidanceIfPending()
            return
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration
        // Hop via DispatchQueue.main so gesture and status callbacks preserve strict FIFO order.
        touchMonitor.onGesture = { [weak self] gesture, recognizedAtNs in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.dispatch(gesture, recognizedAtNs: recognizedAtNs, generation: generation)
                }
            }
        }
        touchMonitor.onStatusChange = { [weak self] newStatus in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleStatusChange(newStatus, generation: generation)
                }
            }
        }

        // Every outcome (`.active`, `.noDevices`, `.unavailable`) flows through `onStatusChange`.
        _ = touchMonitor.start()
    }

    /// Stops trackpad gesture monitoring and clears all gesture UI state. Pass `forExit: true` during
    /// app termination so teardown skips non-essential cleanup that would slow quitting.
    func stop(forExit: Bool = false) {
        sessionGeneration &+= 1
        activeBindings = .empty
        pendingFirstEnableGuidance = false
        touchMonitor.onGesture = nil
        touchMonitor.onStatusChange = nil
        if forExit {
            touchMonitor.stopForExit()
        } else {
            touchMonitor.stop()
        }
        guidancePanel.close()
        notice = .none
    }

    /// Re-inspects macOS trackpad preferences (read-only) so disabled system gestures clear the
    /// menu item as soon as the user opens the menu.
    func refreshConflicts() {
        guard touchMonitor.status.isActive, !activeBindings.gestureEntries.isEmpty else {
            if case .conflicts = notice {
                notice = .none
            }
            return
        }
        let detected = SystemGestureConflict.detect(for: activeBindings)
        notice = detected.isEmpty ? .none : .conflicts(detected)
    }

    /// Suspends touch capture across system sleep so waking starts from a clean device handle.
    func pauseForSleep() {
        touchMonitor.pauseForSleep()
    }

    /// Re-attaches touch capture after system wake when gesture monitoring is enabled.
    func resumeAfterWake() {
        touchMonitor.resumeAfterWake()
    }

    /// Clears partial finger state on screen lock, unlock, or session changes so stale swipes never fire.
    func resetRecognizer() {
        touchMonitor.resetRecognizer()
    }

    private func dispatch(_ gesture: TrackpadGesture, recognizedAtNs: UInt64, generation: UInt64) {
        guard generation == sessionGeneration, let action = activeBindings.action(for: gesture) else { return }
        onAction?(gesture, action, recognizedAtNs)
    }

    private func handleStatusChange(_ newStatus: TouchMonitor.Status, generation: UInt64) {
        guard generation == sessionGeneration else { return }
        switch newStatus {
        case .active:
            refreshConflicts()
            presentGuidanceIfPending()
        case .unavailable:
            markUnavailable()
        case .noDevices, .stopped:
            pendingFirstEnableGuidance = false
            guidancePanel.close()
            notice = .none
        }
    }

    /// Latches permanent unavailability for the session and invalidates queued callbacks from earlier runs.
    private func markUnavailable() {
        sessionGeneration &+= 1
        pendingFirstEnableGuidance = false
        touchMonitor.onGesture = nil
        touchMonitor.onStatusChange = nil
        guidancePanel.close()
        notice = .unavailable
    }

    private func presentGuidanceIfPending() {
        guard pendingFirstEnableGuidance else { return }
        pendingFirstEnableGuidance = false
        let conflicts = notice.conflicts
        guard !conflicts.isEmpty, !preferences.bool(forKey: Self.guidanceShownKey) else { return }
        preferences.set(true, forKey: Self.guidanceShownKey)
        guidancePanel.show(conflicts: conflicts)
    }
}
