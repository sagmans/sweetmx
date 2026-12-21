// Offline Natural Earth 110m land polygon decoder and CGPath builder.
// Consumes the packed `StaticString` payload emitted into WorldClockMapPayload.swift.

import CoreGraphics
import Foundation

/// Decoded offline land polygons (`landPolygons`) and canvas `CGPath` builder.
nonisolated enum WorldClockMapData {
    /// Geographic point in decimal degrees (`lon` in `[-180, 180]`, `lat` in `[-90, 90]`).
    struct Coordinate: Equatable, Hashable, Sendable {
        let lon: Double
        let lat: Double
    }

    private enum Codec {
        static let coordinateScale = 100.0
        static let varintMask: UInt64 = 0x7F
        static let continuationBit: UInt64 = 0x80
        static let varintShiftStep = 7
        static let maxVarintBitWidth = UInt64.bitWidth
        static let maxRingCount = 10000
        static let maxVerticesPerRing = 100_000
        static let minimumRingVertices = 3
    }

    /// Decoded Natural Earth 110m land rings in geographic degrees, unpacked once per process.
    static let landPolygons: [[Coordinate]] = decodePolygons()

    /// Builds a `CGPath` containing all land exterior rings and inland sea holes projected into `size`.
    static func makeLandPath(
        in size: CGSize,
        projection: WorldClockProjection = WorldClockProjection()
    ) -> CGPath {
        let path = CGMutablePath()
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
            return path
        }
        for ring in landPolygons where ring.count >= Codec.minimumRingVertices {
            let first = projection.point(longitude: ring[0].lon, latitude: ring[0].lat, in: size)
            path.move(to: first)
            for vertex in ring.dropFirst() {
                path.addLine(to: projection.point(longitude: vertex.lon, latitude: vertex.lat, in: size))
            }
            path.closeSubpath()
        }
        return path.copy() ?? path
    }

    private static func decodePolygons() -> [[Coordinate]] {
        let raw = packedPolygons.withUTF8Buffer { String(bytes: $0, encoding: .utf8) ?? "" }
        guard let bytes = Data(base64Encoded: raw) else { return [] }
        var cursor = bytes.startIndex
        guard let ringCount = readBoundedCount(in: bytes, cursor: &cursor, maxCount: Codec.maxRingCount) else {
            return []
        }
        var polygons: [[Coordinate]] = []
        polygons.reserveCapacity(ringCount)
        for _ in 0 ..< ringCount {
            guard let vertexCount = readBoundedCount(
                in: bytes,
                cursor: &cursor,
                maxCount: Codec.maxVerticesPerRing
            ) else {
                break
            }
            var ring: [Coordinate] = []
            ring.reserveCapacity(vertexCount)
            var lonQ = 0
            var latQ = 0
            for _ in 0 ..< vertexCount {
                guard let dLon = readSignedVarint(in: bytes, cursor: &cursor),
                      let dLat = readSignedVarint(in: bytes, cursor: &cursor)
                else {
                    break
                }
                lonQ += dLon
                latQ += dLat
                ring.append(
                    Coordinate(
                        lon: Double(lonQ) / Codec.coordinateScale,
                        lat: Double(latQ) / Codec.coordinateScale
                    )
                )
            }
            polygons.append(ring)
        }
        return polygons
    }

    private static func readVarintUInt64(in data: Data, cursor: inout Data.Index) -> UInt64? {
        var value: UInt64 = 0
        var shift = 0
        while cursor < data.endIndex {
            guard shift < Codec.maxVarintBitWidth else { return nil }
            let byte = UInt64(data[cursor])
            cursor = data.index(after: cursor)
            let payload = byte & Codec.varintMask
            // On the final 10th byte (`shift == 63`), only bit 0 fits inside `UInt64`.
            guard shift < Codec.maxVarintBitWidth - 1 || payload <= 1 else { return nil }
            value |= payload << shift
            if (byte & Codec.continuationBit) == 0 {
                return value
            }
            shift += Codec.varintShiftStep
        }
        return nil
    }

    private static func readBoundedCount(
        in data: Data,
        cursor: inout Data.Index,
        maxCount: Int
    ) -> Int? {
        guard let unsigned = readVarintUInt64(in: data, cursor: &cursor),
              let count = Int(exactly: unsigned),
              count >= 0,
              count <= maxCount
        else {
            return nil
        }
        return count
    }

    private static func readSignedVarint(in data: Data, cursor: inout Data.Index) -> Int? {
        guard let zigzag = readVarintUInt64(in: data, cursor: &cursor) else { return nil }
        let signed = Int64(bitPattern: (zigzag >> 1) ^ (0 &- (zigzag & 1)))
        return Int(exactly: signed)
    }
}
