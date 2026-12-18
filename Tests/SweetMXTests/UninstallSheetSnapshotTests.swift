// Visual snapshot tests for uninstall sheet layouts, notices, locked rows, and failure states.

import AppKit
@testable import SweetMX
import SwiftUI
import XCTest

/// Snapshots of the uninstall sheets in light and dark, to catch clipped copy, overlapping controls and
/// lost marks. Same rules as `SnapshotTests`: glass is swapped for a fixed background, so the
/// references cover layout, text and colors, not the material. Locale is pinned to `en_US` so formatted
/// sizes stay deterministic across machines.
@MainActor
final class UninstallSheetSnapshotTests: XCTestCase {
    private typealias Path = UninstallSheetFixture.Path

    private enum Fixture {
        static let localeIdentifier = "en_US"
        /// Height used for the first layout pass, before the sheet reports its own.
        static let initialHeight: CGFloat = 600
        static let settleSubject = "sheet"
    }

    private var world: UninstallSheetFixture!

    override static func setUp() {
        super.setUp()
        OverlayScrollBars.pin()
    }

    override func setUp() async throws {
        try await super.setUp()
        try SnapshotTestHarness.skipIfCI()
        world = UninstallSheetFixture()
    }

    override func tearDown() async throws {
        world?.launcher.hide()
        world = nil
        try await super.tearDown()
    }

    // MARK: - Rendering

    /// Hosts the sheet content at its own height, in a window the caller keeps alive for the render.
    private func host(_ model: UninstallSheetModel, look: SnapshotTestHarness.Look) -> NSWindow {
        let root = UninstallSheetView(model: model)
            .background(DesignTokens.Palette.snapshotSurface)
            .environment(\.launcherSnapshotMode, true)
            .environment(\.locale, Locale(identifier: Fixture.localeIdentifier))
            // The test window is never key; this draws buttons as in the focused sheet.
            .environment(\.controlActiveState, .key)
        let size = CGSize(width: DesignTokens.Metrics.uninstallSheetWidth, height: Fixture.initialHeight)
        return SnapshotTestHarness.hostWindow(rootView: root, size: size, look: look)
    }

    /// Waits until the image stops changing, then fits the view to the height the sheet asked for, as
    /// the prompt fits the sheet window, and waits again.
    private func settle(_ view: NSView, model: UninstallSheetModel, file: StaticString, line: UInt) {
        var reported: CGSize?
        model.onSizeChange = { reported = $0 }
        SnapshotTestHarness.waitForStableImage(view, subject: Fixture.settleSubject, file: file, line: line)
        if let reported {
            view.setFrameSize(reported)
        }
        SnapshotTestHarness.waitForStableImage(view, subject: Fixture.settleSubject, file: file, line: line)
    }

    /// Snapshots one scenario in dark and light. `makeModel` runs per look so each render starts fresh.
    /// Every sheet must fit the launcher panel, so the height is checked as well as the image.
    private func assertSheet(
        file: StaticString = #filePath,
        testName: String = #function,
        line: UInt = #line,
        makeModel: () async throws -> UninstallSheetModel
    ) async throws {
        for look in SnapshotTestHarness.Look.allCases {
            let model = try await makeModel()
            let window = host(model, look: look)
            let view = try XCTUnwrap(window.contentView)
            settle(view, model: model, file: file, line: line)
            XCTAssertLessThanOrEqual(view.frame.height, DesignTokens.Metrics.uninstallSheetMaxHeight, file: file, line: line)
            SnapshotTestHarness.assertImage(
                of: view,
                look: look,
                file: file,
                testName: testName,
                line: line
            )
        }
    }

    /// A fresh world per look, so one render's ticks never leak into the next.
    private func freshWorld(
        bundleID: String = Path.bundleID,
        _ arrange: (UninstallSheetFixture) throws -> Void
    ) rethrows -> UninstallSheetFixture {
        world?.launcher.hide()
        world = UninstallSheetFixture(bundleID: bundleID)
        try arrange(world)
        return world
    }

    // MARK: - Scenarios

    func testSnapshotAppOnly() async throws {
        try await assertSheet {
            let world = freshWorld {
                $0.addBundleIDItems()
                $0.addNameMatch()
            }
            return await world.loadedModel()
        }
    }

    /// Every selectable row ticked, with a name match and two locked rows: the container, and a Homebrew
    /// helper whose name only extends the bundle ID. No cache row, so the locked section starts in the
    /// reference; the helper sits below the container and is reached by scrolling.
    func testSnapshotAllRelated() async throws {
        try await assertSheet {
            let world = try freshWorld {
                $0.put(Path.settings, size: UninstallSheetFixture.Size.settings)
                $0.addNameMatch()
                $0.addContainer()
                try $0.addHomebrew()
            }
            let model = await world.loadedModel()
            model.setChoice(.everything)
            model.moveFocus(by: 1)
            return model
        }
    }

    /// More rows than fit, under a Homebrew notice: the list scrolls and the sheet keeps the panel height.
    func testSnapshotManyRowsFitThePanel() async throws {
        try await assertSheet {
            let world = try freshWorld {
                $0.addEveryBundleIDItem()
                $0.addContainer()
                try $0.addHomebrew()
            }
            return await world.loadedModel()
        }
    }

    /// The tallest header: a vendor notice, a Homebrew notice and the administrator line above rows.
    /// The list gives up its height first, so the sheet still fits the panel.
    func testSnapshotTwoNoticesAndAdministratorFitThePanel() async throws {
        try await assertSheet {
            let world = try freshWorld(bundleID: Path.vendorBundleID) {
                $0.addBundleIDItems()
                $0.addNameMatch()
                $0.addContainer()
                try $0.addHomebrew()
                $0.makeAppFolderReadOnly()
            }
            return await world.loadedModel()
        }
    }

    func testSnapshotBlockedByNotice() async throws {
        try await assertSheet {
            let world = freshWorld {
                $0.addBundleIDItems()
                $0.addSystemExtension()
            }
            return await world.loadedModel()
        }
    }

    func testSnapshotNeedsAdministrator() async throws {
        try await assertSheet {
            let world = freshWorld {
                $0.addBundleIDItems()
                $0.makeAppFolderReadOnly()
            }
            return await world.loadedModel()
        }
    }

    func testSnapshotResultWithOneFailure() async throws {
        try await assertSheet {
            let world = freshWorld { _ in }
            world.launcher.show(mode: .applications)
            let results = [
                UninstallItemResult(url: world.appURL, isApp: true, outcome: .moved(to: nil)),
                UninstallItemResult(url: URL(fileURLWithPath: Path.settings), isApp: false, outcome: .moved(to: nil)),
                UninstallItemResult(url: URL(fileURLWithPath: Path.cache), isApp: false, outcome: .notMoved(.permissionDenied)),
            ]
            return UninstallSheetModel(results: results, launcher: world.launcher)
        }
    }
}
