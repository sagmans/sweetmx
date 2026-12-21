// Unit tests for `WorldClockModel` time math, DST gaps, fractional offsets, persistence, and intents.

import Foundation
@testable import SweetMX
import XCTest

/// Verifies `WorldClockModel` live vs scrubbed instants, locale formatting, day/offset labels,
/// travel-safe Home city overrides, 10-city persistence caps, search, and layered Escape handling.
@MainActor
final class WorldClockModelTests: XCTestCase {
    private enum Fixture {
        static let winterReferenceISO = "2026-12-21T18:41:00Z"
        static let summerReferenceISO = "2026-07-15T12:00:00Z"
        static let dstSpringForwardNoonISO = "2026-03-08T17:00:00Z"
        static let istanbulTZ = "Europe/Istanbul"
        static let londonTZ = "Europe/London"
        static let newYorkTZ = "America/New_York"
        static let enGB = Locale(identifier: "en_GB")
        static let enUS = Locale(identifier: "en_US")
        static let previewNineAMMinutes = 540
        static let previewTwoAMMinutes = 120
        static let previewDSTGapMinutes = 150
        static let elevenPinnedIDs = [
            "london", "paris", "berlin", "madrid", "rome", "tokyo",
            "seoul", "sydney", "new-york", "san-francisco", "toronto",
        ]
    }

    private var preferences: IsolatedPreferences!

    override func setUp() async throws {
        try await super.setUp()
        preferences = IsolatedPreferences()
    }

    override func tearDown() async throws {
        preferences = nil
        try await super.tearDown()
    }

    private func makeDate(_ iso: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: iso))
    }

    private func makeTimeZone(_ identifier: String) throws -> TimeZone {
        try XCTUnwrap(TimeZone(identifier: identifier))
    }

    private func makeModel(nowISO: String = Fixture.winterReferenceISO, timeZoneID: String = Fixture.istanbulTZ) throws -> WorldClockModel {
        let now = try makeDate(nowISO)
        let tz = try makeTimeZone(timeZoneID)
        return WorldClockModel(preferences: preferences.defaults, now: now, homeTimeZone: tz)
    }

    // MARK: - Live vs Scrubbed Effective Date & DST

    func testLiveVsScrubbedEffectiveDateAndResetOnOpen() throws {
        let now = try makeDate(Fixture.winterReferenceISO)
        let istanbulTZ = try makeTimeZone(Fixture.istanbulTZ)
        let model = WorldClockModel(preferences: preferences.defaults, now: now, homeTimeZone: istanbulTZ)

        model.open(now: now, timeZone: istanbulTZ)
        XCTAssertTrue(model.isPresented)
        XCTAssertFalse(model.isPreviewing)
        XCTAssertEqual(model.effectiveDate, now)

        let ticked = now.addingTimeInterval(60)
        model.tickLiveClock(now: ticked)
        XCTAssertEqual(model.effectiveDate, ticked)

        model.setSliderMinutes(Fixture.previewNineAMMinutes)
        XCTAssertTrue(model.isPreviewing)
        XCTAssertEqual(model.scrubbedHomeMinutes, Fixture.previewNineAMMinutes)
        // 09:00 TRT (UTC+3) on 2026-12-21 equals 06:00 UTC.
        XCTAssertEqual(model.effectiveDate, try makeDate("2026-12-21T06:00:00Z"))

        model.setSliderMinutes(-50)
        XCTAssertEqual(model.scrubbedHomeMinutes, WorldClockTokens.Slider.minMinutes)
        model.setSliderMinutes(5000)
        XCTAssertEqual(model.scrubbedHomeMinutes, WorldClockTokens.Slider.maxMinutes)

        model.resetToNow()
        XCTAssertFalse(model.isPreviewing)
        XCTAssertEqual(model.effectiveDate, ticked)

        // Re-opening must reset preview scrubbing, query, picker, and notices while keeping caller `now`.
        let customReopen = try makeDate("2026-12-22T10:15:00Z")
        model.setSliderMinutes(Fixture.previewNineAMMinutes)
        model.setSearchQuery("San")
        model.open(now: customReopen, timeZone: istanbulTZ)
        XCTAssertFalse(model.isPreviewing)
        XCTAssertEqual(model.effectiveDate, customReopen)
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertFalse(model.isHomePickerPresented)
        XCTAssertNil(model.limitNotice)
    }

    func testScrubbedDSTGapResolvesCleanlyInHomeTimeZone() throws {
        let noonOnDST = try makeDate(Fixture.dstSpringForwardNoonISO)
        let nyTZ = try makeTimeZone(Fixture.newYorkTZ)
        let model = WorldClockModel(preferences: preferences.defaults, now: noonOnDST, homeTimeZone: nyTZ)
        model.open(now: noonOnDST, timeZone: nyTZ)

        // 02:30 AM on 2026-03-08 falls inside the spring-forward gap in America/New_York.
        model.setSliderMinutes(Fixture.previewDSTGapMinutes)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = nyTZ
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: model.effectiveDate)
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 3)
        XCTAssertEqual(components.day, 8)
        XCTAssertEqual(components.hour, 3)
        XCTAssertEqual(components.minute, 30)
    }

    // MARK: - Formatting, Fractional Offsets & Day Deltas

    func testDisplayedClockFormattingOffsetsAndDayDeltas() throws {
        let model = try makeModel()
        let istanbul = try XCTUnwrap(WorldClockCatalog.city(id: "istanbul"))
        let bursa = try XCTUnwrap(WorldClockCatalog.city(id: "bursa"))
        let sf = try XCTUnwrap(WorldClockCatalog.city(id: "san-francisco"))
        let tokyo = try XCTUnwrap(WorldClockCatalog.city(id: "tokyo"))
        let kolkata = try XCTUnwrap(WorldClockCatalog.city(id: "kolkata"))
        let kathmandu = try XCTUnwrap(WorldClockCatalog.city(id: "kathmandu"))

        let homeGB = model.displayedClock(for: istanbul, locale: Fixture.enGB)
        XCTAssertEqual(homeGB.formattedTime, "21:41")
        XCTAssertEqual(homeGB.offsetLabel, "Home")
        XCTAssertEqual(homeGB.dayDeltaLabel, "Today")

        let sfUS = model.displayedClock(for: sf, locale: Fixture.enUS)
        XCTAssertTrue(sfUS.formattedTime.contains("10:41"))
        XCTAssertTrue(sfUS.formattedTime.contains("AM"))
        XCTAssertEqual(sfUS.offsetLabel, "-11h")
        XCTAssertEqual(sfUS.dayDeltaLabel, "Today")
        XCTAssertEqual(sfUS.timeZoneAbbreviation, "PST")

        XCTAssertEqual(model.displayedClock(for: bursa, locale: Fixture.enGB).offsetLabel, "Same")

        let kolkataClock = model.displayedClock(for: kolkata, locale: Fixture.enGB)
        XCTAssertEqual(kolkataClock.offsetLabel, "+2h 30m")
        XCTAssertEqual(kolkataClock.dayDeltaLabel, "Tomorrow")

        let kathmanduClock = model.displayedClock(for: kathmandu, locale: Fixture.enGB)
        XCTAssertEqual(kathmanduClock.offsetLabel, "+2h 45m")
        XCTAssertEqual(kathmanduClock.dayDeltaLabel, "Tomorrow")

        let tokyoClock = model.displayedClock(for: tokyo, locale: Fixture.enGB)
        XCTAssertEqual(tokyoClock.formattedTime, "3:41")
        XCTAssertEqual(tokyoClock.offsetLabel, "+6h")
        XCTAssertEqual(tokyoClock.dayDeltaLabel, "Tomorrow")

        // Scrub to 02:00 Istanbul on Dec 21 -> San Francisco is 15:00 Dec 20 (Yesterday).
        model.setSliderMinutes(Fixture.previewTwoAMMinutes)
        let sfYesterday = model.displayedClock(for: sf, locale: Fixture.enGB)
        XCTAssertEqual(sfYesterday.formattedTime, "15:00")
        XCTAssertEqual(sfYesterday.dayDeltaLabel, "Yesterday")

        // Summer DST abbreviation check under en_US.
        let summer = try makeDate(Fixture.summerReferenceISO)
        try model.open(now: summer, timeZone: makeTimeZone(Fixture.istanbulTZ))
        XCTAssertEqual(model.displayedClock(for: sf, locale: Fixture.enUS).timeZoneAbbreviation, "PDT")

        // Home clock formatting must track live homeTimeZone even when resolved from seasonal or fixed fallbacks.
        let julyMidnightAdak = try makeDate("2026-07-15T09:30:00Z")
        try model.open(now: julyMidnightAdak, timeZone: makeTimeZone("America/Adak"))
        let adakHome = model.displayedClock(for: model.homeCity, locale: Fixture.enGB)
        XCTAssertEqual(adakHome.formattedTime, "0:30")
        XCTAssertEqual(adakHome.offsetLabel, "Home")
        XCTAssertEqual(adakHome.dayDeltaLabel, "Today")

        try model.open(now: summer, timeZone: makeTimeZone("Etc/GMT+12"))
        let gmtMinus12Home = model.displayedClock(for: model.homeCity, locale: Fixture.enGB)
        XCTAssertEqual(gmtMinus12Home.formattedTime, "0:00")
        XCTAssertEqual(gmtMinus12Home.offsetLabel, "Home")
        XCTAssertEqual(gmtMinus12Home.dayDeltaLabel, "Today")
    }

    // MARK: - Home City Override & Travel Fallback

    func testHomeOverrideDeduplicatesPersistsAndPreservesPreferenceAcrossTravel() throws {
        let now = try makeDate(Fixture.winterReferenceISO)
        let istanbulTZ = try makeTimeZone(Fixture.istanbulTZ)
        let londonTZ = try makeTimeZone(Fixture.londonTZ)
        let bursa = try XCTUnwrap(WorldClockCatalog.city(id: "bursa"))
        let london = try XCTUnwrap(WorldClockCatalog.city(id: "london"))
        let tokyo = try XCTUnwrap(WorldClockCatalog.city(id: "tokyo"))

        let model = WorldClockModel(preferences: preferences.defaults, now: now, homeTimeZone: istanbulTZ)
        model.addCity(bursa)
        model.addCity(tokyo)
        XCTAssertEqual(model.homeCity.id, "istanbul")
        XCTAssertEqual(model.selectedCities.map(\.id), ["bursa", "tokyo"])

        // Selecting a city outside homeTimeZone is rejected.
        model.setHomeCity(london)
        XCTAssertEqual(model.homeCity.id, "istanbul")

        // Selecting Bursa promotes it to Home, persists preference, and deduplicates selectedCities.
        model.setHomeCity(bursa)
        XCTAssertEqual(model.homeCity.id, "bursa")
        XCTAssertEqual(model.preferredHomeCityID, "bursa")
        XCTAssertEqual(preferences.defaults.string(forKey: WorldClockDefaultsKey.homeCity), "bursa")
        XCTAssertEqual(model.selectedCities.map(\.id), ["tokyo"])
        XCTAssertEqual(preferences.defaults.stringArray(forKey: WorldClockDefaultsKey.cities), ["tokyo"])

        // Traveling to Europe/London falls back to London without erasing the Bursa override.
        model.open(now: now, timeZone: londonTZ)
        XCTAssertEqual(model.homeCity.id, "london")
        XCTAssertEqual(model.preferredHomeCityID, "bursa")
        XCTAssertEqual(preferences.defaults.string(forKey: WorldClockDefaultsKey.homeCity), "bursa")

        // Returning to Europe/Istanbul restores Bursa automatically.
        model.open(now: now, timeZone: istanbulTZ)
        XCTAssertEqual(model.homeCity.id, "bursa")

        // Resetting to Automatic removes persisted preference and reverts to canonical Istanbul.
        model.resetHomeCityToAutomatic()
        XCTAssertNil(model.preferredHomeCityID)
        XCTAssertNil(preferences.defaults.string(forKey: WorldClockDefaultsKey.homeCity))
        XCTAssertEqual(model.homeCity.id, "istanbul")
    }

    // MARK: - Cap, Deduplication & Map Toggle

    func testTenCityCapDeduplicationAndMapToggle() throws {
        let model = try makeModel()
        let cities = try Fixture.elevenPinnedIDs.map { try XCTUnwrap(WorldClockCatalog.city(id: $0)) }

        for city in cities.prefix(WorldClockCatalog.maxSelectedCities) {
            XCTAssertTrue(model.addCity(city))
        }
        XCTAssertEqual(model.selectedCities.count, WorldClockCatalog.maxSelectedCities)
        XCTAssertNil(model.limitNotice)

        // Adding homeCity or duplicate is ignored without triggering the 10-city limit notice.
        XCTAssertFalse(model.addCity(model.homeCity))
        XCTAssertNil(model.limitNotice)
        XCTAssertTrue(model.addCity(cities[0]))
        XCTAssertEqual(model.selectedCities.count, WorldClockCatalog.maxSelectedCities)

        // Adding an 11th city refuses and surfaces limitNotice.
        XCTAssertFalse(model.addCity(cities[10]))
        XCTAssertEqual(model.selectedCities.count, WorldClockCatalog.maxSelectedCities)
        XCTAssertEqual(model.limitNotice, WorldClockTokens.Copy.maxCitiesNotice)

        // Map toggle on Home toggles the Home picker; on pinned removes; on unselected adds.
        model.toggleMapCity(model.homeCity)
        XCTAssertTrue(model.isHomePickerPresented)
        model.toggleMapCity(model.homeCity)
        XCTAssertFalse(model.isHomePickerPresented)

        model.toggleMapCity(cities[0])
        XCTAssertEqual(model.selectedCities.count, WorldClockCatalog.maxSelectedCities - 1)
        XCTAssertNil(model.limitNotice)

        model.toggleMapCity(cities[10])
        XCTAssertEqual(model.selectedCities.count, WorldClockCatalog.maxSelectedCities)
        XCTAssertTrue(model.selectedCities.contains(where: { $0.id == cities[10].id }))
        XCTAssertEqual(
            preferences.defaults.stringArray(forKey: WorldClockDefaultsKey.cities),
            model.selectedCities.map(\.id)
        )
    }

    // MARK: - Search & Escape Layering

    func testSearchSelectionConfirmAndLayeredEscape() throws {
        let model = try makeModel()
        let istanbulTZ = try makeTimeZone(Fixture.istanbulTZ)
        let now = try makeDate(Fixture.winterReferenceISO)
        var dismissCount = 0
        model.onDismiss = { dismissCount += 1 }
        model.open(now: now, timeZone: istanbulTZ)

        model.setSearchQuery("PST")
        XCTAssertTrue(model.isSearchDropdownVisible)
        XCTAssertEqual(model.selectedSearchIndex, 0)
        XCTAssertTrue(model.searchResults.contains { $0.ianaIdentifier == "America/Los_Angeles" })

        model.setSearchQuery("Bursa")
        XCTAssertEqual(model.searchResults.first?.id, "bursa")

        model.setSearchQuery("UTC")
        XCTAssertTrue(model.searchResults.contains { $0.id == "london" })

        model.setSearchQuery("San")
        let count = model.searchResults.count
        XCTAssertGreaterThan(count, 1)
        model.moveSearchSelection(by: -1)
        XCTAssertEqual(model.selectedSearchIndex, 0)
        model.moveSearchSelection(by: 1)
        XCTAssertEqual(model.selectedSearchIndex, 1)
        let chosen = model.searchResults[1]
        model.confirmSearchSelection()
        XCTAssertTrue(model.selectedCities.contains(chosen))
        XCTAssertEqual(model.searchQuery, "")

        // Mutual exclusion & Escape priority: Home picker -> search query -> panel close.
        model.setSearchQuery("San")
        XCTAssertTrue(model.isSearchDropdownVisible)
        model.toggleHomePicker()
        XCTAssertTrue(model.isHomePickerPresented)
        XCTAssertEqual(model.searchQuery, "")

        XCTAssertTrue(model.handleEscape())
        XCTAssertFalse(model.isHomePickerPresented)
        XCTAssertTrue(model.isPresented)

        model.setSearchQuery("San")
        XCTAssertTrue(model.isSearchDropdownVisible)
        XCTAssertFalse(model.isHomePickerPresented)

        XCTAssertTrue(model.handleEscape())
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertTrue(model.isPresented)

        XCTAssertTrue(model.handleEscape())
        XCTAssertFalse(model.isPresented)
        XCTAssertEqual(dismissCount, 1)
        XCTAssertFalse(model.handleEscape())

        // Whitespace-only query renders no dropdown, so Esc clears it and dismisses in one press.
        model.open(now: now, timeZone: istanbulTZ)
        model.setSearchQuery("   ")
        XCTAssertFalse(model.isSearchDropdownVisible)
        XCTAssertTrue(model.handleEscape())
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertFalse(model.isPresented)
        XCTAssertEqual(dismissCount, 2)
    }
}
