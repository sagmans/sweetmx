// Interactive vector world map, solar terminator shading, pin layer, and overlays for World Clock.
//
// Isolates the heavy Natural Earth land path, solar terminator curve, and leader/dot `Canvas` inside
// `WorldClockMapBackdropCanvas` so pointer hover updates never recompute pin layouts or geometry.

import SwiftUI

/// Renders the cropped equirectangular world map, solar terminator, city pin pills, hover previews,
/// and inline Home-city chooser popover.
struct WorldClockMapView: View {
    @Bindable var model: WorldClockModel
    let displayDate: Date

    @State private var landPathCache = LandPathCache()
    @Environment(\.locale) private var locale
    @Environment(\.colorSchemeContrast) private var colorContrast

    private var projection: WorldClockProjection {
        WorldClockProjection()
    }

    private var meridianOpacity: Double {
        DesignTokens.contrast(
            WorldClockTokens.Palette.meridianOpacity,
            increased: WorldClockTokens.Palette.increasedMeridianOpacity,
            contrast: colorContrast
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            if size.width > 0, size.height > 0 {
                mapContent(in: size)
            }
        }
        .accessibilityIdentifier(WorldClockTokens.Identifier.map)
        .accessibilityLabel(WorldClockTokens.Copy.mapLabel)
        .accessibilityHint(WorldClockTokens.Copy.mapHelp)
    }

    @ViewBuilder
    private func mapContent(in size: CGSize) -> some View {
        let displayedCities = [model.homeCity] + model.selectedCities
        let clocksByID = Dictionary(
            uniqueKeysWithValues: displayedCities.map { city in
                (city.id, model.displayedClock(for: city, locale: locale, at: displayDate))
            }
        )
        let placedPins = computePlacedPins(cities: displayedCities, clocksByID: clocksByID, in: size)
        let landPath = landPathCache.path(for: size, projection: projection)

        ZStack(alignment: .topLeading) {
            WorldClockMapBackdropCanvas(
                size: size,
                landPath: landPath,
                projection: projection,
                displayDate: displayDate,
                meridianOpacity: meridianOpacity,
                homeCityID: model.homeCity.id,
                placedPins: placedPins
            )

            WorldClockMapInteractiveOverlay(
                model: model,
                displayedCities: displayedCities,
                clocksByID: clocksByID,
                placedPins: placedPins,
                displayDate: displayDate,
                projection: projection,
                size: size
            )
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func computePlacedPins(
        cities: [WorldClockCity],
        clocksByID: [String: WorldClockDisplayedClock],
        in size: CGSize
    ) -> [WorldClockPinLayout.PlacedPin] {
        let inputs = cities.map { city in
            let isHome = city.id == model.homeCity.id
            let clock = clocksByID[city.id] ?? model.displayedClock(for: city, locale: locale, at: displayDate)
            let anchor = projection.point(longitude: city.longitude, latitude: city.latitude, in: size)
            let pillSize = WorldClockCityPinMetrics.measurePillSize(city: city, clock: clock, isHome: isHome)
            return WorldClockPinLayout.PinInput(
                id: city.id,
                anchor: anchor,
                labelSize: pillSize,
                priority: isHome ? WorldClockTokens.Map.homePinPriority : WorldClockTokens.Map.selectedPinPriority
            )
        }
        return WorldClockPinLayout.layout(
            inputs,
            in: CGRect(origin: .zero, size: size),
            inset: WorldClockTokens.Map.pinInset,
            dotClearance: WorldClockTokens.Map.pinDotClearance
        )
    }
}

/// Pure geometric map canvas independent of hover state so pointer motion causes zero path redraws.
private struct WorldClockMapBackdropCanvas: View {
    let size: CGSize
    let landPath: CGPath
    let projection: WorldClockProjection
    let displayDate: Date
    let meridianOpacity: Double
    let homeCityID: String
    let placedPins: [WorldClockPinLayout.PlacedPin]

    var body: some View {
        let curve = SolarTerminator.curve(for: displayDate, sampleCount: WorldClockTokens.Map.terminatorSamples)
        let daylightClip = SolarTerminator.makeDaylightClipPath(curve: curve, in: size, projection: projection)
        let terminatorStroke = SolarTerminator.makeTerminatorStrokePath(curve: curve, in: size, projection: projection)
        let meridians = projection.meridianXPositions(in: size)

        Canvas { context, canvasSize in
            drawBackdropAndLand(
                in: &context,
                size: canvasSize,
                daylightClip: daylightClip,
                meridians: meridians
            )
            drawTerminator(terminatorStroke, in: &context)
            drawLeaderLines(in: &context)
            drawCityDots(in: &context)
        }
        .frame(width: size.width, height: size.height)
    }

    private func drawBackdropAndLand(
        in context: inout GraphicsContext,
        size: CGSize,
        daylightClip: CGPath,
        meridians: [CGFloat]
    ) {
        let canvasRect = CGRect(origin: .zero, size: size)
        context.fill(Path(canvasRect), with: .color(WorldClockTokens.Palette.ocean))

        context.drawLayer { daylightLayer in
            daylightLayer.clip(to: Path(daylightClip))
            daylightLayer.fill(Path(canvasRect), with: .color(WorldClockTokens.Palette.daylightOcean))
        }

        let meridianColor = WorldClockTokens.Palette.meridian.opacity(meridianOpacity)
        for xPos in meridians {
            var line = Path()
            line.move(to: CGPoint(x: xPos, y: 0))
            line.addLine(to: CGPoint(x: xPos, y: size.height))
            context.stroke(line, with: .color(meridianColor), lineWidth: WorldClockTokens.Map.meridianLineWidth)
        }

        let landShape = Path(landPath)
        context.fill(landShape, with: .color(WorldClockTokens.Palette.nightLand))
        context.stroke(landShape, with: .color(WorldClockTokens.Palette.nightLandStroke), lineWidth: WorldClockTokens.Map.landStrokeWidth)

        context.drawLayer { daylightLayer in
            daylightLayer.clip(to: Path(daylightClip))
            daylightLayer.fill(landShape, with: .color(WorldClockTokens.Palette.daylightLand))
            daylightLayer.stroke(
                landShape,
                with: .color(WorldClockTokens.Palette.daylightLandStroke),
                lineWidth: WorldClockTokens.Map.landStrokeWidth
            )
        }
    }

    private func drawTerminator(_ strokePath: CGPath, in context: inout GraphicsContext) {
        let path = Path(strokePath)
        let layers: [(CGFloat, Color)] = [
            (WorldClockTokens.Map.terminatorGlowWidth, WorldClockTokens.Palette.terminatorGlow),
            (WorldClockTokens.Map.terminatorHaloWidth, WorldClockTokens.Palette.terminatorHalo),
            (WorldClockTokens.Map.terminatorStrokeWidth, WorldClockTokens.Palette.terminatorStroke),
        ]
        for (width, color) in layers {
            let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
            context.stroke(path, with: .color(color), style: style)
        }
    }

    private func drawLeaderLines(in context: inout GraphicsContext) {
        for pin in placedPins where pin.needsLeaderLine {
            let clampedX = min(max(pin.anchor.x, pin.labelRect.minX), pin.labelRect.maxX)
            let clampedY = min(max(pin.anchor.y, pin.labelRect.minY), pin.labelRect.maxY)
            var leader = Path()
            leader.move(to: pin.anchor)
            leader.addLine(to: CGPoint(x: clampedX, y: clampedY))
            let color = pin.id == homeCityID
                ? WorldClockTokens.Palette.homeLeaderLine
                : WorldClockTokens.Palette.leaderLine
            context.stroke(leader, with: .color(color), lineWidth: WorldClockTokens.Map.leaderLineWidth)
        }
    }

    private func drawCityDots(in context: inout GraphicsContext) {
        // Draw selected cities first so the Home anchor dot always stays visually unobstructed on top.
        for pin in placedPins where pin.id != homeCityID {
            drawDot(at: pin.anchor, isHome: false, in: &context)
        }
        if let homePin = placedPins.first(where: { $0.id == homeCityID }) {
            drawDot(at: homePin.anchor, isHome: true, in: &context)
        }
    }

    private func drawDot(at center: CGPoint, isHome: Bool, in context: inout GraphicsContext) {
        let haloRadius = isHome ? WorldClockTokens.Map.homeDotHaloRadius : WorldClockTokens.Map.cityDotHaloRadius
        let dotRadius = isHome ? WorldClockTokens.Map.homeDotRadius : WorldClockTokens.Map.cityDotRadius
        let fill = isHome ? WorldClockTokens.Palette.homeDot : WorldClockTokens.Palette.cityDot
        let halo = isHome ? WorldClockTokens.Palette.homeDotHalo : WorldClockTokens.Palette.cityDotHalo

        context.fill(Path(ellipseIn: circleRect(center: center, radius: haloRadius)), with: .color(halo))
        let dotPath = Path(ellipseIn: circleRect(center: center, radius: dotRadius))
        context.fill(dotPath, with: .color(fill))
        context.stroke(dotPath, with: .color(WorldClockTokens.Palette.dotRing), lineWidth: WorldClockTokens.Map.dotRingWidth)
    }
}

/// Interactive pin, hover marker, tap target, and Home-picker overlay isolated from map geometry drawing.
private struct WorldClockMapInteractiveOverlay: View {
    private enum HoverTarget: Equatable {
        case pin(String)
        case catalogCity(WorldClockCity)
    }

    @Bindable var model: WorldClockModel
    let displayedCities: [WorldClockCity]
    let clocksByID: [String: WorldClockDisplayedClock]
    let placedPins: [WorldClockPinLayout.PlacedPin]
    let displayDate: Date
    let projection: WorldClockProjection
    let size: CGSize

    @State private var hoverTarget: HoverTarget?
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canHover: Bool {
        model.isPresented && !model.isHomePickerPresented && !model.isSearchDropdownVisible
    }

    private var effectiveHoverTarget: HoverTarget? {
        canHover ? hoverTarget : nil
    }

    private var hoveredCatalogCity: WorldClockCity? {
        guard case let .catalogCity(city) = effectiveHoverTarget else { return nil }
        return city
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    handleMapTap(at: location)
                }

            if let hoveredCatalogCity,
               !displayedCities.contains(where: { $0.id == hoveredCatalogCity.id })
            {
                hoverMarkerOverlay(for: hoveredCatalogCity)
            }

            ForEach(Array(zip(displayedCities, placedPins)), id: \.0.id) { city, placed in
                if let clock = clocksByID[city.id] {
                    WorldClockCityPinView(
                        city: city,
                        clock: clock,
                        placed: placed,
                        isHome: city.id == model.homeCity.id,
                        isHovered: effectiveHoverTarget == .pin(city.id),
                        canvasSize: size,
                        onTapHome: { model.toggleMapCity(city) },
                        onRemove: {
                            if hoverTarget == .pin(city.id) {
                                hoverTarget = nil
                            }
                            model.removeCity(id: city.id)
                        }
                    )
                }
            }

            if let hoveredCatalogCity {
                hoverPreviewBanner(for: hoveredCatalogCity)
            }

            if model.isHomePickerPresented, let homePin = placedPins.first {
                WorldClockHomePickerOverlay(
                    homeCity: model.homeCity,
                    preferredHomeCityID: model.preferredHomeCityID,
                    homeTimeZoneIdentifier: model.homeTimeZone.identifier,
                    candidates: WorldClockCatalog.cities(inTimeZone: model.homeTimeZone.identifier),
                    homeRect: homePin.labelRect,
                    canvasSize: size,
                    onSelect: { model.setHomeCity($0) },
                    onResetAutomatic: { model.resetHomeCityToAutomatic() }
                )
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            MapHoverTrackingOverlay { location in
                handlePointerHover(at: location)
            }
        }
        .onChange(of: canHover) { _, allowed in
            if !allowed {
                hoverTarget = nil
            }
        }
    }

    private func hoverMarkerOverlay(for city: WorldClockCity) -> some View {
        let center = projection.point(longitude: city.longitude, latitude: city.latitude, in: size)
        return Canvas { context, _ in
            let ringRect = circleRect(center: center, radius: WorldClockTokens.Map.hoverDotRingRadius)
            context.stroke(
                Path(ellipseIn: ringRect),
                with: .color(WorldClockTokens.Palette.hoverDot.opacity(WorldClockTokens.Palette.hoverDotRingOpacity)),
                lineWidth: WorldClockTokens.Map.dotRingWidth
            )
            let dotRect = circleRect(center: center, radius: WorldClockTokens.Map.hoverDotRadius)
            context.fill(Path(ellipseIn: dotRect), with: .color(WorldClockTokens.Palette.hoverDot))
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    private func hoverPreviewBanner(for city: WorldClockCity) -> some View {
        let clock = model.displayedClock(for: city, locale: locale, at: displayDate)
        let actionText: String = if city.id == model.homeCity.id {
            WorldClockTokens.Copy.homeBadge
        } else if model.selectedCities.contains(where: { $0.id == city.id }) {
            WorldClockTokens.Copy.clickToRemove
        } else {
            WorldClockTokens.Copy.clickToAdd
        }
        return WorldClockHoverPreviewBanner(
            city: city,
            clock: clock,
            actionText: actionText,
            canvasSize: size
        )
    }

    private func handlePointerHover(at location: CGPoint?) {
        guard canHover, let location else {
            hoverTarget = nil
            return
        }
        if case let .pin(currentHoveredID) = hoverTarget,
           let currentPlaced = placedPins.first(where: { $0.id == currentHoveredID }),
           let currentCity = displayedCities.first(where: { $0.id == currentHoveredID }),
           let clock = clocksByID[currentHoveredID]
        {
            let expandedRect = WorldClockCityPinMetrics.hoveredPillFrame(
                for: currentPlaced,
                city: currentCity,
                clock: clock,
                isHome: currentCity.id == model.homeCity.id,
                in: size
            )
            if expandedRect.contains(location) {
                return
            }
        }
        if let hitPin = placedPins.last(where: { $0.labelRect.contains(location) }) {
            hoverTarget = .pin(hitPin.id)
            return
        }
        if let nearest = WorldClockCatalog.nearestCity(
            at: location,
            in: size,
            projection: projection,
            maxDistance: WorldClockTokens.Map.hoverHitRadius
        ) {
            hoverTarget = .catalogCity(nearest)
        } else {
            hoverTarget = nil
        }
    }

    private func handleMapTap(at location: CGPoint) {
        if model.isHomePickerPresented {
            model.dismissHomePicker()
            return
        }
        if model.isSearchDropdownVisible {
            model.setSearchQuery("")
            return
        }
        guard let city = WorldClockCatalog.nearestCity(
            at: location,
            in: size,
            projection: projection,
            maxDistance: WorldClockTokens.Map.hoverHitRadius
        ) else {
            return
        }
        withAnimation(DesignTokens.motion(DesignTokens.Motion.selection, reduceMotion: reduceMotion)) {
            model.toggleMapCity(city)
        }
    }
}

private func circleRect(center: CGPoint, radius: CGFloat) -> CGRect {
    CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
}

/// Caches the projected Natural Earth land `CGPath` for `(size, projection)` to keep slider scrubs fast.
private final class LandPathCache {
    private var cachedSize: CGSize = .zero
    private var cachedProjection: WorldClockProjection?
    private var cachedPath = CGMutablePath() as CGPath

    func path(for size: CGSize, projection: WorldClockProjection) -> CGPath {
        if cachedSize == size, cachedProjection == projection, !cachedPath.isEmpty {
            return cachedPath
        }
        let rebuilt = WorldClockMapData.makeLandPath(in: size, projection: projection)
        cachedSize = size
        cachedProjection = projection
        cachedPath = rebuilt
        return rebuilt
    }
}
