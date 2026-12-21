// Cropped equirectangular projection mapping geographic coordinates onto map canvas bounds.

import CoreGraphics
import Foundation

/// Linearly maps longitude `[-180, 180]` and clamped latitude `[minLatitude, maxLatitude]`
/// onto flipped top-down canvas coordinates (`y = 0` north, `y = size.height` south).
nonisolated struct WorldClockProjection: Equatable, Sendable {
    private enum Constant {
        static let defaultMinLatitude = -82.0
        static let defaultMaxLatitude = 84.0
        static let minWorldLatitude = -90.0
        static let maxWorldLatitude = 90.0
        static let minimumLatitudeSpan = 1.0
        static let minLongitude = -180.0
        static let maxLongitude = 180.0
        static let fullLongitudeSpan = 360.0
        static let meridianStartDegrees = -150.0
        static let meridianEndDegrees = 150.0
        static let meridianStepDegrees = 30.0
    }

    /// Southernmost latitude edge of the cropped map (`-82°` keeps visible Antarctica without polar bloat).
    static let defaultMinLatitude = Constant.defaultMinLatitude
    /// Northernmost latitude edge of the cropped map (`+84°` preserves northern Greenland and Ellesmere).
    static let defaultMaxLatitude = Constant.defaultMaxLatitude

    let minLatitude: Double
    let maxLatitude: Double

    /// Creates a cropped equirectangular projection with valid ordered latitude bounds.
    init(
        minLatitude: Double = Constant.defaultMinLatitude,
        maxLatitude: Double = Constant.defaultMaxLatitude
    ) {
        let finiteMin = minLatitude.isFinite ? minLatitude : Constant.defaultMinLatitude
        let finiteMax = maxLatitude.isFinite ? maxLatitude : Constant.defaultMaxLatitude
        let clampedMin = min(max(finiteMin, Constant.minWorldLatitude), Constant.maxWorldLatitude - Constant.minimumLatitudeSpan)
        let clampedMax = min(max(finiteMax, clampedMin + Constant.minimumLatitudeSpan), Constant.maxWorldLatitude)
        self.minLatitude = clampedMin
        self.maxLatitude = clampedMax
    }

    /// Projects geographic coordinates in degrees into canvas point coordinates for `size`.
    func point(longitude: Double, latitude: Double, in size: CGSize) -> CGPoint {
        guard Self.isUsableCanvas(size), longitude.isFinite, latitude.isFinite else {
            return .zero
        }
        let clampedLon = min(max(longitude, Constant.minLongitude), Constant.maxLongitude)
        let clampedLat = min(max(latitude, minLatitude), maxLatitude)
        let x = ((clampedLon - Constant.minLongitude) / Constant.fullLongitudeSpan) * size.width
        let y = ((maxLatitude - clampedLat) / (maxLatitude - minLatitude)) * size.height
        return CGPoint(x: x, y: y)
    }

    /// Inverts canvas coordinates inside `size` back into `(longitude, latitude)` degrees.
    func coordinate(at point: CGPoint, in size: CGSize) -> (longitude: Double, latitude: Double) {
        guard Self.isUsableCanvas(size), point.x.isFinite, point.y.isFinite else {
            return (0, 0)
        }
        let clampedX = min(max(point.x, 0), size.width)
        let clampedY = min(max(point.y, 0), size.height)
        let longitude = (clampedX / size.width) * Constant.fullLongitudeSpan + Constant.minLongitude
        let latitude = maxLatitude - (clampedY / size.height) * (maxLatitude - minLatitude)
        return (longitude, latitude)
    }

    /// Returns vertical graticule X positions every `30°` from `-150°` through `+150°`.
    func meridianXPositions(in size: CGSize) -> [CGFloat] {
        guard Self.isUsableCanvas(size) else { return [] }
        return stride(
            from: Constant.meridianStartDegrees,
            through: Constant.meridianEndDegrees,
            by: Constant.meridianStepDegrees
        ).map { longitude in
            point(longitude: longitude, latitude: 0, in: size).x
        }
    }

    private static func isUsableCanvas(_ size: CGSize) -> Bool {
        size.width > 0 && size.height > 0 && size.width.isFinite && size.height.isFinite
    }
}
