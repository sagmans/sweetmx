// Unit tests pinning World Clock projection, map polygons, solar terminator, city catalog, and pin layout.

import CoreGraphics
import Foundation
@testable import SweetMX
import XCTest

/// Verifies pure math, offline data integrity, timezone fallback resolution, and pin collision layout.
final class WorldClockMathTests: XCTestCase {
    private static let mapSize = CGSize(width: 720, height: 332)
    private static let projection = WorldClockProjection()

    // MARK: - Projection

    func testProjectionBoundsRoundTripAndMeridians() {
        XCTAssertEqual(Self.projection.minLatitude, -82.0)
        XCTAssertEqual(Self.projection.maxLatitude, 84.0)

        let topLeft = Self.projection.point(longitude: -180, latitude: 84, in: Self.mapSize)
        XCTAssertEqual(topLeft.x, 0, accuracy: 1e-9)
        XCTAssertEqual(topLeft.y, 0, accuracy: 1e-9)

        let bottomRight = Self.projection.point(longitude: 180, latitude: -82, in: Self.mapSize)
        XCTAssertEqual(bottomRight.x, Self.mapSize.width, accuracy: 1e-9)
        XCTAssertEqual(bottomRight.y, Self.mapSize.height, accuracy: 1e-9)

        let clampedPolar = Self.projection.point(longitude: -200, latitude: -90, in: Self.mapSize)
        XCTAssertEqual(clampedPolar.x, 0, accuracy: 1e-9)
        XCTAssertEqual(clampedPolar.y, Self.mapSize.height, accuracy: 1e-9)
        XCTAssertEqual(Self.projection.point(longitude: 0, latitude: 0, in: .zero), .zero)

        let probes: [(Double, Double)] = [
            (0, 0), (-180, 84), (180, -82), (28.98, 41.01), (-122.42, 37.77), (151.21, -33.87), (-176.56, -43.95),
        ]
        for (lon, lat) in probes {
            let pt = Self.projection.point(longitude: lon, latitude: lat, in: Self.mapSize)
            let roundTripped = Self.projection.coordinate(at: pt, in: Self.mapSize)
            XCTAssertEqual(roundTripped.longitude, lon, accuracy: 1e-9)
            XCTAssertEqual(roundTripped.latitude, lat, accuracy: 1e-9)
        }

        let meridians = Self.projection.meridianXPositions(in: Self.mapSize)
        XCTAssertEqual(meridians.count, 11)
        for index in 0 ..< 11 {
            let expectedLon = -150.0 + Double(index) * 30.0
            XCTAssertEqual(meridians[index], ((expectedLon + 180.0) / 360.0) * Self.mapSize.width, accuracy: 1e-9)
        }
        XCTAssertTrue(Self.projection.meridianXPositions(in: .zero).isEmpty)
    }

    // MARK: - Map Polygons

    func testMapDataRingsStayWithinBoundsAndIncludeAntarctica() {
        let rings = WorldClockMapData.landPolygons
        XCTAssertEqual(rings.count, 128)

        var sawAntarctica = false
        for ring in rings {
            XCTAssertGreaterThanOrEqual(ring.count, 3)
            for idx in ring.indices {
                let pt = ring[idx]
                XCTAssertGreaterThanOrEqual(pt.lon, -180.0)
                XCTAssertLessThanOrEqual(pt.lon, 180.0)
                XCTAssertGreaterThanOrEqual(pt.lat, -90.0)
                XCTAssertLessThanOrEqual(pt.lat, 90.0)
                if pt.lat <= -70.0 {
                    sawAntarctica = true
                }
                if idx > 0 {
                    let prev = ring[idx - 1]
                    let dLon = abs(pt.lon - prev.lon)
                    // Only Antarctica's South Pole bottom seam spans +180 to -180 at lat -90.
                    if dLon > 30.0 {
                        XCTAssertLessThanOrEqual(pt.lat, -89.0)
                        XCTAssertLessThanOrEqual(prev.lat, -89.0)
                    }
                }
            }
        }
        XCTAssertTrue(sawAntarctica)

        let path = WorldClockMapData.makeLandPath(in: Self.mapSize, projection: Self.projection)
        XCTAssertFalse(path.isEmpty)
        let bounds = path.boundingBoxOfPath
        XCTAssertGreaterThanOrEqual(bounds.minX, -0.01)
        XCTAssertLessThanOrEqual(bounds.maxX, Self.mapSize.width + 0.01)
        XCTAssertGreaterThanOrEqual(bounds.minY, -0.01)
        XCTAssertLessThanOrEqual(bounds.maxY, Self.mapSize.height + 0.01)

        // Verify land hit, ocean miss, and Caspian Sea inland-hole cutout under winding fill.
        XCTAssertTrue(path.contains(Self.projection.point(longitude: 32.86, latitude: 39.93, in: Self.mapSize)))
        XCTAssertFalse(path.contains(Self.projection.point(longitude: -140.0, latitude: 0.0, in: Self.mapSize)))
        XCTAssertFalse(path.contains(Self.projection.point(longitude: 51.0, latitude: 41.5, in: Self.mapSize)))
        XCTAssertTrue(WorldClockMapData.makeLandPath(in: .zero).isEmpty)
    }

    // MARK: - Solar Terminator

    func testSolsticeSolarPositionAndDaylightPolarity() {
        let juneSolstice = Date(timeIntervalSince1970: 1_782_043_200) // 2026-06-21T12:00:00Z
        let junePos = SolarTerminator.solarPosition(for: juneSolstice)
        XCTAssertEqual(junePos.declinationDegrees, 23.435, accuracy: 0.1)
        XCTAssertEqual(junePos.subsolarLongitudeDegrees, 0.46, accuracy: 0.5)

        let febNoon = Date(timeIntervalSince1970: 1_770_811_200) // 2026-02-11T12:00:00Z (EoT ~ -14.2 min -> +3.55 deg)
        XCTAssertEqual(SolarTerminator.solarPosition(for: febNoon).subsolarLongitudeDegrees, 3.55, accuracy: 0.3)

        let novNoon = Date(timeIntervalSince1970: 1_793_707_200) // 2026-11-03T12:00:00Z (EoT ~ +16.5 min -> -4.11 deg)
        XCTAssertEqual(SolarTerminator.solarPosition(for: novNoon).subsolarLongitudeDegrees, -4.11, accuracy: 0.3)

        let juneCurve = SolarTerminator.curve(for: juneSolstice)
        XCTAssertTrue(juneCurve.isNorthernSummer)
        XCTAssertFalse(juneCurve.isEquinox)
        XCTAssertEqual(juneCurve.points.count, 181)

        let juneClip = SolarTerminator.makeDaylightClipPath(curve: juneCurve, in: Self.mapSize, projection: Self.projection)
        XCTAssertTrue(juneClip.contains(Self.projection.point(longitude: junePos.subsolarLongitudeDegrees, latitude: junePos.declinationDegrees, in: Self.mapSize)))
        XCTAssertTrue(juneClip.contains(Self.projection.point(longitude: 180, latitude: 80, in: Self.mapSize)))
        XCTAssertFalse(juneClip.contains(Self.projection.point(longitude: 0, latitude: -80, in: Self.mapSize)))
        XCTAssertFalse(juneClip.contains(Self.projection.point(longitude: 180, latitude: 0, in: Self.mapSize)))

        let decSolstice = Date(timeIntervalSince1970: 1_797_854_400) // 2026-12-21T12:00:00Z
        let decPos = SolarTerminator.solarPosition(for: decSolstice)
        XCTAssertEqual(decPos.declinationDegrees, -23.435, accuracy: 0.1)

        let decCurve = SolarTerminator.curve(for: decSolstice)
        XCTAssertFalse(decCurve.isNorthernSummer)
        XCTAssertFalse(decCurve.isEquinox)

        let decClip = SolarTerminator.makeDaylightClipPath(curve: decCurve, in: Self.mapSize, projection: Self.projection)
        XCTAssertTrue(decClip.contains(Self.projection.point(longitude: decPos.subsolarLongitudeDegrees, latitude: decPos.declinationDegrees, in: Self.mapSize)))
        XCTAssertTrue(decClip.contains(Self.projection.point(longitude: 180, latitude: -80, in: Self.mapSize)))
        XCTAssertFalse(decClip.contains(Self.projection.point(longitude: 0, latitude: 80, in: Self.mapSize)))
        XCTAssertFalse(decClip.contains(Self.projection.point(longitude: 180, latitude: 0, in: Self.mapSize)))

        let stroke = SolarTerminator.makeTerminatorStrokePath(curve: juneCurve, in: Self.mapSize, projection: Self.projection)
        XCTAssertFalse(stroke.isEmpty)
    }

    func testEquinoxVerticalBandAndAntimeridianWrap() {
        let exactEquinox = Date(timeIntervalSince1970: 1_774_017_617.52)
        let equinoxCurve = SolarTerminator.curve(for: exactEquinox)
        XCTAssertTrue(equinoxCurve.isEquinox)
        XCTAssertTrue(equinoxCurve.points.isEmpty)

        let centeredEquinox = SolarTerminator.Curve(
            points: [],
            isNorthernSummer: true,
            isEquinox: true,
            subsolarLongitudeDegrees: 0
        )
        let centeredClip = SolarTerminator.makeDaylightClipPath(
            curve: centeredEquinox,
            in: Self.mapSize,
            projection: Self.projection
        )
        XCTAssertTrue(centeredClip.contains(Self.projection.point(longitude: 0, latitude: 60, in: Self.mapSize)))
        XCTAssertTrue(centeredClip.contains(Self.projection.point(longitude: 0, latitude: -60, in: Self.mapSize)))
        XCTAssertFalse(centeredClip.contains(Self.projection.point(longitude: -120, latitude: 0, in: Self.mapSize)))
        XCTAssertFalse(centeredClip.contains(Self.projection.point(longitude: 120, latitude: 0, in: Self.mapSize)))

        let wrappedEquinox = SolarTerminator.Curve(
            points: [],
            isNorthernSummer: true,
            isEquinox: true,
            subsolarLongitudeDegrees: 150
        )
        let wrappedClip = SolarTerminator.makeDaylightClipPath(
            curve: wrappedEquinox,
            in: Self.mapSize,
            projection: Self.projection
        )
        XCTAssertTrue(wrappedClip.contains(Self.projection.point(longitude: 170, latitude: 0, in: Self.mapSize)))
        XCTAssertTrue(wrappedClip.contains(Self.projection.point(longitude: -170, latitude: 0, in: Self.mapSize)))
        XCTAssertFalse(wrappedClip.contains(Self.projection.point(longitude: 0, latitude: 0, in: Self.mapSize)))
        XCTAssertFalse(wrappedClip.contains(Self.projection.point(longitude: -60, latitude: 0, in: Self.mapSize)))

        let stroke = SolarTerminator.makeTerminatorStrokePath(
            curve: wrappedEquinox,
            in: Self.mapSize,
            projection: Self.projection
        )
        XCTAssertFalse(stroke.isEmpty)
    }

    // MARK: - City Catalog & Timezone Resolution

    func testCatalogIntegritySlugsAndSpecialOffsets() {
        let cities = WorldClockCatalog.allCities
        XCTAssertEqual(WorldClockCatalog.maxSelectedCities, 10)
        XCTAssertGreaterThanOrEqual(cities.count, 280)
        XCTAssertLessThanOrEqual(cities.count, 340)

        let ids = cities.map(\.id)
        XCTAssertEqual(Set(ids).count, cities.count)
        for city in cities {
            XCTAssertTrue(WorldClockCatalog.isValidSlugFormat(city.id), "Invalid slug \(city.id)")
            XCTAssertTrue(WorldClockCatalog.contains(id: city.id))
            XCTAssertEqual(WorldClockCatalog.city(id: city.id), city)
            XCTAssertEqual(city.countryCode.count, 2)
            XCTAssertGreaterThanOrEqual(city.latitude, -90.0)
            XCTAssertLessThanOrEqual(city.latitude, 90.0)
            XCTAssertGreaterThanOrEqual(city.longitude, -180.0)
            XCTAssertLessThanOrEqual(city.longitude, 180.0)
            XCTAssertNotNil(TimeZone(identifier: city.ianaIdentifier), "Invalid TZ \(city.ianaIdentifier)")
        }

        for invalid in ["", "-lead", "trail-", "double--dash", "UpperCase", "bad_char", "são", String(repeating: "a", count: 65)] {
            XCTAssertFalse(WorldClockCatalog.isValidSlugFormat(invalid), "Expected invalid slug: \(invalid)")
        }

        let turkeyCities = WorldClockCatalog.cities(inTimeZone: "Europe/Istanbul").map(\.id)
        XCTAssertEqual(turkeyCities.first, "istanbul")
        XCTAssertEqual(Set(turkeyCities), Set(["istanbul", "bursa", "ankara", "izmir"]))

        for requiredTZ in ["Asia/Kolkata", "Asia/Kathmandu", "Pacific/Chatham", "America/St_Johns", "Australia/Eucla"] {
            XCTAssertFalse(WorldClockCatalog.cities(inTimeZone: requiredTZ).isEmpty, "Missing city for \(requiredTZ)")
        }
    }

    func testEveryKnownTimeZoneResolvesNonNilHomeCity() throws {
        let iso = ISO8601DateFormatter()
        let winterProbe = try XCTUnwrap(iso.date(from: "2026-01-15T12:00:00Z"))
        let summerProbe = try XCTUnwrap(iso.date(from: "2026-07-15T12:00:00Z"))
        let probeDates = [winterProbe, summerProbe]
        let identifiers = TimeZone.knownTimeZoneIdentifiers
            + ["UTC", "GMT", "Etc/UTC", "Etc/GMT+5", "Etc/GMT+8", "Etc/GMT+9", "Etc/GMT-9", "Asia/Kolkata"]

        for identifier in identifiers {
            let tz = try XCTUnwrap(TimeZone(identifier: identifier))
            let city = WorldClockCatalog.resolveHomeCity(for: tz, preferredCityID: nil)
            let cityTZ = try XCTUnwrap(TimeZone(identifier: city.ianaIdentifier))
            for probeDate in probeDates {
                XCTAssertEqual(
                    cityTZ.secondsFromGMT(for: probeDate),
                    tz.secondsFromGMT(for: probeDate),
                    "Offset mismatch resolving \(identifier) -> \(city.id) (\(city.ianaIdentifier)) at \(probeDate)"
                )
            }
        }

        let seasonalCities = [
            ("America/Adak", "adak"),
            ("America/Miquelon", "saint-pierre"),
            ("Antarctica/Troll", "troll"),
            ("Pacific/Easter", "hanga-roa"),
            ("Pacific/Gambier", "rikitea"),
            ("Pacific/Pitcairn", "adamstown"),
        ]
        for (iana, expectedID) in seasonalCities {
            let tz = try XCTUnwrap(TimeZone(identifier: iana))
            XCTAssertEqual(WorldClockCatalog.resolveHomeCity(for: tz, preferredCityID: nil).id, expectedID)
        }

        let istanbulTZ = try XCTUnwrap(TimeZone(identifier: "Europe/Istanbul"))
        XCTAssertEqual(WorldClockCatalog.resolveHomeCity(for: istanbulTZ, preferredCityID: "bursa").id, "bursa")
        XCTAssertEqual(WorldClockCatalog.resolveHomeCity(for: istanbulTZ, preferredCityID: "invalid").id, "istanbul")

        let londonTZ = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        XCTAssertEqual(WorldClockCatalog.resolveHomeCity(for: londonTZ, preferredCityID: "bursa").id, "london")

        let fixedHalfHour = try XCTUnwrap(TimeZone(secondsFromGMT: 19800))
        let fixedResolved = WorldClockCatalog.resolveHomeCity(for: fixedHalfHour, preferredCityID: nil)
        XCTAssertEqual(TimeZone(identifier: fixedResolved.ianaIdentifier)?.secondsFromGMT(for: winterProbe), 19800)
    }

    func testCitySearchBursaIstanbulUTCAndNearestLookup() throws {
        XCTAssertEqual(WorldClockCatalog.search("bursa").first?.id, "bursa")
        XCTAssertEqual(WorldClockCatalog.search("istanbul").first?.id, "istanbul")
        XCTAssertEqual(WorldClockCatalog.search("İstanbul").first?.id, "istanbul")
        XCTAssertEqual(WorldClockCatalog.search("sao paulo").first?.id, "sao-paulo")
        XCTAssertEqual(WorldClockCatalog.search("São Paulo").first?.id, "sao-paulo")

        let utcIDs = Set(WorldClockCatalog.search("UTC", limit: 12).map(\.id))
        XCTAssertTrue(utcIDs.contains("reykjavik"))
        XCTAssertTrue(utcIDs.contains("accra"))
        XCTAssertTrue(utcIDs.contains("london"))

        let turkeyResults = WorldClockCatalog.search("Europe/Istanbul", limit: 12).map(\.id)
        XCTAssertEqual(turkeyResults.first, "istanbul")
        XCTAssertTrue(turkeyResults.contains("bursa"))
        XCTAssertTrue(WorldClockCatalog.search("PST", limit: 12).contains { $0.ianaIdentifier == "America/Los_Angeles" })
        XCTAssertEqual(WorldClockCatalog.nearestCity(latitude: 40.19, longitude: 29.06).id, "bursa")
        XCTAssertTrue(WorldClockPinLayout.layout([], in: CGRect(origin: .zero, size: Self.mapSize)).isEmpty)

        let istanbul = try XCTUnwrap(WorldClockCatalog.city(id: "istanbul"))
        let istanbulPt = Self.projection.point(longitude: istanbul.longitude, latitude: istanbul.latitude, in: Self.mapSize)
        XCTAssertEqual(
            WorldClockCatalog.nearestCity(at: CGPoint(x: istanbulPt.x + 2, y: istanbulPt.y - 2), in: Self.mapSize, projection: Self.projection, maxDistance: 12)?.id,
            "istanbul"
        )
        XCTAssertNil(
            WorldClockCatalog.nearestCity(
                at: Self.projection.point(longitude: -140, latitude: 0, in: Self.mapSize),
                in: Self.mapSize,
                projection: Self.projection,
                maxDistance: 5
            )
        )
    }

    // MARK: - Pin Collision Layout

    func testCrowdedEuropeanAndUSPinLayoutNonOverlappingAndClamped() throws {
        let bounds = CGRect(origin: .zero, size: Self.mapSize)
        let inset: CGFloat = 6
        let dotClearance: CGFloat = 9
        let labelSize = CGSize(width: 82, height: 22)
        let safeRect = bounds.insetBy(dx: inset, dy: inset)

        let crowdedEuropeIDs = [
            "london", "paris", "amsterdam", "brussels", "berlin", "zurich", "dublin", "madrid", "stockholm", "warsaw",
        ]
        let europePins = try crowdedEuropeIDs.enumerated().map { idx, id in
            let city = try XCTUnwrap(WorldClockCatalog.city(id: id))
            let anchor = Self.projection.point(longitude: city.longitude, latitude: city.latitude, in: Self.mapSize)
            return WorldClockPinLayout.PinInput(id: id, anchor: anchor, labelSize: labelSize, priority: idx == 0 ? 10 : 0)
        }

        let placedEurope = WorldClockPinLayout.layout(europePins, in: bounds, inset: inset, dotClearance: dotClearance)
        assertValidPlacement(placedEurope, safeRect: safeRect, dotClearance: dotClearance)
        XCTAssertTrue(placedEurope.contains(where: \.needsLeaderLine))

        // Repeat placement to guarantee deterministic results and test US East Coast + top-edge clamping.
        XCTAssertEqual(placedEurope, WorldClockPinLayout.layout(europePins, in: bounds, inset: inset, dotClearance: dotClearance))

        let usEastIDs = ["new-york", "boston", "philadelphia", "washington", "toronto", "montreal", "reykjavik"]
        let usPins = try usEastIDs.map { id in
            let city = try XCTUnwrap(WorldClockCatalog.city(id: id))
            let anchor = Self.projection.point(longitude: city.longitude, latitude: city.latitude, in: Self.mapSize)
            return WorldClockPinLayout.PinInput(id: id, anchor: anchor, labelSize: labelSize, priority: id == "new-york" ? 5 : 0)
        } + [
            WorldClockPinLayout.PinInput(id: "corner-probe", anchor: CGPoint(x: 8, y: 8), labelSize: labelSize, priority: 1),
        ]
        let placedUS = WorldClockPinLayout.layout(usPins, in: bounds, inset: inset, dotClearance: dotClearance)
        assertValidPlacement(placedUS, safeRect: safeRect, dotClearance: dotClearance)
    }

    private func assertValidPlacement(
        _ placed: [WorldClockPinLayout.PlacedPin],
        safeRect: CGRect,
        dotClearance: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let anchors = placed.map(\.anchor)
        for idx in placed.indices {
            let rect = placed[idx].labelRect
            XCTAssertTrue(safeRect.contains(rect), "Out of bounds: \(placed[idx].id) \(rect)", file: file, line: line)
            for otherIdx in (idx + 1) ..< placed.count {
                XCTAssertFalse(
                    rect.intersects(placed[otherIdx].labelRect),
                    "Overlap between \(placed[idx].id) and \(placed[otherIdx].id)",
                    file: file,
                    line: line
                )
            }
            for anchor in anchors {
                let dx = max(rect.minX - anchor.x, 0, anchor.x - rect.maxX)
                let dy = max(rect.minY - anchor.y, 0, anchor.y - rect.maxY)
                XCTAssertGreaterThanOrEqual(
                    hypot(dx, dy),
                    dotClearance - 1e-3,
                    "Pin \(placed[idx].id) overlaps anchor \(anchor)",
                    file: file,
                    line: line
                )
            }
        }
    }
}
