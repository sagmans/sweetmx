// Characterization tests for `WMPlatform.FocusTracker` grace windows, bounce restoration, and recovery.

import Dispatch
import WMCore
@testable import WMPlatform
import XCTest

/// Characterization tests for `FocusTracker` locking in grace-window suppression, activation-bounce
/// restoration, pre-command visible sync, empty-workspace isolation, and close-fallback recovery
/// budgets across decomposition refactors.
final class FocusTrackerTests: XCTestCase {
    private enum Fixture {
        static let t0 = DispatchTime(uptimeNanoseconds: 10_000_000_000)
        static let appA: pid_t = 101
        static let appB: pid_t = 202
        static let appC: pid_t = 303
        static let winA1 = FocusTracker.WindowRef(window: WindowID(1), processID: appA)
        static let winA2 = FocusTracker.WindowRef(window: WindowID(2), processID: appA)
        static let winB1 = FocusTracker.WindowRef(window: WindowID(3), processID: appB)
        static let winC1 = FocusTracker.WindowRef(window: WindowID(4), processID: appC)
        static let soon: DispatchTimeInterval = .milliseconds(50)
        static let postBounce: DispatchTimeInterval = .milliseconds(150)
        static let postGrace: DispatchTimeInterval = .milliseconds(400)
    }

    func testNoteRaisedSuppressesOutgoingAndCompletesOnExplicitArrival() {
        var tracker = FocusTracker()
        let t0 = Fixture.t0

        tracker.noteRaised(target: Fixture.winB1, outgoing: Fixture.winA1, now: t0)
        XCTAssertEqual(tracker.arrivalDeadline(now: t0), t0 + FocusTracker.gracePeriod)
        XCTAssertTrue(tracker.isProcessSuppressed(Fixture.appA, now: t0 + Fixture.soon))
        XCTAssertFalse(tracker.isProcessSuppressed(Fixture.appB, now: t0 + Fixture.soon))

        // Outgoing window stays ignored during grace and updates `lastObserved` because it is hidden.
        XCTAssertEqual(
            tracker.decide(Fixture.winA1, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.soon),
            .ignore
        )
        XCTAssertEqual(tracker.lastObserved?.window, Fixture.winA1.window)

        // Explicit arrival on target acknowledges the raise and clears outgoing suppression.
        XCTAssertEqual(
            tracker.decide(Fixture.winB1, isHidden: false, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appB), now: t0 + Fixture.soon),
            .ignore
        )
        XCTAssertNil(tracker.arrivalDeadline(now: t0 + Fixture.soon))
        XCTAssertFalse(tracker.isProcessSuppressed(Fixture.appA, now: t0 + Fixture.soon))
        XCTAssertEqual(tracker.lastObserved?.window, Fixture.winB1.window)

        // After arrival cleared suppression, explicit activation of the earlier app follows.
        XCTAssertEqual(
            tracker.decide(Fixture.winA1, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.postBounce),
            .follow
        )
    }

    func testMultiHopRaiseEmptyWorkspaceOutgoingAndPassivePeekReturn() {
        var tracker = FocusTracker()
        let t0 = Fixture.t0

        // Multi-hop raise suppresses both the superseded in-flight raise and the new outgoing window.
        tracker.noteRaised(target: Fixture.winB1, outgoing: Fixture.winA1, now: t0)
        tracker.noteRaised(target: Fixture.winC1, outgoing: Fixture.winB1, now: t0 + .milliseconds(20))
        XCTAssertTrue(tracker.isProcessSuppressed(Fixture.appA, now: t0 + Fixture.soon))
        XCTAssertTrue(tracker.isProcessSuppressed(Fixture.appB, now: t0 + Fixture.soon))

        // Same-app fast cycle clears target's process suppression while keeping outgoing window suppressed.
        tracker.noteRaised(target: Fixture.winA2, outgoing: Fixture.winA1, now: t0 + .milliseconds(30))
        XCTAssertFalse(tracker.isProcessSuppressed(Fixture.appA, now: t0 + Fixture.soon))

        // Raising out of an empty workspace (`outgoing == nil`) still suppresses `lastObserved`.
        var fromEmpty = FocusTracker()
        fromEmpty.noteEmptyWorkspace(outgoing: Fixture.winA1, now: t0)
        fromEmpty.noteRaised(target: Fixture.winB1, outgoing: nil, now: t0 + Fixture.postGrace)
        XCTAssertTrue(fromEmpty.isProcessSuppressed(Fixture.appA, now: t0 + Fixture.postGrace + Fixture.soon))

        // Passive peek-and-return where `target == lastObserved` keeps outgoing suppression armed.
        var peek = FocusTracker()
        _ = peek.decide(Fixture.winA1, isHidden: false, currentFocus: nil, trigger: .explicit(Fixture.appA), now: t0)
        peek.noteRaised(target: Fixture.winA1, outgoing: Fixture.winB1, now: t0 + .milliseconds(10))
        XCTAssertEqual(
            peek.decide(Fixture.winA1, isHidden: false, currentFocus: Fixture.winA1.window, trigger: .passive, now: t0 + Fixture.soon),
            .ignore
        )
        XCTAssertNotNil(peek.arrivalDeadline(now: t0 + Fixture.soon))
        XCTAssertTrue(peek.isProcessSuppressed(Fixture.appB, now: t0 + Fixture.soon))
        XCTAssertNil(peek.arrivalDeadline(now: t0 + Fixture.postGrace))
        XCTAssertFalse(peek.isProcessSuppressed(Fixture.appB, now: t0 + Fixture.postGrace))
    }

    func testPostGraceNonArrivalRaiseAndOneShotActivationBounce() {
        var tracker = FocusTracker()
        let t0 = Fixture.t0

        tracker.noteRaised(target: Fixture.winA1, outgoing: Fixture.winB1, awaitingArrival: false, now: t0)
        XCTAssertNil(tracker.arrivalDeadline(now: t0))
        XCTAssertEqual(tracker.lastObserved?.window, Fixture.winA1.window)
        XCTAssertTrue(tracker.isProcessSuppressed(Fixture.appB, now: t0 + Fixture.soon))

        // Same-app sibling bouncing within `activationBouncePeriod` requests one-shot `.restore`.
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: false, currentFocus: Fixture.winA1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.soon),
            .restore(Fixture.winA1.window)
        )

        // Recording bounce restoration arms arrival suppression with no second bounce guard.
        tracker.noteBounceRestored(Fixture.winA1, now: t0 + Fixture.soon)
        XCTAssertNotNil(tracker.arrivalDeadline(now: t0 + Fixture.soon))
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: false, currentFocus: Fixture.winA1.window, trigger: .explicit(Fixture.appA), now: t0 + .milliseconds(80)),
            .ignore
        )
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: false, currentFocus: Fixture.winA1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.postGrace + Fixture.soon),
            .follow
        )

        // During a mouse drag (`canRestore: false`), bounce guard disarms instead of restoring.
        var dragging = FocusTracker()
        dragging.noteRaised(target: Fixture.winA1, outgoing: nil, awaitingArrival: false, now: t0)
        XCTAssertEqual(
            dragging.decide(Fixture.winA2, isHidden: false, currentFocus: Fixture.winA1.window, trigger: .explicit(Fixture.appA), canRestore: false, now: t0 + Fixture.soon),
            .follow
        )

        // After `activationBouncePeriod` elapses, sibling focus follows directly without `.restore`.
        var expired = FocusTracker()
        expired.noteRaised(target: Fixture.winA1, outgoing: nil, awaitingArrival: false, now: t0)
        XCTAssertEqual(
            expired.decide(Fixture.winA2, isHidden: false, currentFocus: Fixture.winA1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.postBounce),
            .follow
        )
    }

    func testEmptyWorkspaceUnmanagedFocusAndVisibleSiblingClicks() {
        var tracker = FocusTracker()
        let t0 = Fixture.t0

        tracker.noteEmptyWorkspace(outgoing: Fixture.winA1, now: t0)
        XCTAssertEqual(tracker.lastObserved?.window, Fixture.winA1.window)
        XCTAssertTrue(tracker.isProcessSuppressed(Fixture.appA, now: t0 + Fixture.soon))

        // Passive hidden report never jumps workspaces even after grace.
        XCTAssertEqual(
            tracker.decide(Fixture.winA1, isHidden: true, currentFocus: nil, trigger: .passive, now: t0 + Fixture.postGrace),
            .ignore
        )

        // Unmanaged focus preserves `lastObserved` on empty workspaces and preserves other-PID isolation.
        tracker.noteVisibleWindowDeparted(processID: Fixture.appA, now: t0 + Fixture.postGrace)
        tracker.noteVisibleWindowDeparted(processID: Fixture.appB, now: t0 + Fixture.postGrace)
        tracker.noteUnmanagedFocus(currentFocus: nil, activeProcessID: Fixture.appA)
        XCTAssertEqual(tracker.lastObserved?.window, Fixture.winA1.window)
        XCTAssertTrue(tracker.consumeCloseRecovery(for: Fixture.appA, now: t0 + Fixture.postGrace))
        XCTAssertFalse(tracker.consumeCloseRecovery(for: Fixture.appB, now: t0 + Fixture.postGrace))

        // Unmanaged focus on an occupied workspace clears `lastObserved` while preserving in-flight raises.
        tracker.noteRaised(target: Fixture.winB1, outgoing: Fixture.winA1, now: t0 + Fixture.postGrace)
        tracker.noteUnmanagedFocus(currentFocus: Fixture.winB1.window, activeProcessID: Fixture.appC)
        XCTAssertNil(tracker.lastObserved)
        XCTAssertNotNil(tracker.arrivalDeadline(now: t0 + Fixture.postGrace + Fixture.soon))

        // Empty display still honors window suppression; occupied display without in-flight arrival does not.
        var sibling = FocusTracker()
        sibling.noteEmptyWorkspace(outgoing: Fixture.winA1, now: t0)
        XCTAssertEqual(
            sibling.decide(Fixture.winA1, isHidden: false, currentFocus: nil, trigger: .explicit(Fixture.appA), now: t0 + Fixture.soon),
            .ignore
        )
        XCTAssertEqual(
            sibling.decide(Fixture.winA1, isHidden: false, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.soon),
            .follow
        )
    }

    func testSyncVisibleFocusHandlesArrivalSuppressionDriftAndEmptyDisplay() {
        var tracker = FocusTracker()
        let t0 = Fixture.t0

        // In-flight raise suppresses visible sibling without poisoning `lastObserved`.
        tracker.noteRaised(target: Fixture.winA1, outgoing: Fixture.winB1, now: t0)
        XCTAssertFalse(tracker.syncVisibleFocus(Fixture.winA2, currentFocus: Fixture.winA1.window, now: t0 + Fixture.soon))
        XCTAssertNil(tracker.lastObserved)

        // Syncing onto target completes arrival and clears outgoing suppression.
        XCTAssertFalse(tracker.syncVisibleFocus(Fixture.winA1, currentFocus: Fixture.winA1.window, now: t0 + Fixture.soon))
        XCTAssertNil(tracker.arrivalDeadline(now: t0 + Fixture.soon))
        XCTAssertFalse(tracker.isProcessSuppressed(Fixture.appB, now: t0 + Fixture.soon))
        XCTAssertEqual(tracker.lastObserved?.window, Fixture.winA1.window)

        // Passive drift heals on an occupied workspace even when `ref == lastObserved`.
        XCTAssertTrue(tracker.syncVisibleFocus(Fixture.winA1, currentFocus: Fixture.winB1.window, now: t0 + Fixture.postBounce))

        // Empty focused display keeps unchanged `lastObserved` ignored but adopts a new window.
        XCTAssertFalse(tracker.syncVisibleFocus(Fixture.winA1, currentFocus: nil, now: t0 + Fixture.postBounce))
        XCTAssertTrue(tracker.syncVisibleFocus(Fixture.winB1, currentFocus: nil, now: t0 + Fixture.postBounce))
    }

    func testCloseFallbackBudgetExpiryExtensionAndExplicitClear() {
        var tracker = FocusTracker()
        let t0 = Fixture.t0

        tracker.noteVisibleWindowDeparted(processID: Fixture.appA, now: t0)
        // Explicit hidden sibling report requests recovery without consuming the one-shot budget.
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.soon),
            .recoverCloseFallback
        )
        // Passive report or drag (`canRestore: false`) never triggers recovery.
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .passive, now: t0 + Fixture.soon),
            .ignore
        )
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), canRestore: false, now: t0 + Fixture.soon),
            .ignore
        )

        // Budget consumes once; exhausted entry still suppresses hidden echoes until deadline expires.
        XCTAssertTrue(tracker.consumeCloseRecovery(for: Fixture.appA, now: t0 + Fixture.soon))
        XCTAssertFalse(tracker.consumeCloseRecovery(for: Fixture.appA, now: t0 + Fixture.soon))
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.postBounce),
            .ignore
        )
        // A second departure extends the deadline and re-arms one-shot recovery.
        tracker.noteVisibleWindowDeparted(processID: Fixture.appA, now: t0 + Fixture.postBounce)
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.postGrace),
            .recoverCloseFallback
        )
        // Expiry restores normal explicit follow.
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.postBounce + Fixture.postGrace),
            .follow
        )

        // Explicit clear removes close-fallback suppression immediately.
        let tClear = t0 + Fixture.postBounce + Fixture.postGrace
        tracker.noteVisibleWindowDeparted(processID: Fixture.appA, now: tClear)
        tracker.clearCloseFallback(for: Fixture.appA)
        XCTAssertFalse(tracker.consumeCloseRecovery(for: Fixture.appA, now: tClear))
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: tClear + Fixture.soon),
            .follow
        )
    }

    func testCloseRecoveryRaisedSameProcessAndCrossProcess() {
        let t0 = Fixture.t0

        // Same-process recovery preserves unexpired close-fallback suppression with `canRecover == false`.
        var sameProcess = FocusTracker()
        sameProcess.noteVisibleWindowDeparted(processID: Fixture.appA, now: t0)
        XCTAssertTrue(sameProcess.consumeCloseRecovery(for: Fixture.appA, now: t0 + .milliseconds(10)))
        sameProcess.noteCloseRecoveryRaised(target: Fixture.winA1, outgoing: Fixture.winA2, departedProcessID: Fixture.appA, now: t0 + .milliseconds(10))
        _ = sameProcess.decide(Fixture.winA1, isHidden: false, currentFocus: Fixture.winA1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.soon)
        XCTAssertFalse(sameProcess.consumeCloseRecovery(for: Fixture.appA, now: t0 + Fixture.postBounce))
        XCTAssertEqual(
            sameProcess.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winA1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.postBounce),
            .ignore
        )

        // Cross-process recovery suppresses departedProcessID for gracePeriod even with nil outgoing.
        var crossProcess = FocusTracker()
        crossProcess.noteVisibleWindowDeparted(processID: Fixture.appA, now: t0)
        crossProcess.noteCloseRecoveryRaised(target: Fixture.winB1, outgoing: nil, departedProcessID: Fixture.appA, now: t0 + .milliseconds(10))
        XCTAssertTrue(crossProcess.isProcessSuppressed(Fixture.appA, now: t0 + Fixture.soon))
        XCTAssertFalse(crossProcess.consumeCloseRecovery(for: Fixture.appA, now: t0 + Fixture.soon))
    }

    func testCloseRecoveryBlockedDuringInFlightRaiseAndClearedByForget() {
        var tracker = FocusTracker()
        let t0 = Fixture.t0

        tracker.noteRaised(target: Fixture.winB1, outgoing: Fixture.winC1, now: t0)
        tracker.noteVisibleWindowDeparted(processID: Fixture.appA, now: t0 + .milliseconds(10))
        XCTAssertFalse(tracker.consumeCloseRecovery(for: Fixture.appA, now: t0 + Fixture.soon))
        XCTAssertEqual(
            tracker.decide(Fixture.winA2, isHidden: true, currentFocus: Fixture.winB1.window, trigger: .explicit(Fixture.appA), now: t0 + Fixture.soon),
            .ignore
        )

        // Forgetting a window removes window suppression, pending raise, and `lastObserved`.
        tracker.forget(Fixture.winC1.window)
        XCTAssertEqual(
            tracker.decide(Fixture.winC1, isHidden: false, currentFocus: nil, trigger: .explicit(Fixture.appC), now: t0 + Fixture.soon),
            .follow
        )
        XCTAssertEqual(tracker.lastObserved?.window, Fixture.winC1.window)
        tracker.forget(Fixture.winC1.window)
        XCTAssertNil(tracker.lastObserved)
        tracker.noteRaised(target: Fixture.winB1, outgoing: nil, now: t0 + Fixture.soon)
        tracker.forget(Fixture.winB1.window)
        XCTAssertNil(tracker.arrivalDeadline(now: t0 + Fixture.soon))

        // Forgetting a process clears process suppression, close fallback, pending raise, and `lastObserved`.
        tracker.noteRaised(target: Fixture.winA1, outgoing: Fixture.winB1, now: t0 + Fixture.postBounce)
        tracker.noteVisibleWindowDeparted(processID: Fixture.appB, now: t0 + Fixture.postBounce)
        tracker.forget(processID: Fixture.appB)
        XCTAssertFalse(tracker.isProcessSuppressed(Fixture.appB, now: t0 + Fixture.postBounce + .milliseconds(10)))
        XCTAssertFalse(tracker.consumeCloseRecovery(for: Fixture.appB, now: t0 + Fixture.postBounce + .milliseconds(10)))
        tracker.forget(processID: Fixture.appA)
        XCTAssertNil(tracker.arrivalDeadline(now: t0 + Fixture.postBounce + .milliseconds(10)))
    }
}
