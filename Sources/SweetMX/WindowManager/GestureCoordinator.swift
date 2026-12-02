// Coordinates trackpad gesture monitoring, action dispatch, and macOS gesture conflict guidance.
//
// Mirrors `KeyRegistry` beside `WindowManagerController` so touch device lifecycle, first-enable
// notice persistence, and mutually exclusive gesture menu state stay cohesive and out of the main
// tiling controller.

import Foundation
import WMCore
import WMPlatform

/// Mutually exclusive trackpad gesture status surfaced in the SweetMX menu.
enum GestureNotice: Equatable {
    case none
    case conflicts([SystemGestureConflict])
    case unavailable(String)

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
    private var sessionGeneration: UInt64 = 0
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

        if let reason = touchMonitor.status.unavailableReason {
            pendingFirstEnableGuidance = false
            guidancePanel.close()
            notice = .unavailable(reason)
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

        let immediate = touchMonitor.start()
        if let reason = immediate.unavailableReason {
            // Bump generation so the async `onStatusChange` queued inside `start()` does not run twice.
            sessionGeneration &+= 1
            pendingFirstEnableGuidance = false
            guidancePanel.close()
            notice = .unavailable(reason)
        }
    }

    /// Stops trackpad gesture monitoring and clears all gesture UI state.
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
        let detected = SystemGestureConflict.detect(
            preferences: SystemTrackpadPreferences.current(),
            bindings: activeBindings
        )
        notice = detected.isEmpty ? .none : .conflicts(detected)
    }

    func pauseForSleep() {
        touchMonitor.pauseForSleep()
    }

    func resumeAfterWake() {
        touchMonitor.resumeAfterWake()
    }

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
        case let .unavailable(reason):
            pendingFirstEnableGuidance = false
            guidancePanel.close()
            notice = .unavailable(reason)
        case .noDevices, .stopped:
            pendingFirstEnableGuidance = false
            notice = .none
        }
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
