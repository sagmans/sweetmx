// Low-precision USNO/NOAA solar position, terminator curve, and daylight region paths.

import CoreGraphics
import Foundation

/// Computes subsolar coordinates, day/night terminator geometry, and daylight clip paths without
/// external ephemeris tables.
nonisolated enum SolarTerminator {
    private enum Astronomy {
        static let unixEpochJulianDate = 2_440_587.5
        static let j2000JulianDate = 2_451_545.0
        static let secondsPerDay = 86400.0
        static let secondsPerMinute = 60.0
        static let minutesPerHalfDay = 720.0
        static let minutesPerDegree = 4.0
        static let fullCircleDegrees = 360.0
        static let halfCircleDegrees = 180.0
        static let quarterCircleDegrees = 90.0
        static let degreesToRadians = Double.pi / 180.0
        static let radiansToDegrees = 180.0 / Double.pi
        static let meanAnomalyEpoch = 357.529
        static let meanAnomalyRate = 0.98560028
        static let meanLongitudeEpoch = 280.459
        static let meanLongitudeRate = 0.98564736
        static let centerEquationFirst = 1.915
        static let centerEquationSecond = 0.020
        static let obliquityEpoch = 23.439
        static let obliquityRate = 0.00000036
        static let equinoxDeclinationThreshold = 1e-4
        static let defaultSampleCount = 181
        static let minimumSampleCount = 2
    }

    /// Geocentric solar declination and subsolar longitude at a UTC instant.
    struct SolarPosition: Equatable, Sendable {
        let declinationDegrees: Double
        let subsolarLongitudeDegrees: Double
    }

    /// Sampled terminator curve across `[-180, 180]` together with equinox/hemisphere polarity.
    struct Curve: Equatable, Sendable {
        let points: [(lon: Double, lat: Double)]
        let isNorthernSummer: Bool
        let isEquinox: Bool
        let subsolarLongitudeDegrees: Double

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.isNorthernSummer == rhs.isNorthernSummer
                && lhs.isEquinox == rhs.isEquinox
                && lhs.subsolarLongitudeDegrees == rhs.subsolarLongitudeDegrees
                && lhs.points.count == rhs.points.count
                && zip(lhs.points, rhs.points).allSatisfy { $0.lon == $1.lon && $0.lat == $1.lat }
        }
    }

    /// Computes solar declination and subsolar longitude from J2000.0 USNO orbital approximations.
    static func solarPosition(for date: Date) -> SolarPosition {
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite else {
            return SolarPosition(declinationDegrees: 0, subsolarLongitudeDegrees: 0)
        }
        let julianDate = timestamp / Astronomy.secondsPerDay + Astronomy.unixEpochJulianDate
        let daysSinceJ2000 = julianDate - Astronomy.j2000JulianDate

        let meanAnomaly = wrap360(Astronomy.meanAnomalyEpoch + Astronomy.meanAnomalyRate * daysSinceJ2000)
        let meanLongitude = wrap360(Astronomy.meanLongitudeEpoch + Astronomy.meanLongitudeRate * daysSinceJ2000)
        let meanAnomalyRadians = meanAnomaly * Astronomy.degreesToRadians

        let eclipticLongitude = wrap360(
            meanLongitude
                + Astronomy.centerEquationFirst * sin(meanAnomalyRadians)
                + Astronomy.centerEquationSecond * sin(2.0 * meanAnomalyRadians)
        )
        let eclipticRadians = eclipticLongitude * Astronomy.degreesToRadians
        let obliquityRadians = (Astronomy.obliquityEpoch - Astronomy.obliquityRate * daysSinceJ2000)
            * Astronomy.degreesToRadians

        let declinationRadians = asin(sin(obliquityRadians) * sin(eclipticRadians))
        let rightAscensionRadians = atan2(cos(obliquityRadians) * sin(eclipticRadians), cos(eclipticRadians))
        let rightAscensionDegrees = wrap360(rightAscensionRadians * Astronomy.radiansToDegrees)

        let equationOfTimeMinutes = wrap180(meanLongitude - rightAscensionDegrees) * Astronomy.minutesPerDegree
        let utcSeconds = positiveModulo(timestamp, Astronomy.secondsPerDay)
        let utcMinutes = utcSeconds / Astronomy.secondsPerMinute
        let trueSolarMinutes = utcMinutes + equationOfTimeMinutes
        let subsolarLongitude = wrap180((Astronomy.minutesPerHalfDay - trueSolarMinutes) / Astronomy.minutesPerDegree)

        return SolarPosition(
            declinationDegrees: declinationRadians * Astronomy.radiansToDegrees,
            subsolarLongitudeDegrees: subsolarLongitude
        )
    }

    /// Samples the day/night terminator curve across `[-180, 180]`, guarding the vertical equinox singularity.
    static func curve(for date: Date, sampleCount: Int = Astronomy.defaultSampleCount) -> Curve {
        let position = solarPosition(for: date)
        let isNorthernSummer = position.declinationDegrees >= 0
        if abs(position.declinationDegrees) < Astronomy.equinoxDeclinationThreshold {
            return Curve(
                points: [],
                isNorthernSummer: isNorthernSummer,
                isEquinox: true,
                subsolarLongitudeDegrees: position.subsolarLongitudeDegrees
            )
        }

        let count = max(Astronomy.minimumSampleCount, sampleCount)
        let declTangent = tan(position.declinationDegrees * Astronomy.degreesToRadians)
        let subsolarRadians = position.subsolarLongitudeDegrees * Astronomy.degreesToRadians
        var samples: [(lon: Double, lat: Double)] = []
        samples.reserveCapacity(count)

        for index in 0 ..< count {
            let longitude = if index == count - 1 {
                Astronomy.halfCircleDegrees
            } else {
                -Astronomy.halfCircleDegrees + (Astronomy.fullCircleDegrees * Double(index)) / Double(count - 1)
            }
            let hourAngleRadians = longitude * Astronomy.degreesToRadians - subsolarRadians
            let latitudeRadians = atan(-cos(hourAngleRadians) / declTangent)
            samples.append((lon: longitude, lat: latitudeRadians * Astronomy.radiansToDegrees))
        }

        return Curve(
            points: samples,
            isNorthernSummer: isNorthernSummer,
            isEquinox: false,
            subsolarLongitudeDegrees: position.subsolarLongitudeDegrees
        )
    }

    /// Builds a closed `CGPath` covering the illuminated hemisphere in `projection` coordinates.
    static func makeDaylightClipPath(
        curve: Curve,
        in size: CGSize,
        projection: WorldClockProjection = WorldClockProjection()
    ) -> CGPath {
        let path = CGMutablePath()
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
            return path
        }
        if curve.isEquinox {
            addEquinoxDaylightBands(to: path, subsolarLongitude: curve.subsolarLongitudeDegrees, in: size, projection: projection)
            return path.copy() ?? path
        }
        guard !curve.points.isEmpty else {
            return path
        }
        let projected = addCurvePolyline(curve.points, to: path, in: size, projection: projection)
        guard let firstPoint = projected.first, let lastPoint = projected.last else {
            return path
        }
        // Positive declination illuminates the north pole (top edge y = 0); negative illuminates south.
        let closureY: CGFloat = curve.isNorthernSummer ? 0 : size.height
        path.addLine(to: CGPoint(x: lastPoint.x, y: closureY))
        path.addLine(to: CGPoint(x: firstPoint.x, y: closureY))
        path.closeSubpath()
        return path.copy() ?? path
    }

    /// Builds an open stroke `CGPath` tracing the twilight terminator line across the map canvas.
    static func makeTerminatorStrokePath(
        curve: Curve,
        in size: CGSize,
        projection: WorldClockProjection = WorldClockProjection()
    ) -> CGPath {
        let path = CGMutablePath()
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
            return path
        }
        if curve.isEquinox {
            let meridians = equinoxMeridians(subsolarLongitude: curve.subsolarLongitudeDegrees)
            let wrappedEast = meridians.east <= Astronomy.halfCircleDegrees
                ? meridians.east
                : meridians.east - Astronomy.fullCircleDegrees
            for meridian in [meridians.west, wrappedEast] {
                let x = projection.point(longitude: meridian, latitude: 0, in: size).x
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            return path.copy() ?? path
        }
        guard !curve.points.isEmpty else {
            return path
        }
        _ = addCurvePolyline(curve.points, to: path, in: size, projection: projection)
        return path.copy() ?? path
    }

    private static func equinoxMeridians(subsolarLongitude: Double) -> (west: Double, east: Double) {
        let west = wrap180(subsolarLongitude - Astronomy.quarterCircleDegrees)
        return (west: west, east: west + Astronomy.halfCircleDegrees)
    }

    private static func addCurvePolyline(
        _ points: [(lon: Double, lat: Double)],
        to path: CGMutablePath,
        in size: CGSize,
        projection: WorldClockProjection
    ) -> [CGPoint] {
        let projected = points.map {
            projection.point(longitude: $0.lon, latitude: $0.lat, in: size)
        }
        path.move(to: projected[0])
        for point in projected.dropFirst() {
            path.addLine(to: point)
        }
        return projected
    }

    private static func addEquinoxDaylightBands(
        to path: CGMutablePath,
        subsolarLongitude: Double,
        in size: CGSize,
        projection: WorldClockProjection
    ) {
        let meridians = equinoxMeridians(subsolarLongitude: subsolarLongitude)
        if meridians.east <= Astronomy.halfCircleDegrees {
            addLongitudeBand(to: path, west: meridians.west, east: meridians.east, in: size, projection: projection)
        } else {
            // Split the 180-degree daylight window across the antimeridian so the path never wraps backwards.
            addLongitudeBand(to: path, west: meridians.west, east: Astronomy.halfCircleDegrees, in: size, projection: projection)
            addLongitudeBand(
                to: path,
                west: -Astronomy.halfCircleDegrees,
                east: meridians.east - Astronomy.fullCircleDegrees,
                in: size,
                projection: projection
            )
        }
    }

    private static func addLongitudeBand(
        to path: CGMutablePath,
        west: Double,
        east: Double,
        in size: CGSize,
        projection: WorldClockProjection
    ) {
        let minX = projection.point(longitude: west, latitude: 0, in: size).x
        let maxX = projection.point(longitude: east, latitude: 0, in: size).x
        path.addRect(CGRect(x: minX, y: 0, width: max(0, maxX - minX), height: size.height))
    }

    private static func positiveModulo(_ value: Double, _ modulus: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: modulus)
        return remainder >= 0 ? remainder : remainder + modulus
    }

    private static func wrap360(_ degrees: Double) -> Double {
        positiveModulo(degrees, Astronomy.fullCircleDegrees)
    }

    private static func wrap180(_ degrees: Double) -> Double {
        positiveModulo(degrees + Astronomy.halfCircleDegrees, Astronomy.fullCircleDegrees) - Astronomy.halfCircleDegrees
    }
}
