import Foundation
@testable import SweetMX
import Synchronization
import WMCore
import WMPlatform
import XCTest

/// Verifies fail-closed private-framework loading, single-warning behavior, key-binding isolation,
/// synthetic touch streaming, and read-only macOS trackpad gesture conflict detection.
@MainActor
final class TouchGestureTests: XCTestCase {
    private static let testSubsystem = "com.sagmans.sweetmx.tests.touch"
    private static let renamedSuffix = "_RENAMED_TEST"

    func testRenamedFrameworkSymbolDisablesGesturesLogsOneWarningAndKeepsKeysWorking() throws {
        let renamed = TouchFrameworkSpec.system.registerCallbackSymbol + Self.renamedSuffix
        let spec = TouchFrameworkSpec(registerCallbackSymbol: renamed)
        let monitor = TouchMonitor(spec: spec, logSubsystem: Self.testSubsystem)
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
        let registry = KeyRegistry(logSubsystem: Self.testSubsystem)
        defer { registry.stop() }
        try registry.apply(config.bindings)
        XCTAssertEqual(registry.activeTable.entries.count, 1)
        XCTAssertEqual(registry.activeTable.gestureEntries.count, 1)
        let chord = try KeyChord.parse("ctrl+opt+cmd+shift+f20")
        XCTAssertEqual(registry.activeTable.action(for: chord), .command(.zoomIn))
    }

    func testEveryRequiredPrivateSymbolFailsClosedWhenRenamed() {
        let specs: [(label: String, spec: TouchFrameworkSpec)] = [
            ("createList", TouchFrameworkSpec(createListSymbol: "MTDeviceCreateList\(Self.renamedSuffix)")),
            ("registerCallback", TouchFrameworkSpec(registerCallbackSymbol: "MTRegisterContactFrameCallback\(Self.renamedSuffix)")),
            ("unregisterCallback", TouchFrameworkSpec(unregisterCallbackSymbol: "MTUnregisterContactFrameCallback\(Self.renamedSuffix)")),
            ("startDevice", TouchFrameworkSpec(startDeviceSymbol: "MTDeviceStart\(Self.renamedSuffix)")),
            ("stopDevice", TouchFrameworkSpec(stopDeviceSymbol: "MTDeviceStop\(Self.renamedSuffix)")),
            ("missingFramework", TouchFrameworkSpec(frameworkPath: "/System/Library/PrivateFrameworks/NoSuchTouchFramework.framework/Missing")),
        ]

        for entry in specs {
            let monitor = TouchMonitor(spec: entry.spec, logSubsystem: Self.testSubsystem)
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
        let monitor = TouchMonitor(spec: .system, logSubsystem: Self.testSubsystem)
        let received = Mutex<[TrackpadGesture]>([])
        monitor.onGesture = { gesture, _ in
            received.withLock { $0.append(gesture) }
        }
        monitor.enableSyntheticDelivery()

        // 4-finger swipe left followed by continued drag before lifting must emit once.
        let base4: [(Float, Float)] = [(0.30, 0.50), (0.43, 0.60), (0.56, 0.60), (0.70, 0.50)]
        for step in 0 ... 15 {
            let progress = Float(step) / 15.0
            let fingers = base4.enumerated().map { idx, pt in
                TouchFinger(id: Int32(idx + 1), state: 4, x: pt.0 - 0.24 * progress, y: pt.1)
            }
            monitor.processFrame(TouchFrame(t: Double(step) * 0.008, fingers: fingers))
        }
        // Lift all fingers to reset latch.
        monitor.processFrame(TouchFrame(t: 0.2, fingers: []))

        // 5-finger pinch out (thumb + 4 fingers) must emit pinchOut.
        let base5: [(Float, Float)] = [(0.24, 0.36), (0.36, 0.56), (0.48, 0.62), (0.60, 0.58), (0.70, 0.50)]
        let cx = base5.map(\.0).reduce(0, +) / Float(base5.count)
        let cy = base5.map(\.1).reduce(0, +) / Float(base5.count)
        for step in 0 ... 15 {
            let scale: Float = 1.0 + 0.55 * (Float(step) / 15.0)
            let fingers = base5.enumerated().map { idx, pt in
                TouchFinger(id: Int32(idx + 1), state: 4, x: cx + (pt.0 - cx) * scale, y: cy + (pt.1 - cy) * scale)
            }
            monitor.processFrame(TouchFrame(t: 0.3 + Double(step) * 0.008, fingers: fingers))
        }
        monitor.processFrame(TouchFrame(t: 0.5, fingers: []))

        // After stop(), frames must never emit.
        monitor.stop()
        for step in 0 ... 15 {
            let progress = Float(step) / 15.0
            let fingers = base4.enumerated().map { idx, pt in
                TouchFinger(id: Int32(idx + 1), state: 4, x: pt.0 + 0.24 * progress, y: pt.1)
            }
            monitor.processFrame(TouchFrame(t: 0.6 + Double(step) * 0.008, fingers: fingers))
        }

        XCTAssertEqual(received.withLock { $0 }, [.swipeLeft, .pinchOut])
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

        // Default macOS Dock settings (Mission Control, Launchpad, Show Desktop on; App Expose off).
        let prefsAllOn = SystemTrackpadPreferences.parse(trackpadDomains: [allOnDomain], dockDomain: [:])
        XCTAssertEqual(
            SystemGestureConflict.detect(preferences: prefsAllOn, bindings: defaults.bindings),
            [.swipeBetweenFullScreenApps, .missionControl, .launchpad, .showDesktop]
        )

        // Enabling App Expose explicitly adds it to conflicts.
        let prefsWithExpose = SystemTrackpadPreferences.parse(
            trackpadDomains: [allOnDomain],
            dockDomain: ["showAppExposeGestureEnabled": true]
        )
        XCTAssertEqual(
            SystemGestureConflict.detect(preferences: prefsWithExpose, bindings: defaults.bindings),
            [.swipeBetweenFullScreenApps, .missionControl, .appExpose, .launchpad, .showDesktop]
        )

        // Turning off all 4/5-finger trackpad gestures clears every conflict.
        let prefsAllOff = SystemTrackpadPreferences.parse(trackpadDomains: [allOffDomain], dockDomain: [:])
        XCTAssertEqual(SystemGestureConflict.detect(preferences: prefsAllOff, bindings: defaults.bindings), [])

        // Built-in off + Bluetooth trackpad on still flags conflicts.
        let prefsBluetoothOnly = SystemTrackpadPreferences.parse(trackpadDomains: [allOffDomain, allOnDomain], dockDomain: [:])
        XCTAssertFalse(SystemGestureConflict.detect(preferences: prefsBluetoothOnly, bindings: defaults.bindings).isEmpty)

        // Binding only horizontal swipes reports only horizontal conflict (never pinch or Mission Control).
        let horizOnly = try WMConfig.parse("""
        [bindings]
        "swipe-left-4" = "grid right"
        """)
        XCTAssertEqual(
            SystemGestureConflict.detect(preferences: prefsAllOn, bindings: horizOnly.bindings),
            [.swipeBetweenFullScreenApps]
        )

        // Binding zero gestures reports zero conflicts even when macOS gestures are enabled.
        let keysOnly = try WMConfig.parse("""
        [bindings]
        "ctrl+opt+h" = "grid left"
        """)
        XCTAssertEqual(SystemGestureConflict.detect(preferences: prefsAllOn, bindings: keysOnly.bindings), [])

        let tooltip = SystemGestureConflict.tooltipText(for: [.swipeBetweenFullScreenApps, .launchpad])
        XCTAssertTrue(tooltip.contains("System Settings → Trackpad → More Gestures"))
        XCTAssertTrue(tooltip.contains("Swipe between full-screen applications"))
        XCTAssertTrue(tooltip.contains("Launchpad"))
    }
}
