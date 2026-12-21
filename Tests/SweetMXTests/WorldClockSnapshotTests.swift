// Visual snapshot tests for World Clock Dark/Light layouts, solar terminator states, and search dropdown.

import AppKit
@testable import SweetMX
import SwiftUI
import XCTest

/// Snapshot regressions for `WorldClockView` and `WorldClockMapView` across Dark and Light appearances.
@MainActor
final class WorldClockSnapshotTests: XCTestCase {
    private enum Fixture {
        static let referenceTime = "2026-12-21T18:41:00Z"
        static let localeIdentifier = "en_GB"
        static let homeTimeZoneID = "Europe/Istanbul"
        static let globalCityIDs = ["san-francisco", "new-york", "london", "tokyo"]
        static let nineAMMinutes = 540
        static let searchQuery = "San"
        static let settleSubject = "world clock"
    }

    private var preferences: IsolatedPreferences!

    override static func setUp() {
        super.setUp()
        OverlayScrollBars.pin()
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try SnapshotTestHarness.skipIfCI()
    }

    override func setUp() async throws {
        try await super.setUp()
        preferences = IsolatedPreferences()
    }

    override func tearDown() async throws {
        preferences = nil
        try await super.tearDown()
    }

    private func makeModel(
        selectedIDs: [String] = [],
        arrange: (WorldClockModel) -> Void = { _ in }
    ) throws -> WorldClockModel {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: Fixture.referenceTime))
        let tz = try XCTUnwrap(TimeZone(identifier: Fixture.homeTimeZoneID))
        let model = WorldClockModel(preferences: preferences.defaults, now: now, homeTimeZone: tz)
        model.open(now: now, timeZone: tz)
        for id in selectedIDs {
            let city = try XCTUnwrap(WorldClockCatalog.city(id: id))
            model.addCity(city)
        }
        arrange(model)
        return model
    }

    private func hostWorldClock(model: WorldClockModel, look: SnapshotTestHarness.Look) throws -> NSWindow {
        let referenceDate = try XCTUnwrap(ISO8601DateFormatter().date(from: Fixture.referenceTime))
        let timeZone = try XCTUnwrap(TimeZone(identifier: Fixture.homeTimeZoneID))
        let root = WorldClockView(model: model)
            .environment(\.launcherSnapshotMode, true)
            .environment(\.referenceDate, referenceDate)
            .environment(\.locale, Locale(identifier: Fixture.localeIdentifier))
            .environment(\.timeZone, timeZone)
        return SnapshotTestHarness.hostWindow(rootView: root, size: WorldClockTokens.Layout.panelSize, look: look)
    }

    private func assertWorldClock(
        selectedIDs: [String] = [],
        file: StaticString = #filePath,
        testName: String = #function,
        line: UInt = #line,
        arrange: (WorldClockModel) -> Void = { _ in }
    ) throws {
        for look in SnapshotTestHarness.Look.allCases {
            let model = try makeModel(selectedIDs: selectedIDs, arrange: arrange)
            let window = try hostWorldClock(model: model, look: look)
            let view = try XCTUnwrap(window.contentView)
            SnapshotTestHarness.waitForStableImage(view, subject: Fixture.settleSubject, file: file, line: line)
            SnapshotTestHarness.assertImage(
                of: view,
                look: look,
                file: file,
                testName: testName,
                line: line
            )
        }
    }

    func testSnapshotHomeOnly() throws {
        try assertWorldClock()
    }

    func testSnapshotSelectedGlobalCitiesLive() throws {
        try assertWorldClock(selectedIDs: Fixture.globalCityIDs)
    }

    func testSnapshotScrubbedPreviewMode() throws {
        try assertWorldClock(selectedIDs: Fixture.globalCityIDs) { model in
            model.setSliderMinutes(Fixture.nineAMMinutes)
        }
    }

    func testSnapshotSearchDropdownOpen() throws {
        try assertWorldClock(selectedIDs: Fixture.globalCityIDs) { model in
            model.setSearchQuery(Fixture.searchQuery)
        }
    }
}
