// Map pin pill card view and deterministic pill text/frame sizing for World Clock.
//
// Co-locates `CityPinPill` layout proportions with `measurePillSize` so placed labels and
// expanded hover pills expand cleanly without SwiftUI `.onGeometryChange` layout feedback loops.

import AppKit
import SwiftUI

/// Placed pin pairing a catalog city, live/preview readout, layout geometry, and Home role.
struct WorldClockRenderedPin: Identifiable {
    let city: WorldClockCity
    let clock: WorldClockDisplayedClock
    let placed: WorldClockPinLayout.PlacedPin
    let isHome: Bool

    var id: String {
        city.id
    }
}

/// Pure typography metrics, subtitle formatting, and bounded frames for placed city pin pills.
enum WorldClockCityPinMetrics {
    /// Formats the compact or hover-expanded secondary line below the city name and clock.
    static func pillSubtitle(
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

    /// Deterministically computes compact or hover-expanded pill dimensions using matching AppKit fonts.
    static func measurePillSize(
        city: WorldClockCity,
        clock: WorldClockDisplayedClock,
        isHome: Bool,
        expanded: Bool = false
    ) -> CGSize {
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: WorldClockTokens.Typography.pinTitleNSFont]
        let timeAttrs: [NSAttributedString.Key: Any] = [.font: WorldClockTokens.Typography.pinTimeNSFont]
        let metaAttrs: [NSAttributedString.Key: Any] = [.font: WorldClockTokens.Typography.pinMetaNSFont]

        let cityWidth = NSAttributedString(string: city.name, attributes: titleAttrs).size().width
        let timeWidth = NSAttributedString(string: clock.formattedTime, attributes: timeAttrs).size().width
        let homeIndicator = isHome ? (WorldClockTokens.Map.pillHomeIndicatorSize + WorldClockTokens.Map.pillHomeSpacing) : 0
        let removeButtonWidth = (!isHome && expanded)
            ? (WorldClockTokens.Map.pillHeaderSpacing + WorldClockTokens.Map.pillRemoveButtonSize)
            : 0
        let spacerGap = expanded
            ? WorldClockTokens.Map.pillMinTitleGap + WorldClockTokens.Map.pillHeaderSpacing * 2
            : WorldClockTokens.Map.pillMinTitleGap
        let topLineWidth = homeIndicator + cityWidth + spacerGap + timeWidth + removeButtonWidth

        let subtitle = pillSubtitle(city: city, clock: clock, isHome: isHome, expanded: expanded)
        let metaWidth = NSAttributedString(string: subtitle, attributes: metaAttrs).size().width

        let contentWidth = ceil(max(topLineWidth, metaWidth))
            + WorldClockTokens.Map.pillHorizontalPadding * 2
            + WorldClockTokens.Map.pillWidthSafetyMargin
        let maxWidth = expanded
            ? WorldClockTokens.Map.pillMaxWidth + WorldClockTokens.Map.pillHoverExtraWidth
            : WorldClockTokens.Map.pillMaxWidth
        let clampedWidth = min(max(contentWidth, WorldClockTokens.Map.pillMinWidth), maxWidth)
        return CGSize(width: clampedWidth, height: WorldClockTokens.Map.pillHeight)
    }

    /// Computes an expanded hovered pill frame clamped inside `size`.
    static func hoveredPillFrame(
        for placed: WorldClockPinLayout.PlacedPin,
        city: WorldClockCity,
        clock: WorldClockDisplayedClock,
        isHome: Bool,
        in size: CGSize
    ) -> CGRect {
        let measured = measurePillSize(city: city, clock: clock, isHome: isHome, expanded: true).width
        let expandedWidth = max(placed.labelRect.width, measured)
        let maxOriginX = max(
            WorldClockTokens.Map.pillWidthSafetyMargin,
            size.width - WorldClockTokens.Map.pillWidthSafetyMargin - expandedWidth
        )
        let originX = max(WorldClockTokens.Map.pinInset, min(placed.labelRect.minX, maxOriginX))
        return CGRect(
            x: originX,
            y: placed.labelRect.minY,
            width: expandedWidth,
            height: placed.labelRect.height
        )
    }

    /// Formats the combined VoiceOver summary spoken for a placed city pill.
    static func accessibilityLabel(
        city: WorldClockCity,
        clock: WorldClockDisplayedClock,
        isHome: Bool
    ) -> String {
        let role = isHome ? WorldClockTokens.Copy.homeBadge : clock.offsetLabel
        return "\(city.name), \(city.country), \(clock.formattedTime), \(clock.timeZoneAbbreviation), \(role), \(clock.dayDeltaLabel)"
    }
}

/// Interactive map pill card showing a placed city's live/preview time and optional hover remove control.
struct WorldClockCityPinView: View {
    let pin: WorldClockRenderedPin
    let isHovered: Bool
    let canvasSize: CGSize
    let onTapHome: () -> Void
    let onRemove: () -> Void

    @Environment(\.colorSchemeContrast) private var colorContrast

    private var frame: CGRect {
        guard isHovered else { return pin.placed.labelRect }
        return WorldClockCityPinMetrics.hoveredPillFrame(
            for: pin.placed,
            city: pin.city,
            clock: pin.clock,
            isHome: pin.isHome,
            in: canvasSize
        )
    }

    private var subtitle: String {
        WorldClockCityPinMetrics.pillSubtitle(city: pin.city, clock: pin.clock, isHome: pin.isHome, expanded: isHovered)
    }

    private var borderColor: Color {
        switch (pin.isHome, colorContrast == .increased) {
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
        pillInteractiveContainer
            .frame(width: frame.width, height: frame.height)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(WorldClockTokens.Identifier.pin(pin.id))
            .accessibilityLabel(WorldClockCityPinMetrics.accessibilityLabel(city: pin.city, clock: pin.clock, isHome: pin.isHome))
            .accessibilityAction(named: WorldClockTokens.Copy.removePinLabel(pin.city.name)) {
                if !pin.isHome {
                    onRemove()
                }
            }
            // Offset inside the topLeading ZStack rather than `.position(...)` so layout and
            // accessibility frames stay tight around the rendered pill.
            .offset(x: frame.minX, y: frame.minY)
            .zIndex(isHovered ? WorldClockTokens.Map.pillHoveredZIndex : WorldClockTokens.Map.pillDefaultZIndex)
    }

    @ViewBuilder
    private var pillInteractiveContainer: some View {
        if pin.isHome {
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
                if pin.isHome {
                    Circle()
                        .fill(WorldClockTokens.Palette.homeDot)
                        .frame(
                            width: WorldClockTokens.Map.pillHomeIndicatorSize,
                            height: WorldClockTokens.Map.pillHomeIndicatorSize
                        )
                }
                Text(pin.city.name)
                    .font(WorldClockTokens.Typography.pinCity)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: WorldClockTokens.Map.pillMinTitleGap)
                Text(pin.clock.formattedTime)
                    .font(WorldClockTokens.Typography.pinTime)
                    .foregroundStyle(pin.isHome ? WorldClockTokens.Palette.homeDot : .primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if !pin.isHome, isHovered {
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
                    .accessibilityLabel(WorldClockTokens.Copy.removePinLabel(pin.city.name))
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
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
