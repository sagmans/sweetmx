// Tests for `WMPlatform` touch framework fail-closed loading, gesture isolation, and conflict detection.

import Foundation
@testable import SweetMX
import Synchronization
import WMCore
@testable import WMPlatform
import XCTest

/// Verifies fail-closed private-framework loading, single-warning behavior, key-binding isolation,
/// multi-device recognizer isolation, synthetic touch streaming, sleep gating, and read-only macOS
/// trackpad gesture conflict detection.
@MainActor
final class TouchGestureTests: XCTestCase {
    private enum Fixture {
        static let subsystem = "com.sagmans.sweetmx.tests.touch"
        static let renamedSuffix = "_RENAMED_TEST"
        static let touchingState = GestureRecognizer.Threshold.touchingStates.lowerBound
        static let frameInterval = 0.008
        static let frameSteps = 15
        static let swipeTravel: Float = 0.24
        static let pinchExpand: Float = 0.55
        static let restingFour: [(Float, Float)] = [(0.30, 0.50), (0.43, 0.60), (0.56, 0.60), (0.70, 0.50)]
        static let restingFive: [(Float, Float)] = [(0.24, 0.36), (0.36, 0.56), (0.48, 0.62), (0.60, 0.58), (0.70, 0.50)]
        static let trackpadDeviceKey: UInt = 0x1001
        static let mouseDeviceKey: UInt = 0x2002
    }

    func testRenamedFrameworkSymbolDisablesGesturesLogsOneWarningAndKeepsKeysWorking() throws {
        let renamed = TouchFrameworkSpec.system.registerCallbackSymbol + Fixture.renamedSuffix
        let spec = TouchFrameworkSpec(registerCallbackSymbol: renamed)
        let monitor = TouchMonitor(spec: spec, logSubsystem: Fixture.subsystem)
        let warnings = Mutex<[String]>([])
        monitor.onWarning = { message in
            warnings.withLock { $0.append(message) }
        }

        let first = monitor.start()
        let second = monitor.start()

        guard case let .unavailable(reason) = first else {
            return XCTFail("Expected .unavailable for renamed symbol, got \(first)")
        }
        XCTAssertTrue(reason.contains(renamed), "Expected failure reason to name \(renamed), got: \(reason)")
        XCTAssertEqual(second, first)
        XCTAssertEqual(monitor.status, first)
        XCTAssertEqual(warnings.withLock { $0.count }, 1, "Must log exactly one warning across repeated starts")

        // Verify keyboard bindings remain completely functional alongside disabled gestures.
        let config = try WMConfig.parse("""
        [bindings]
        "ctrl+opt+cmd+shift+f20" = "zoom in"
        "swipe-left-4" = "grid right"
        """)
        let registry = KeyRegistry(logSubsystem: Fixture.subsystem)
        defer { registry.stop() }
        try registry.apply(config.bindings)
        XCTAssertEqual(registry.activeTable.keyEntries.count, 1)
        XCTAssertEqual(registry.activeTable.gestureEntries.count, 1)
        let chord = try KeyChord.parse("ctrl+opt+cmd+shift+f20")
        XCTAssertEqual(registry.activeTable.action(for: chord), .command(.zoomIn))
    }

    func testEveryRequiredPrivateSymbolFailsClosedWhenRenamed() {
        let specs: [(label: String, spec: TouchFrameworkSpec)] = [
            ("createList", TouchFrameworkSpec(createListSymbol: "MTDeviceCreateList\(Fixture.renamedSuffix)")),
            ("registerCallback", TouchFrameworkSpec(registerCallbackSymbol: "MTRegisterContactFrameCallback\(Fixture.renamedSuffix)")),
            ("unregisterCallback", TouchFrameworkSpec(unregisterCallbackSymbol: "MTUnregisterContactFrameCallback\(Fixture.renamedSuffix)")),
            ("startDevice", TouchFrameworkSpec(startDeviceSymbol: "MTDeviceStart\(Fixture.renamedSuffix)")),
            ("stopDevice", TouchFrameworkSpec(stopDeviceSymbol: "MTDeviceStop\(Fixture.renamedSuffix)")),
            ("missingFramework", TouchFrameworkSpec(frameworkPath: "/System/Library/PrivateFrameworks/NoSuchTouchFramework.framework/Missing")),
        ]

        for entry in specs {
            let monitor = TouchMonitor(spec: entry.spec, logSubsystem: Fixture.subsystem)
            let warningCount = Mutex(0)
            monitor.onWarning = { _ in warningCount.withLock { $0 += 1 } }

            let status = monitor.start()
            XCTAssertNotNil(status.unavailableReason, "Case \(entry.label) must fail closed")
            XCTAssertFalse(status.isActive, "Case \(entry.label) must not report active")
            XCTAssertEqual(warningCount.withLock { $0 }, 1, "Case \(entry.label) must emit one warning")
            monitor.stop()
        }
    }

    func testSyntheticDeliveryRecognizesSwipeAndPinchAndStopsCleanly() {
        let monitor = TouchMonitor(spec: .system, logSubsystem: Fixture.subsystem)
        let received = Mutex<[TrackpadGesture]>([])
        monitor.onGesture = { gesture, _ in
            received.withLock { $0.append(gesture) }
        }
        monitor.enableSyntheticDelivery()

        for frame in Self.makeSwipeFrames(startTime: 0, dx: -Fixture.swipeTravel) {
            monitor.processFrame(frame)
        }
        for frame in Self.makePinchFrames(startTime: 0.3, scaleDelta: Fixture.pinchExpand) {
            monitor.processFrame(frame)
        }

        // Frames arriving while paused for sleep or after stop() must never dispatch.
        monitor.pauseForSleep()
        for frame in Self.makeSwipeFrames(startTime: 0.6, dx: Fixture.swipeTravel) {
            monitor.processFrame(frame)
        }
        monitor.stop()
        for frame in Self.makeSwipeFrames(startTime: 0.9, dx: Fixture.swipeTravel) {
            monitor.processFrame(frame)
        }

        XCTAssertEqual(received.withLock { $0 }, [.swipeLeft, .pinchOut])
    }

    func testMultiDeviceStreamsIsolateBaselinesAndSinglePlacementLatch() {
        let monitor = TouchMonitor(spec: .system, logSubsystem: Fixture.subsystem)
        let received = Mutex<[TrackpadGesture]>([])
        monitor.onGesture = { gesture, _ in
            received.withLock { $0.append(gesture) }
        }
        monitor.enableSyntheticDelivery()

        // Interleave 1-finger Magic Mouse noise on a second device during a 4-finger swipe on the
        // trackpad, plus a lift on the mouse after the swipe fires while trackpad fingers stay down.
        let mouseTouch = TouchFinger(id: 99, state: Fixture.touchingState, x: 0.5, y: 0.5)
        let swipeFrames = Self.makeSwipeFrames(startTime: 0, dx: -Fixture.swipeTravel, includeLift: false)
        for (index, frame) in swipeFrames.enumerated() {
            monitor.processFrame(frame, deviceKey: Fixture.trackpadDeviceKey)
            let mouseFrame = TouchFrame(t: frame.t, fingers: index.isMultiple(of: 3) ? [] : [mouseTouch])
            monitor.processFrame(mouseFrame, deviceKey: Fixture.mouseDeviceKey)
        }

        // Continue swiping the other way on the trackpad without lifting trackpad fingers, even
        // after empty frames on the mouse: trackpad latch must stay intact (only 1 gesture emitted).
        monitor.processFrame(TouchFrame(t: 0.4, fingers: []), deviceKey: Fixture.mouseDeviceKey)
        for frame in Self.makeSwipeFrames(startTime: 0.45, dx: Fixture.swipeTravel, includeLift: false) {
            monitor.processFrame(frame, deviceKey: Fixture.trackpadDeviceKey)
        }

        XCTAssertEqual(received.withLock { $0 }, [.swipeLeft])
    }

    func testSameCountFingerIDSwapReanchorsWithoutSpuriousGesture() {
        var recognizer = GestureRecognizer()
        let first = TouchFrame(t: 0, fingers: [
            TouchFinger(id: 1, state: Fixture.touchingState, x: 0.40, y: 0.50),
            TouchFinger(id: 2, state: Fixture.touchingState, x: 0.50, y: 0.58),
            TouchFinger(id: 3, state: Fixture.touchingState, x: 0.60, y: 0.58),
            TouchFinger(id: 4, state: Fixture.touchingState, x: 0.70, y: 0.50),
        ])
        // Finger 4 lifts and finger 5 lands far left in the exact same 8 ms sample (count stays 4).
        let swapped = TouchFrame(t: Fixture.frameInterval, fingers: [
            TouchFinger(id: 1, state: Fixture.touchingState, x: 0.40, y: 0.50),
            TouchFinger(id: 2, state: Fixture.touchingState, x: 0.50, y: 0.58),
            TouchFinger(id: 3, state: Fixture.touchingState, x: 0.60, y: 0.58),
            TouchFinger(id: 5, state: Fixture.touchingState, x: 0.05, y: 0.50),
        ])
        XCTAssertNil(recognizer.feed(first))
        XCTAssertNil(recognizer.feed(swapped), "Swapping a finger ID in one frame must re-anchor rather than fire")
    }

    func testGestureNameLookupRejectsNonASCIIWhitespace() throws {
        XCTAssertEqual(TrackpadGesture.named("  Swipe   Left 4  "), .swipeLeft)
        XCTAssertNil(TrackpadGesture.named("\tswipe-left-4\t"))
        XCTAssertNil(TrackpadGesture.named("\u{00A0}swipe-left-4"))
        XCTAssertNil(TrackpadGesture.named("swipe\tleft\t4"))
        XCTAssertNil(TrackpadGesture.named("swipe\nleft 4"))
        XCTAssertNil(TrackpadGesture.named("swipe\u{00A0}left\u{00A0}4"))

        // Config parsing must enforce the exact same non-ASCII whitespace rejection rather than
        // stripping leading/trailing tabs or NBSP before gesture lookup.
        let rejectedTOMLs = [
            "[bindings]\n\"\\tswipe-left-4\\t\" = \"grid right\"",
            "[bindings]\n\"\\u00A0swipe-left-4\" = \"grid right\"",
            "[bindings]\n\"swipe\\tleft\\t4\" = \"grid right\"",
        ]
        for toml in rejectedTOMLs {
            do {
                _ = try WMConfig.parse(toml)
                XCTFail("Expected non-ASCII whitespace gesture key to fail: \(toml)")
            } catch {
                XCTAssertTrue(
                    error.message.contains("unknown gesture name"),
                    "Expected 'unknown gesture name' error, got: \(error.message)"
                )
            }
        }

        // Key-chord bindings must keep rejecting newline and Unicode line-break wrappers.
        let rejectedChordTOMLs = [
            "[bindings]\n\"\\nctrl+opt+h\\n\" = \"grid left\"",
            "[bindings]\n\"\\u2028ctrl+opt+h\" = \"grid left\"",
        ]
        for toml in rejectedChordTOMLs {
            XCTAssertThrowsError(try WMConfig.parse(toml), "Expected newline-wrapped chord to fail: \(toml)")
        }
    }

    func testSystemTrackpadConflictDetectionRespectsPreferencesAndBindings() throws {
        let allOnDomain: [String: Any] = [
            "TrackpadFourFingerHorizSwipeGesture": 2,
            "TrackpadFourFingerVertSwipeGesture": 2,
            "TrackpadFourFingerPinchGesture": 2,
            "TrackpadFiveFingerPinchGesture": 2,
        ]
        let allOffDomain: [String: Any] = [
            "TrackpadFourFingerHorizSwipeGesture": 0,
            "TrackpadFourFingerVertSwipeGesture": 0,
            "TrackpadFourFingerPinchGesture": 0,
            "TrackpadFiveFingerPinchGesture": 0,
        ]
        let defaults = try WMConfig.defaults()

        XCTAssertEqual(
            SystemGestureConflict.detect(for: defaults.bindings, trackpadDomains: [allOnDomain], dockDomain: [:]),
            [.swipeBetweenFullScreenApps, .missionControl, .launchpad, .showDesktop]
        )

        XCTAssertEqual(
            SystemGestureConflict.detect(
                for: defaults.bindings,
                trackpadDomains: [allOnDomain],
                dockDomain: ["showAppExposeGestureEnabled": true]
            ),
            [.swipeBetweenFullScreenApps, .missionControl, .appExpose, .launchpad, .showDesktop]
        )

        XCTAssertEqual(
            SystemGestureConflict.detect(for: defaults.bindings, trackpadDomains: [allOffDomain], dockDomain: [:]),
            []
        )

        XCTAssertFalse(
            SystemGestureConflict.detect(
                for: defaults.bindings,
                trackpadDomains: [allOffDomain, allOnDomain],
                dockDomain: [:]
            ).isEmpty
        )

        let horizOnly = try WMConfig.parse("""
        [bindings]
        "swipe-left-4" = "grid right"
        """)
        XCTAssertEqual(
            SystemGestureConflict.detect(for: horizOnly.bindings, trackpadDomains: [allOnDomain], dockDomain: [:]),
            [.swipeBetweenFullScreenApps]
        )

        let keysOnly = try WMConfig.parse("""
        [bindings]
        "ctrl+opt+h" = "grid left"
        """)
        XCTAssertEqual(
            SystemGestureConflict.detect(for: keysOnly.bindings, trackpadDomains: [allOnDomain], dockDomain: [:]),
            []
        )

        let mixedTooltip = GestureConflictCopy.tooltipText(for: [.swipeBetweenFullScreenApps, .launchpad])
        XCTAssertTrue(mixedTooltip.contains("System Settings → Trackpad → More Gestures"))
        XCTAssertTrue(mixedTooltip.contains("turn off or move to 3 fingers"))
        XCTAssertTrue(mixedTooltip.contains("Swipe between full-screen applications"))
        XCTAssertTrue(mixedTooltip.contains("Launchpad"))

        let pinchOnlyTooltip = GestureConflictCopy.tooltipText(for: [.launchpad, .showDesktop])
        XCTAssertFalse(pinchOnlyTooltip.contains("3 fingers"), "Pinch-only conflicts have no 3-finger option")
    }

    // MARK: - Synthetic Frame Helpers

    private static func makeSwipeFrames(startTime: Double, dx: Float, includeLift: Bool = true) -> [TouchFrame] {
        var frames = (0 ... Fixture.frameSteps).map { step -> TouchFrame in
            let progress = Float(step) / Float(Fixture.frameSteps)
            let fingers = Fixture.restingFour.enumerated().map { idx, point in
                TouchFinger(id: Int32(idx + 1), state: Fixture.touchingState, x: point.0 + dx * progress, y: point.1)
            }
            return TouchFrame(t: startTime + Double(step) * Fixture.frameInterval, fingers: fingers)
        }
        if includeLift {
            frames.append(TouchFrame(t: startTime + Double(Fixture.frameSteps + 1) * Fixture.frameInterval, fingers: []))
        }
        return frames
    }

    private static func makePinchFrames(startTime: Double, scaleDelta: Float) -> [TouchFrame] {
        let count = Float(Fixture.restingFive.count)
        let centerX = Fixture.restingFive.map(\.0).reduce(0, +) / count
        let centerY = Fixture.restingFive.map(\.1).reduce(0, +) / count
        var frames = (0 ... Fixture.frameSteps).map { step -> TouchFrame in
            let scale: Float = 1 + scaleDelta * (Float(step) / Float(Fixture.frameSteps))
            let fingers = Fixture.restingFive.enumerated().map { idx, point in
                TouchFinger(
                    id: Int32(idx + 1),
                    state: Fixture.touchingState,
                    x: centerX + (point.0 - centerX) * scale,
                    y: centerY + (point.1 - centerY) * scale
                )
            }
            return TouchFrame(t: startTime + Double(step) * Fixture.frameInterval, fingers: fingers)
        }
        frames.append(TouchFrame(t: startTime + Double(Fixture.frameSteps + 1) * Fixture.frameInterval, fingers: []))
        return frames
    }
}
