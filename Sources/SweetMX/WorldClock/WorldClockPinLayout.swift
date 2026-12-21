// Deterministic collision-avoiding placement for city pills and leader-line indicators.

import CoreGraphics
import Foundation

/// Places city pill labels around map anchor dots without overlapping placed pills, anchor dots,
/// or canvas bounds, marking labels that had to move outward with `needsLeaderLine`.
nonisolated enum WorldClockPinLayout {
    private enum Config {
        static let defaultInset: CGFloat = 6
        static let defaultDotClearance: CGFloat = 9
        static let preferredPillGap: CGFloat = 4
        static let ringStep: CGFloat = 10
        static let maxRings = 18
        static let angleSamples = 16
        static let leaderLineTolerance: CGFloat = 2
        static let minimumGridStep: CGFloat = 12
        static let halfDivisor: CGFloat = 2
        static let distanceEpsilon: CGFloat = 1e-4
        static let topAngleRadians: CGFloat = -.pi / 2
    }

    /// Input descriptor for one city pin to lay out on the map canvas.
    struct PinInput: Equatable, Sendable {
        let id: String
        let anchor: CGPoint
        let labelSize: CGSize
        let priority: Int

        init(id: String, anchor: CGPoint, labelSize: CGSize, priority: Int = 0) {
            self.id = id
            self.anchor = anchor
            self.labelSize = labelSize
            self.priority = priority
        }
    }

    /// Resolved pill frame and leader-line state for one placed city pin.
    struct PlacedPin: Equatable, Sendable {
        let id: String
        let anchor: CGPoint
        let labelRect: CGRect
        let needsLeaderLine: Bool
    }

    private struct PlacementContext {
        let safeRect: CGRect
        let placedRects: [CGRect]
        let allAnchors: [CGPoint]
        let dotClearance: CGFloat
    }

    /// Deterministically places all `pins` inside `bounds` inset by `inset`, clearing every anchor
    /// dot by `dotClearance` and already-placed pills, returning results in input order.
    static func layout(
        _ pins: [PinInput],
        in bounds: CGRect,
        inset: CGFloat = Config.defaultInset,
        dotClearance: CGFloat = Config.defaultDotClearance
    ) -> [PlacedPin] {
        guard !pins.isEmpty else { return [] }
        let safeRect = normalizedSafeRect(bounds: bounds, inset: inset)
        let anchors = pins.map(\.anchor)
        let clearance = max(0, dotClearance)
        let orderedIndices = pins.indices.sorted { lhs, rhs in
            if pins[lhs].priority != pins[rhs].priority {
                return pins[lhs].priority > pins[rhs].priority
            }
            return pins[lhs].id < pins[rhs].id
        }

        var placedRects: [CGRect] = []
        placedRects.reserveCapacity(pins.count)
        var resolved: [PlacedPin?] = Array(repeating: nil, count: pins.count)

        for index in orderedIndices {
            let pin = pins[index]
            let context = PlacementContext(
                safeRect: safeRect,
                placedRects: placedRects,
                allAnchors: anchors,
                dotClearance: clearance
            )
            let rect = placeSinglePin(pin, context: context)
            placedRects.append(rect)
            let edgeDistance = distance(from: pin.anchor, to: rect)
            let needsLeader = edgeDistance > clearance + Config.leaderLineTolerance
            resolved[index] = PlacedPin(
                id: pin.id,
                anchor: pin.anchor,
                labelRect: rect,
                needsLeaderLine: needsLeader
            )
        }
        return resolved.compactMap(\.self)
    }

    private static func normalizedSafeRect(bounds: CGRect, inset: CGFloat) -> CGRect {
        let nonNegativeInset = max(0, inset)
        let maxHalfWidth = bounds.width / Config.halfDivisor
        let maxHalfHeight = bounds.height / Config.halfDivisor
        let clampedX = min(nonNegativeInset, max(0, maxHalfWidth))
        let clampedY = min(nonNegativeInset, max(0, maxHalfHeight))
        return bounds.insetBy(dx: clampedX, dy: clampedY)
    }

    private static func placeSinglePin(_ pin: PinInput, context: PlacementContext) -> CGRect {
        let size = CGSize(
            width: min(max(0, pin.labelSize.width), context.safeRect.width),
            height: min(max(0, pin.labelSize.height), context.safeRect.height)
        )
        let candidates = candidateRects(
            anchor: pin.anchor,
            size: size,
            safeRect: context.safeRect,
            dotClearance: context.dotClearance
        )

        // Prefer a comfortable pill gap first, then exact non-overlap, before touching the global grid.
        for gap in [Config.preferredPillGap, 0] {
            if let match = firstValidRect(in: candidates, context: context, pillGap: gap) {
                return match
            }
        }

        if let gridMatch = gridFallbackRect(anchor: pin.anchor, size: size, context: context) {
            return gridMatch
        }

        // Last-resort clamped placement when bounds cannot satisfy full dot clearance simultaneously.
        let relaxedContext = PlacementContext(
            safeRect: context.safeRect,
            placedRects: context.placedRects,
            allAnchors: [],
            dotClearance: 0
        )
        let fallback = clampRect(
            CGRect(
                x: pin.anchor.x - size.width / Config.halfDivisor,
                y: pin.anchor.y - context.dotClearance - size.height,
                width: size.width,
                height: size.height
            ),
            to: context.safeRect
        )
        return firstValidRect(in: candidates, context: relaxedContext, pillGap: 0) ?? fallback
    }

    private static func candidateRects(
        anchor: CGPoint,
        size: CGSize,
        safeRect: CGRect,
        dotClearance: CGFloat
    ) -> [CGRect] {
        var rects: [CGRect] = []
        let halfW = size.width / Config.halfDivisor
        let halfH = size.height / Config.halfDivisor

        // Ring 0: immediate cardinal placements flush against `dotClearance` (no leader line needed).
        let cardinals = [
            CGRect(x: anchor.x - halfW, y: anchor.y - dotClearance - size.height, width: size.width, height: size.height),
            CGRect(x: anchor.x - halfW, y: anchor.y + dotClearance, width: size.width, height: size.height),
            CGRect(x: anchor.x + dotClearance, y: anchor.y - halfH, width: size.width, height: size.height),
            CGRect(x: anchor.x - dotClearance - size.width, y: anchor.y - halfH, width: size.width, height: size.height),
        ]
        for rect in cardinals {
            rects.append(rect)
            let clamped = clampRect(rect, to: safeRect)
            if clamped != rect {
                rects.append(clamped)
            }
        }

        // Expanding radial rings sweep alternately left/right from straight-up for balanced nudges.
        let angleOffsets = radialAngleSequence(count: Config.angleSamples)
        for ring in 1 ... Config.maxRings {
            let radial = dotClearance + CGFloat(ring) * Config.ringStep
            for theta in angleOffsets {
                let cx = anchor.x + cos(theta) * (halfW + radial)
                let cy = anchor.y + sin(theta) * (halfH + radial)
                let raw = CGRect(x: cx - halfW, y: cy - halfH, width: size.width, height: size.height)
                rects.append(raw)
                let clamped = clampRect(raw, to: safeRect)
                if clamped != raw {
                    rects.append(clamped)
                }
            }
        }
        return rects
    }

    private static func radialAngleSequence(count: Int) -> [CGFloat] {
        let step = (2 * CGFloat.pi) / CGFloat(count)
        var angles: [CGFloat] = [Config.topAngleRadians]
        for offset in 1 ... (count / 2) {
            angles.append(Config.topAngleRadians + CGFloat(offset) * step)
            if offset * 2 < count {
                angles.append(Config.topAngleRadians - CGFloat(offset) * step)
            }
        }
        return angles
    }

    private static func gridFallbackRect(
        anchor: CGPoint,
        size: CGSize,
        context: PlacementContext
    ) -> CGRect? {
        let safeRect = context.safeRect
        let maxOriginX = safeRect.maxX - size.width
        let maxOriginY = safeRect.maxY - size.height
        guard maxOriginX >= safeRect.minX, maxOriginY >= safeRect.minY else { return nil }

        let stepX = max(Config.minimumGridStep, size.width / Config.halfDivisor)
        let stepY = max(Config.minimumGridStep, size.height / Config.halfDivisor)
        var gridRects: [CGRect] = []

        var y = safeRect.minY
        while y <= maxOriginY + Config.distanceEpsilon {
            var x = safeRect.minX
            while x <= maxOriginX + Config.distanceEpsilon {
                gridRects.append(clampRect(CGRect(x: x, y: y, width: size.width, height: size.height), to: safeRect))
                x += stepX
            }
            y += stepY
        }

        gridRects.sort { lhs, rhs in
            hypot(lhs.midX - anchor.x, lhs.midY - anchor.y) < hypot(rhs.midX - anchor.x, rhs.midY - anchor.y)
        }

        for gap in [Config.preferredPillGap, 0] {
            if let match = firstValidRect(in: gridRects, context: context, pillGap: gap) {
                return match
            }
        }
        return nil
    }

    private static func firstValidRect(
        in candidates: [CGRect],
        context: PlacementContext,
        pillGap: CGFloat
    ) -> CGRect? {
        candidates.first { candidate in
            isWithinBounds(candidate, safeRect: context.safeRect)
                && clearsPlacedRects(candidate, placedRects: context.placedRects, gap: pillGap)
                && clearsAnchors(candidate, anchors: context.allAnchors, clearance: context.dotClearance)
        }
    }

    private static func clampRect(_ rect: CGRect, to safeRect: CGRect) -> CGRect {
        let maxX = max(safeRect.minX, safeRect.maxX - rect.width)
        let maxY = max(safeRect.minY, safeRect.maxY - rect.height)
        var x = min(max(rect.minX, safeRect.minX), maxX)
        var y = min(max(rect.minY, safeRect.minY), maxY)
        // Guard against 1-ULP floating-point overshoot so `safeRect.contains` holds strictly.
        if x + rect.width > safeRect.maxX {
            x = max(safeRect.minX, x.nextDown)
        }
        if y + rect.height > safeRect.maxY {
            y = max(safeRect.minY, y.nextDown)
        }
        return CGRect(x: x, y: y, width: rect.width, height: rect.height)
    }

    private static func isWithinBounds(_ rect: CGRect, safeRect: CGRect) -> Bool {
        rect.minX >= safeRect.minX
            && rect.minY >= safeRect.minY
            && rect.maxX <= safeRect.maxX
            && rect.maxY <= safeRect.maxY
    }

    private static func clearsPlacedRects(_ rect: CGRect, placedRects: [CGRect], gap: CGFloat) -> Bool {
        let expanded = gap > 0 ? rect.insetBy(dx: -gap, dy: -gap) : rect
        return !placedRects.contains { $0.intersects(expanded) }
    }

    private static func clearsAnchors(_ rect: CGRect, anchors: [CGPoint], clearance: CGFloat) -> Bool {
        guard clearance > 0 else { return true }
        return anchors.allSatisfy { anchor in
            distance(from: anchor, to: rect) >= clearance - Config.distanceEpsilon
        }
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}
