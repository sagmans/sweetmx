// Floating map overlays for unselected city hover previews and Home city selection.

import SwiftUI

/// Bottom-centered preview capsule displayed when hovering near an unpinned catalog city on the map.
struct WorldClockHoverPreviewBanner: View {
    /// Typed interaction mode communicated by the hover preview capsule.
    enum HoverAction: Equatable {
        case home
        case remove
        case add

        var label: String {
            switch self {
            case .home: WorldClockTokens.Copy.homeBadge
            case .remove: WorldClockTokens.Copy.clickToRemove
            case .add: WorldClockTokens.Copy.clickToAdd
            }
        }
    }

    let city: WorldClockCity
    let clock: WorldClockDisplayedClock
    let action: HoverAction
    let canvasSize: CGSize

    var body: some View {
        let shape = Capsule()
        HStack(spacing: WorldClockTokens.Map.pillHeaderSpacing) {
            if action == .add {
                Image(systemName: WorldClockTokens.Symbol.addPin)
                    .font(.system(size: WorldClockTokens.Map.hoverPreviewIconSize, weight: .semibold))
                    .foregroundStyle(DesignTokens.Palette.appInk)
            }
            Text("\(city.name)\(WorldClockTokens.Copy.cityCountrySeparator)\(city.country)")
                .font(WorldClockTokens.Typography.hoverTitle)
                .foregroundStyle(.primary)
            Text(
                "\(WorldClockTokens.Copy.separator)\(clock.timeZoneAbbreviation)"
                    + "\(WorldClockTokens.Copy.separator)\(clock.formattedTime)"
                    + "\(WorldClockTokens.Copy.separator)\(action.label)"
            )
            .font(WorldClockTokens.Typography.hoverMeta)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, WorldClockTokens.Map.hoverPreviewHorizontalPadding)
        .padding(.vertical, WorldClockTokens.Map.hoverPreviewVerticalPadding)
        .overlayCardSurface(
            in: shape,
            fill: WorldClockTokens.Palette.overlayCardFill,
            borderColor: WorldClockTokens.Palette.overlayCardBorder,
            increasedBorderColor: WorldClockTokens.Palette.overlayCardBorderIncreased
        )
        .padding(.bottom, WorldClockTokens.Map.hoverPreviewBottomMargin)
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .bottom)
        .zIndex(WorldClockTokens.Map.pillHoveredZIndex)
        .allowsHitTesting(false)
    }
}

/// Anchored popover allowing the user to pick a preferred representative city inside the active Home timezone.
struct WorldClockHomePickerOverlay: View {
    let homeCity: WorldClockCity
    let preferredHomeCityID: String?
    let homeTimeZoneIdentifier: String
    let candidates: [WorldClockCity]
    let homeRect: CGRect
    let canvasSize: CGSize
    let onSelect: (WorldClockCity) -> Void
    let onResetAutomatic: () -> Void

    var body: some View {
        let options = candidates.isEmpty ? [homeCity] : candidates
        let width = WorldClockTokens.Layout.homePickerWidth
        let margin = WorldClockTokens.Layout.homePickerMargin
        let maxHeight = min(
            WorldClockTokens.Layout.homePickerMaxHeight,
            max(WorldClockTokens.Layout.homePickerMinHeight, canvasSize.height - margin * 2)
        )
        let originX = min(max(homeRect.midX - width / 2, margin), max(margin, canvasSize.width - margin - width))
        let showBelow = homeRect.maxY + WorldClockTokens.Map.homeArrowOffsetY + maxHeight <= canvasSize.height - margin
        let topY = showBelow
            ? homeRect.maxY + WorldClockTokens.Map.homeArrowOffsetY
            : max(margin, homeRect.minY - WorldClockTokens.Map.homeArrowOffsetY - maxHeight)
        let originY = min(topY, max(margin, canvasSize.height - margin - maxHeight))
        let shape = RoundedRectangle(cornerRadius: WorldClockTokens.Layout.homePickerCornerRadius)

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(WorldClockTokens.Copy.homePickerTitle)
                    .font(WorldClockTokens.Typography.homePickerHeader)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text(homeTimeZoneIdentifier)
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
                            isSelected: candidate.id == homeCity.id,
                            onSelect: { onSelect(candidate) }
                        )
                    }
                }
                .padding(WorldClockTokens.Layout.homePickerPadding)
            }
            .frame(maxHeight: maxHeight - WorldClockTokens.Layout.homePickerChromeHeight)

            Divider()

            Button(action: onResetAutomatic) {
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
            .disabled(preferredHomeCityID == nil)
            .foregroundStyle(preferredHomeCityID == nil ? .tertiary : .primary)
        }
        .frame(width: width)
        .overlayCardSurface(
            in: shape,
            fill: WorldClockTokens.Palette.overlayCardFill,
            borderColor: WorldClockTokens.Palette.overlayCardBorder,
            increasedBorderColor: WorldClockTokens.Palette.overlayCardBorderIncreased,
            shadow: WorldClockTokens.Layout.overlayShadow
        )
        .accessibilityIdentifier(WorldClockTokens.Identifier.homePicker)
        .offset(x: originX, y: originY)
        .zIndex(WorldClockTokens.Map.pillHoveredZIndex + WorldClockTokens.Layout.homePickerZIndexOffset)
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
