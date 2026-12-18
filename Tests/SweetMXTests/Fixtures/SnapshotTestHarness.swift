// Shared off-screen hosting, appearance, settling, and recording harness for visual snapshot suites.

import AppKit
import SnapshotTesting
import SwiftUI
import XCTest

/// Shared appearance, off-screen sRGB hosting, image settling, and recording harness for visual
/// snapshot suites (`SnapshotTests` and `UninstallSheetSnapshotTests`).
///
/// Snapshot assertion helpers always require the caller's `file`, `testName`, and `line` so
/// `swift-snapshot-testing` continues resolving golden PNG directories under each test class's
/// exact `__Snapshots__/<TestClassName>/` path.
@MainActor
enum SnapshotTestHarness {
    enum Look: String, CaseIterable {
        case dark
        case light

        var appearanceName: NSAppearance.Name {
            self == .dark ? .darkAqua : .aqua
        }
    }

    private nonisolated enum EnvironmentKey {
        static let ci = "CI"
        static let recordSnapshots = "RECORD_SNAPSHOTS"
    }

    private nonisolated enum EnvironmentValue {
        static let ciEnabled = "true"
        static let recordValues: Set<String> = ["1", "true"]
    }

    /// Matching tolerances shared across launcher and uninstall sheet references: loose enough for
    /// anti-aliasing noise, tight enough that a moved row or lost highlight fails.
    static let precision: Float = 0.99
    static let perceptualPrecision: Float = 0.98
    /// Longest a render may take to reach a stable image before failing instead of recording a
    /// half-laid-out frame.
    static let settleTimeout: TimeInterval = 5
    /// Gap between two consecutive captures while waiting for layout and animation to finish.
    static let settlePollInterval: TimeInterval = 0.05
    /// Consecutive identical renders that count as settled so one pause between animation frames
    /// does not end the wait early.
    static let settleStableLooks = 3

    /// Records new golden references when `RECORD_SNAPSHOTS` is enabled; nil keeps comparison mode.
    static var recordMode: SnapshotTestingConfiguration.Record? {
        guard let value = ProcessInfo.processInfo.environment[EnvironmentKey.recordSnapshots],
              EnvironmentValue.recordValues.contains(value)
        else { return nil }
        return .all
    }

    /// Skips snapshot suites in CI where font metrics and display rendering differ from dev Macs.
    nonisolated static func skipIfCI() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment[EnvironmentKey.ci] == EnvironmentValue.ciEnabled,
            "Snapshot tests are skipped in CI due to environment-specific rendering differences."
        )
    }

    /// Hosts `rootView` in a borderless sRGB window with fixed size and appearance; caller must
    /// retain the returned `NSWindow` for the lifetime of the render.
    static func hostWindow(rootView: some View, size: CGSize, look: Look) -> NSWindow {
        let hostView = NSHostingView(rootView: rootView)
        // Clear automatic sizing so SwiftUI content cannot resize the host off the fixed panel bounds.
        hostView.sizingOptions = []
        hostView.frame = CGRect(origin: .zero, size: size)
        hostView.appearance = NSAppearance(named: look.appearanceName)

        let window = NSWindow(contentRect: hostView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        // Pin sRGB so golden PNGs do not drift across Macs with different display color profiles.
        window.colorSpace = .sRGB
        window.contentView = hostView
        return window
    }

    /// Waits until repeated bitmap captures of `view` stop changing so lazy rows, AppKit-backed
    /// fields, and selection animations finish without relying on fixed sleeps.
    static func waitForStableImage(
        _ view: NSView,
        subject: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date(timeIntervalSinceNow: settleTimeout)
        var previous: Data?
        var stableLooks = 0
        while Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: settlePollInterval))
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let current = rep.representation(using: .tiff, properties: [:])
            stableLooks = current == previous ? stableLooks + 1 : 0
            previous = current
            if stableLooks >= settleStableLooks {
                return
            }
        }
        XCTFail("The \(subject) did not reach a stable image within \(settleTimeout) s", file: file, line: line)
    }

    /// Compares `view` against the reference image for `look`, preserving the caller's snapshot path.
    static func assertImage(
        of view: NSView,
        look: Look,
        file: StaticString,
        testName: String,
        line: UInt
    ) {
        assertSnapshot(
            of: view,
            as: .image(precision: precision, perceptualPrecision: perceptualPrecision),
            named: look.rawValue,
            record: recordMode,
            file: file,
            testName: testName,
            line: line
        )
    }
}
