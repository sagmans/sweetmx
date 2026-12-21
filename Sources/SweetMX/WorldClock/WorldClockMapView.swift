// Interactive vector world map, solar terminator shading, pin pills, and Home city picker.
//
// Caches the projected Natural Earth land path across canvas size reuse so slider scrubs only
// recompute the solar terminator curve and deterministic `WorldClockPinLayout` placements.

import AppKit
import SwiftUI

/// Renders the full-bleed map canvas, solar terminator, anchor dots, placed pills, hover preview,
/// and inline Home-city chooser overlay.
struct WorldClockMapView: View {
    @Bindable var model: WorldClockModel
    let displayDate: Date

    @State private var hoveredPlacedPinID: String?
    @State private var hoveredPlacedPillWidth: CGFloat = 0
    @State private var landPathCache = LandPathCache()

    @Environment(\.locale) private var locale
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.launcherSnapshotMode) private var snapshotMode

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

    private var overlayBorderColor: Color {
        colorContrast == .increased
            ? WorldClockTokens.Palette.overlayCardBorderIncreased
            : WorldClockTokens.Palette.overlayCardBorder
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
        let homePlacedPin = placedPins.first

        ZStack(alignment: .topLeading) {
            mapCanvas(
                in: size,
                displayedCities: displayedCities,
                placedPins: placedPins
            )

            ForEach(Array(zip(displayedCities, placedPins)), id: \.0.id) { city, placed in
                if let clock = clocksByID[city.id] {
                    pinPillView(city: city, clock: clock, placed: placed, in: size)
                }
            }

            if let hovered = model.hoveredMapCity,
               !model.isHomePickerPresented,
               !model.isSearchDropdownVisible,
               hoveredPlacedPinID == nil
            {
                hoverPreviewBanner(for: hovered, in: size)
            }

            if model.isHomePickerPresented, let homePlacedPin {
                homePickerOverlay(anchoredTo: homePlacedPin.labelRect, in: size)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            MapHoverTrackingOverlay { location in
                handlePointerHover(at: location, in: size, placedPins: placedPins)
            }
        }
        .onChange(of: model.isHomePickerPresented) { _, presented in
            if presented {
                clearHoveredPin()
            }
        }
        .onChange(of: model.isSearchDropdownVisible) { _, visible in
            if visible {
                clearHoveredPin()
            }
        }
        .onChange(of: model.isPresented) { _, presented in
            if !presented {
                clearHoveredPin()
            }
        }
        .clipped()
    }

    private func mapCanvas(
        in size: CGSize,
        displayedCities: [WorldClockCity],
        placedPins: [WorldClockPinLayout.PlacedPin]
    ) -> some View {
        let landPath = landPathCache.path(for: size, projection: projection)
        let curve = SolarTerminator.curve(for: displayDate, sampleCount: WorldClockTokens.Map.terminatorSamples)
        let daylightClip = SolarTerminator.makeDaylightClipPath(curve: curve, in: size, projection: projection)
        let terminatorStroke = SolarTerminator.makeTerminatorStrokePath(curve: curve, in: size, projection: projection)
        let meridians = projection.meridianXPositions(in: size)

        return Canvas { context, canvasSize in
            drawBackdropAndLand(
                in: &context,
                size: canvasSize,
                landPath: landPath,
                daylightClip: daylightClip,
                meridians: meridians
            )
            drawTerminator(terminatorStroke, in: &context)
            drawHoverMarkerIfNeeded(in: &context, size: canvasSize, displayedCities: displayedCities)
            drawLeaderLines(for: placedPins, homeCityID: model.homeCity.id, in: &context)
            drawCityDots(for: placedPins, homeCityID: model.homeCity.id, in: &context)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .onTapGesture { location in
            handleMapTap(at: location, in: size)
        }
    }

    // MARK: - Canvas Drawing Passes

    private func drawBackdropAndLand(
        in context: inout GraphicsContext,
        size: CGSize,
        landPath: CGPath,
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
        let style = StrokeStyle(lineWidth: WorldClockTokens.Map.terminatorGlowWidth, lineCap: .round, lineJoin: .round)
        context.stroke(path, with: .color(WorldClockTokens.Palette.terminatorGlow), style: style)

        let haloStyle = StrokeStyle(lineWidth: WorldClockTokens.Map.terminatorHaloWidth, lineCap: .round, lineJoin: .round)
        context.stroke(path, with: .color(WorldClockTokens.Palette.terminatorHalo), style: haloStyle)

        let coreStyle = StrokeStyle(lineWidth: WorldClockTokens.Map.terminatorStrokeWidth, lineCap: .round, lineJoin: .round)
        context.stroke(path, with: .color(WorldClockTokens.Palette.terminatorStroke), style: coreStyle)
    }

    private func drawHoverMarkerIfNeeded(
        in context: inout GraphicsContext,
        size: CGSize,
        displayedCities: [WorldClockCity]
    ) {
        guard let hovered = model.hoveredMapCity,
              !displayedCities.contains(where: { $0.id == hovered.id })
        else { return }
        let center = projection.point(longitude: hovered.longitude, latitude: hovered.latitude, in: size)
        let ringRadius = WorldClockTokens.Map.hoverDotRingRadius
        let ringRect = CGRect(x: center.x - ringRadius, y: center.y - ringRadius, width: ringRadius * 2, height: ringRadius * 2)
        context.stroke(
            Path(ellipseIn: ringRect),
            with: .color(WorldClockTokens.Palette.hoverDot.opacity(0.65)),
            lineWidth: WorldClockTokens.Map.dotRingWidth
        )
        let dotRadius = WorldClockTokens.Map.hoverDotRadius
        let dotRect = CGRect(x: center.x - dotRadius, y: center.y - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
        context.fill(Path(ellipseIn: dotRect), with: .color(WorldClockTokens.Palette.hoverDot))
    }

    private func drawLeaderLines(
        for placedPins: [WorldClockPinLayout.PlacedPin],
        homeCityID: String,
        in context: inout GraphicsContext
    ) {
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

    private func drawCityDots(
        for placedPins: [WorldClockPinLayout.PlacedPin],
        homeCityID: String,
        in context: inout GraphicsContext
    ) {
        // Draw selected cities first so the Home anchor dot always stays visually unobstructed on top.
        for pin in placedPins where pin.id != homeCityID {
            drawDot(at: pin.anchor, isHome: false, in: &context)
        }
        if let homePin = placedPins.first(where: { $0.id == homeCityID }) {
            drawDot(at: homePin.anchor, isHome: true, in: &context)
        }
    }

    private func drawDot(
        at center: CGPoint,
        isHome: Bool,
        in context: inout GraphicsContext
    ) {
        let haloRadius = isHome ? WorldClockTokens.Map.homeDotHaloRadius : WorldClockTokens.Map.cityDotHaloRadius
        let dotRadius = isHome ? WorldClockTokens.Map.homeDotRadius : WorldClockTokens.Map.cityDotRadius
        let fill = isHome ? WorldClockTokens.Palette.homeDot : WorldClockTokens.Palette.cityDot
        let halo = isHome ? WorldClockTokens.Palette.homeDotHalo : WorldClockTokens.Palette.cityDotHalo

        let haloRect = CGRect(
            x: center.x - haloRadius,
            y: center.y - haloRadius,
            width: haloRadius * 2,
            height: haloRadius * 2
        )
        context.fill(Path(ellipseIn: haloRect), with: .color(halo))

        let dotRect = CGRect(
            x: center.x - dotRadius,
            y: center.y - dotRadius,
            width: dotRadius * 2,
            height: dotRadius * 2
        )
        let dotPath = Path(ellipseIn: dotRect)
        context.fill(dotPath, with: .color(fill))
        context.stroke(dotPath, with: .color(WorldClockTokens.Palette.dotRing), lineWidth: WorldClockTokens.Map.dotRingWidth)
    }

    // MARK: - Pin Pills & Overlays

    private func pinPillView(
        city: WorldClockCity,
        clock: WorldClockDisplayedClock,
        placed: WorldClockPinLayout.PlacedPin,
        in size: CGSize
    ) -> some View {
        let isHome = city.id == model.homeCity.id
        let isHovered = hoveredPlacedPinID == city.id
            && !model.isHomePickerPresented
            && !model.isSearchDropdownVisible
        let subtitle = Self.pillSubtitle(city: city, clock: clock, isHome: isHome, expanded: isHovered)
        let origin = pillOrigin(for: placed, isHovered: isHovered, in: size)

        return CityPinPill(
            city: city,
            clock: clock,
            subtitle: subtitle,
            isHome: isHome,
            isHovered: isHovered,
            colorContrast: colorContrast,
            onTapHome: { model.toggleMapCity(city) },
            onRemove: {
                if hoveredPlacedPinID == city.id {
                    clearHoveredPin()
                }
                model.removeCity(id: city.id)
            }
        )
        .frame(
            width: isHovered ? nil : placed.labelRect.width,
            height: placed.labelRect.height
        )
        .frame(
            minWidth: placed.labelRect.width,
            maxWidth: isHovered
                ? WorldClockTokens.Map.pillMaxWidth + WorldClockTokens.Map.pillHoverExtraWidth
                : placed.labelRect.width
        )
        .fixedSize(horizontal: isHovered, vertical: false)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if hoveredPlacedPinID == city.id {
                hoveredPlacedPillWidth = newWidth
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(WorldClockTokens.Identifier.pin(city.id))
        .accessibilityLabel(Self.pinAccessibilityLabel(city: city, clock: clock, isHome: isHome))
        .accessibilityAction(named: WorldClockTokens.Copy.removePinLabel(city.name)) {
            if !isHome {
                model.removeCity(id: city.id)
            }
        }
        // Offset inside the topLeading ZStack rather than `.position(...)` so each pill's layout and
        // accessibility bounds stay tight around the pill itself.
        .offset(x: origin.x, y: origin.y)
        .zIndex(isHovered ? WorldClockTokens.Map.pillHoveredZIndex : WorldClockTokens.Map.pillDefaultZIndex)
    }

    private func hoverPreviewBanner(for city: WorldClockCity, in size: CGSize) -> some View {
        let clock = model.displayedClock(for: city, locale: locale, at: displayDate)
        let actionText: String = if city.id == model.homeCity.id {
            WorldClockTokens.Copy.homeBadge
        } else if model.selectedCities.contains(where: { $0.id == city.id }) {
            WorldClockTokens.Copy.clickToRemove
        } else {
            WorldClockTokens.Copy.clickToAdd
        }
        let shape = Capsule()

        return HStack(spacing: WorldClockTokens.Map.pillHeaderSpacing) {
            if actionText == WorldClockTokens.Copy.clickToAdd {
                Image(systemName: WorldClockTokens.Symbol.addPin)
                    .font(.system(size: WorldClockTokens.Map.hoverPreviewIconSize, weight: .semibold))
                    .foregroundStyle(DesignTokens.Palette.appInk)
            }
            Text("\(city.name)\(WorldClockTokens.Copy.cityCountrySeparator)\(city.country)")
                .font(WorldClockTokens.Typography.hoverTitle)
                .foregroundStyle(.primary)
            Text("\(WorldClockTokens.Copy.separator)\(clock.timeZoneAbbreviation)\(WorldClockTokens.Copy.separator)\(clock.formattedTime)\(WorldClockTokens.Copy.separator)\(actionText)")
                .font(WorldClockTokens.Typography.hoverMeta)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, WorldClockTokens.Map.hoverPreviewHorizontalPadding)
        .padding(.vertical, WorldClockTokens.Map.hoverPreviewVerticalPadding)
        .overlayCardSurface(
            in: shape,
            snapshotMode: snapshotMode,
            reduceTransparency: reduceTransparency,
            borderColor: overlayBorderColor
        )
        .padding(.bottom, WorldClockTokens.Map.hoverPreviewBottomMargin)
        .frame(width: size.width, height: size.height, alignment: .bottom)
        .zIndex(WorldClockTokens.Map.pillHoveredZIndex)
        .allowsHitTesting(false)
    }

    private func homePickerOverlay(anchoredTo homeRect: CGRect, in size: CGSize) -> some View {
        let candidates = WorldClockCatalog.cities(inTimeZone: model.homeTimeZone.identifier)
        let options = candidates.isEmpty ? [model.homeCity] : candidates
        let width = WorldClockTokens.Layout.homePickerWidth
        let margin = WorldClockTokens.Layout.homePickerMargin
        let maxHeight = min(
            WorldClockTokens.Layout.homePickerMaxHeight,
            max(WorldClockTokens.Layout.homePickerMinHeight, size.height - margin * 2)
        )
        let originX = min(max(homeRect.midX - width / 2, margin), max(margin, size.width - margin - width))
        let showBelow = homeRect.maxY + WorldClockTokens.Map.homeArrowOffsetY + maxHeight <= size.height - margin
        let topY = showBelow
            ? homeRect.maxY + WorldClockTokens.Map.homeArrowOffsetY
            : max(margin, homeRect.minY - WorldClockTokens.Map.homeArrowOffsetY - maxHeight)
        let originY = min(topY, max(margin, size.height - margin - maxHeight))
        let shape = RoundedRectangle(cornerRadius: WorldClockTokens.Layout.homePickerCornerRadius)

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(WorldClockTokens.Copy.homePickerTitle)
                    .font(WorldClockTokens.Typography.homePickerHeader)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text(model.homeTimeZone.identifier)
                    .font(WorldClockTokens.Typography.dropdownCountry)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, WorldClockTokens.Layout.dropdownRowHorizontalPadding)
            .padding(.vertical, WorldClockTokens.Layout.dropdownRowVerticalPadding)

            Divider()

            ScrollView {
                LazyVStack(spacing: WorldClockTokens.Layout.dropdownRowSpacing) {
                    ForEach(options) { candidate in
                        HomePickerOptionRow(
                            city: candidate,
                            isSelected: candidate.id == model.homeCity.id,
                            onSelect: { model.setHomeCity(candidate) }
                        )
                    }
                }
                .padding(WorldClockTokens.Layout.homePickerPadding)
            }
            .frame(maxHeight: maxHeight - WorldClockTokens.Layout.homePickerChromeHeight)

            Divider()

            Button {
                model.resetHomeCityToAutomatic()
            } label: {
                HStack(spacing: WorldClockTokens.Map.pillHeaderSpacing) {
                    Image(systemName: WorldClockTokens.Symbol.resetAuto)
                    Text(WorldClockTokens.Copy.resetHomeAutomatic)
                    Spacer(minLength: 0)
                }
                .font(WorldClockTokens.Typography.homePickerRow)
                .padding(.horizontal, WorldClockTokens.Layout.dropdownRowHorizontalPadding)
                .padding(.vertical, WorldClockTokens.Layout.dropdownRowVerticalPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.preferredHomeCityID == nil)
            .foregroundStyle(model.preferredHomeCityID == nil ? .tertiary : .primary)
        }
        .frame(width: width)
        .overlayCardSurface(
            in: shape,
            snapshotMode: snapshotMode,
            reduceTransparency: reduceTransparency,
            borderColor: overlayBorderColor
        )
        .shadow(
            color: .black.opacity(WorldClockTokens.Layout.overlayShadowOpacity),
            radius: WorldClockTokens.Layout.overlayShadowRadius,
            y: WorldClockTokens.Layout.overlayShadowY
        )
        .accessibilityIdentifier(WorldClockTokens.Identifier.homePicker)
        .offset(x: originX, y: originY)
        .zIndex(WorldClockTokens.Map.pillHoveredZIndex + WorldClockTokens.Layout.homePickerZIndexOffset)
    }

    // MARK: - Pointer & Placement Logic

    private func clearHoveredPin() {
        hoveredPlacedPinID = nil
        hoveredPlacedPillWidth = 0
    }

    private func pillOrigin(
        for placed: WorldClockPinLayout.PlacedPin,
        isHovered: Bool,
        in size: CGSize
    ) -> CGPoint {
        guard isHovered else {
            return placed.labelRect.origin
        }
        return hoveredPillFrame(for: placed, in: size).origin
    }

    private func hoveredPillFrame(for placed: WorldClockPinLayout.PlacedPin, in size: CGSize) -> CGRect {
        let expandedWidth = max(placed.labelRect.width, hoveredPlacedPillWidth)
        let maxOriginX = max(
            WorldClockTokens.Map.pillWidthSafetyMargin,
            size.width - WorldClockTokens.Map.pillWidthSafetyMargin - expandedWidth
        )
        let originX = max(WorldClockTokens.Map.pillWidthSafetyMargin, min(placed.labelRect.minX, maxOriginX))
        return CGRect(
            x: originX,
            y: placed.labelRect.minY,
            width: expandedWidth,
            height: placed.labelRect.height
        )
    }

    private func handlePointerHover(
        at location: CGPoint?,
        in size: CGSize,
        placedPins: [WorldClockPinLayout.PlacedPin]
    ) {
        guard let location,
              !model.isHomePickerPresented,
              !model.isSearchDropdownVisible
        else {
            clearHoveredPin()
            model.hoveredMapCity = nil
            return
        }
        if let currentHoveredID = hoveredPlacedPinID,
           let currentPlaced = placedPins.first(where: { $0.id == currentHoveredID }),
           hoveredPillFrame(for: currentPlaced, in: size).contains(location)
        {
            model.hoveredMapCity = nil
            return
        }
        if let hitPin = placedPins.last(where: { $0.labelRect.contains(location) }) {
            if hoveredPlacedPinID != hitPin.id {
                hoveredPlacedPillWidth = hitPin.labelRect.width
                hoveredPlacedPinID = hitPin.id
            }
            model.hoveredMapCity = nil
            return
        }
        clearHoveredPin()
        model.hoveredMapCity = WorldClockCatalog.nearestCity(
            at: location,
            in: size,
            projection: projection,
            maxDistance: WorldClockTokens.Map.hoverHitRadius
        )
    }

    private func handleMapTap(at location: CGPoint, in size: CGSize) {
        if model.isHomePickerPresented {
            model.isHomePickerPresented = false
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

    private func computePlacedPins(
        cities: [WorldClockCity],
        clocksByID: [String: WorldClockDisplayedClock],
        in size: CGSize
    ) -> [WorldClockPinLayout.PlacedPin] {
        let inputs = cities.map { city in
            let isHome = city.id == model.homeCity.id
            let clock = clocksByID[city.id] ?? model.displayedClock(for: city, locale: locale, at: displayDate)
            let anchor = projection.point(longitude: city.longitude, latitude: city.latitude, in: size)
            let pillSize = Self.measurePillSize(city: city, clock: clock, isHome: isHome)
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

    private static func pillSubtitle(
        city: WorldClockCity,
        clock: WorldClockDisplayedClock,
        isHome: Bool,
        expanded: Bool
    ) -> String {
        let sep = WorldClockTokens.Copy.separator
        if isHome {
            return expanded
                ? "\(city.country)\(sep)\(clock.timeZoneAbbreviation)\(sep)\(WorldClockTokens.Copy.homeBadge)"
                : "\(city.country)\(sep)\(WorldClockTokens.Copy.homeBadge)"
        }
        let base = expanded
            ? "\(city.country)\(sep)\(clock.timeZoneAbbreviation)\(sep)\(clock.offsetLabel)"
            : "\(city.country)\(sep)\(clock.offsetLabel)"
        if clock.dayDeltaLabel == WorldClockTokens.Copy.today {
            return base
        }
        return "\(base)\(sep)\(clock.dayDeltaLabel)"
    }

    private static func measurePillSize(
        city: WorldClockCity,
        clock: WorldClockDisplayedClock,
        isHome: Bool
    ) -> CGSize {
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: WorldClockTokens.Typography.pinTitleNSFont]
        let timeAttrs: [NSAttributedString.Key: Any] = [.font: WorldClockTokens.Typography.pinTimeNSFont]
        let metaAttrs: [NSAttributedString.Key: Any] = [.font: WorldClockTokens.Typography.pinMetaNSFont]

        let cityWidth = NSAttributedString(string: city.name, attributes: titleAttrs).size().width
        let timeWidth = NSAttributedString(string: clock.formattedTime, attributes: timeAttrs).size().width
        let homeIndicator = isHome ? (WorldClockTokens.Map.pillHomeIndicatorSize + WorldClockTokens.Map.pillHomeSpacing) : 0
        let topLineWidth = homeIndicator + cityWidth + WorldClockTokens.Map.pillMinTitleGap + timeWidth

        let subtitle = pillSubtitle(city: city, clock: clock, isHome: isHome, expanded: false)
        let metaWidth = NSAttributedString(string: subtitle, attributes: metaAttrs).size().width

        let contentWidth = ceil(max(topLineWidth, metaWidth))
            + WorldClockTokens.Map.pillHorizontalPadding * 2
            + WorldClockTokens.Map.pillWidthSafetyMargin
        let clampedWidth = min(max(contentWidth, WorldClockTokens.Map.pillMinWidth), WorldClockTokens.Map.pillMaxWidth)
        return CGSize(width: clampedWidth, height: WorldClockTokens.Map.pillHeight)
    }

    private static func pinAccessibilityLabel(
        city: WorldClockCity,
        clock: WorldClockDisplayedClock,
        isHome: Bool
    ) -> String {
        let role = isHome ? WorldClockTokens.Copy.homeBadge : clock.offsetLabel
        return "\(city.name), \(city.country), \(clock.formattedTime), \(clock.timeZoneAbbreviation), \(role), \(clock.dayDeltaLabel)"
    }
}

/// Renders one city pill card directly on the map canvas with Home accenting and hover removal.
private struct CityPinPill: View {
    let city: WorldClockCity
    let clock: WorldClockDisplayedClock
    let subtitle: String
    let isHome: Bool
    let isHovered: Bool
    let colorContrast: ColorSchemeContrast
    let onTapHome: () -> Void
    let onRemove: () -> Void

    private var borderColor: Color {
        switch (isHome, colorContrast == .increased) {
        case (true, true): WorldClockTokens.Palette.homePillBorderIncreased
        case (true, false): WorldClockTokens.Palette.homePillBorder
        case (false, true): WorldClockTokens.Palette.pillBorderIncreased
        case (false, false): WorldClockTokens.Palette.pillBorder
        }
    }

    private var borderWidth: CGFloat {
        colorContrast == .increased
            ? WorldClockTokens.Map.pillIncreasedBorderWidth
            : WorldClockTokens.Map.pillBorderWidth
    }

    private var pillShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: WorldClockTokens.Map.pillCornerRadius)
    }

    var body: some View {
        if isHome {
            Button(action: onTapHome) {
                pillBody
            }
            .buttonStyle(.plain)
        } else {
            pillBody
                // Absorb pointer taps on non-home pill bodies so map click-to-add never triggers beneath them.
                .onTapGesture {}
        }
    }

    private var pillBody: some View {
        VStack(alignment: .leading, spacing: WorldClockTokens.Map.pillLineSpacing) {
            HStack(spacing: WorldClockTokens.Map.pillHeaderSpacing) {
                if isHome {
                    Circle()
                        .fill(WorldClockTokens.Palette.homeDot)
                        .frame(
                            width: WorldClockTokens.Map.pillHomeIndicatorSize,
                            height: WorldClockTokens.Map.pillHomeIndicatorSize
                        )
                }
                Text(city.name)
                    .font(WorldClockTokens.Typography.pinCity)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if isHovered {
                    Spacer(minLength: WorldClockTokens.Map.pillMinTitleGap)
                        .frame(maxWidth: WorldClockTokens.Map.hoveredTitleMaxGap)
                } else {
                    Spacer(minLength: WorldClockTokens.Map.pillMinTitleGap)
                }
                Text(clock.formattedTime)
                    .font(WorldClockTokens.Typography.pinTime)
                    .foregroundStyle(isHome ? WorldClockTokens.Palette.homeDot : .primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if !isHome, isHovered {
                    Button(action: onRemove) {
                        Image(systemName: WorldClockTokens.Symbol.close)
                            .font(.system(size: WorldClockTokens.Map.removeIconFontSize, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(
                                width: WorldClockTokens.Map.pillRemoveButtonSize,
                                height: WorldClockTokens.Map.pillRemoveButtonSize
                            )
                            .background(WorldClockTokens.Palette.removeButtonFill, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(WorldClockTokens.Copy.removePinLabel(city.name))
                }
            }
            Text(subtitle)
                .font(WorldClockTokens.Typography.pinMeta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, WorldClockTokens.Map.pillHorizontalPadding)
        .padding(.vertical, WorldClockTokens.Map.pillVerticalPadding)
        .background(
            isHovered ? WorldClockTokens.Palette.pillHoveredFill : WorldClockTokens.Palette.pillFill,
            in: pillShape
        )
        .overlay {
            pillShape
                .strokeBorder(borderColor, lineWidth: borderWidth)
                .allowsHitTesting(false)
        }
        .contentShape(pillShape)
    }
}

/// Option row inside the inline Home-city chooser popover.
private struct HomePickerOptionRow: View {
    let city: WorldClockCity
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: WorldClockTokens.Map.pillHeaderSpacing) {
                Image(systemName: WorldClockTokens.Symbol.checkmark)
                    .font(WorldClockTokens.Typography.closeIcon)
                    .foregroundStyle(WorldClockTokens.Palette.homeDot)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: WorldClockTokens.Layout.searchIconWidth)
                Text(city.name)
                    .font(WorldClockTokens.Typography.homePickerRow)
                    .foregroundStyle(.primary)
                Text(city.country)
                    .font(WorldClockTokens.Typography.dropdownCountry)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, WorldClockTokens.Layout.dropdownRowHorizontalPadding)
            .padding(.vertical, WorldClockTokens.Layout.dropdownRowVerticalPadding)
            .background(
                isSelected ? WorldClockTokens.Palette.dropdownSelectionFill : .clear,
                in: RoundedRectangle(cornerRadius: WorldClockTokens.Layout.dropdownRowCornerRadius)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Caches the projected Natural Earth land `CGPath` for the latest canvas size to keep slider scrubs fast.
private final class LandPathCache {
    private var cachedSize: CGSize = .zero
    private var cachedPath = CGMutablePath() as CGPath

    func path(for size: CGSize, projection: WorldClockProjection) -> CGPath {
        if cachedSize == size, !cachedPath.isEmpty {
            return cachedPath
        }
        let rebuilt = WorldClockMapData.makeLandPath(in: size, projection: projection)
        cachedSize = size
        cachedPath = rebuilt
        return rebuilt
    }
}

extension View {
    /// Applies a frosted overlay card surface that swaps cleanly to opaque fills in snapshot or
    /// Reduce Transparency mode.
    @ViewBuilder
    func overlayCardSurface(
        in shape: some InsettableShape,
        snapshotMode: Bool,
        reduceTransparency: Bool,
        borderColor: Color
    ) -> some View {
        let base = background(WorldClockTokens.Palette.overlayCardFill, in: shape)
            .overlay {
                shape
                    .strokeBorder(borderColor, lineWidth: DesignTokens.Metrics.hairline)
                    .allowsHitTesting(false)
            }
        if snapshotMode || reduceTransparency {
            base
        } else {
            base.glassEffect(.regular, in: shape)
        }
    }
}

/// Bridges AppKit `activeAlways` pointer tracking into the map overlay because SwiftUI `.onHover`
/// ignores pointer movement while a `.nonactivatingPanel` keeps the foreground app inactive.
private struct MapHoverTrackingOverlay: NSViewRepresentable {
    let onHoverLocationChanged: (CGPoint?) -> Void

    func makeNSView(context _: Context) -> HoverTrackingNSView {
        HoverTrackingNSView(onHoverLocationChanged: onHoverLocationChanged)
    }

    func updateNSView(_ nsView: HoverTrackingNSView, context _: Context) {
        nsView.onHoverLocationChanged = onHoverLocationChanged
    }
}

/// Pass-through flipped tracking view that forwards pointer coordinates inside the map canvas even
/// when SweetMX is not the active application.
private final class HoverTrackingNSView: NSView {
    var onHoverLocationChanged: (CGPoint?) -> Void
    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool {
        true
    }

    init(onHoverLocationChanged: @escaping (CGPoint?) -> Void) {
        self.onHoverLocationChanged = onHoverLocationChanged
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        if window != nil {
            updateTrackingAreas()
        } else if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
    }

    override func layout() {
        super.layout()
        if trackingArea == nil, window != nil {
            updateTrackingAreas()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        forward(event: event)
    }

    override func mouseEntered(with event: NSEvent) {
        forward(event: event)
    }

    override func mouseExited(with _: NSEvent) {
        onHoverLocationChanged(nil)
    }

    private func forward(event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        guard bounds.contains(localPoint) else {
            onHoverLocationChanged(nil)
            return
        }
        onHoverLocationChanged(localPoint)
    }
}
