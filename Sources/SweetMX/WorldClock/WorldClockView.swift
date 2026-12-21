// Root SwiftUI view composing the search bar, full-bleed map canvas, dropdown, and slider bar.
//
// Hosts SweetMX's Liquid Glass chrome, supports `launcherSnapshotMode` and `referenceDate` for
// deterministic snapshots, and renders a single local-hour slider with no card grid below the map.

import AppKit
import SwiftUI

/// Root SwiftUI surface hosted inside `WorldClockPanel`.
struct WorldClockView: View {
    @Bindable var model: WorldClockModel

    @FocusState private var isSearchFocused: Bool
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.launcherSnapshotMode) private var snapshotMode
    @Environment(\.referenceDate) private var referenceDate
    @Environment(\.locale) private var locale

    private var displayDate: Date {
        model.isPreviewing ? model.effectiveDate : (referenceDate ?? model.effectiveDate)
    }

    private var hairlineOpacity: Double {
        DesignTokens.contrast(
            DesignTokens.Palette.accentHairlineOpacity,
            increased: DesignTokens.Palette.increasedAccentHairlineOpacity,
            contrast: colorContrast
        )
    }

    private var surfaceScrimOpacity: Double {
        DesignTokens.contrast(
            WorldClockTokens.Palette.surfaceScrimOpacity,
            increased: WorldClockTokens.Palette.increasedSurfaceScrimOpacity,
            contrast: colorContrast
        )
    }

    private var overlayBorderColor: Color {
        colorContrast == .increased
            ? WorldClockTokens.Palette.overlayCardBorderIncreased
            : WorldClockTokens.Palette.overlayCardBorder
    }

    private var queryBinding: Binding<String> {
        Binding(
            get: { model.searchQuery },
            set: { model.setSearchQuery($0) }
        )
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(model.sliderMinutes) },
            set: { newValue in
                let step = Double(WorldClockTokens.Slider.stepMinutes)
                let stepped = Int((newValue / step).rounded()) * WorldClockTokens.Slider.stepMinutes
                let clamped = min(max(stepped, WorldClockTokens.Slider.minMinutes), WorldClockTokens.Slider.maxMinutes)
                if clamped != model.sliderMinutes {
                    model.setSliderMinutes(clamped)
                }
            }
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WorldClockTokens.Layout.cornerRadius)
        let homeClock = model.displayedClock(for: model.homeCity, locale: locale, at: displayDate)

        VStack(spacing: 0) {
            topBar(homeClock: homeClock)
            Divider()
            ZStack(alignment: .topLeading) {
                WorldClockMapView(model: model, displayDate: displayDate)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.isSearchDropdownVisible {
                    searchDropdownOverlay
                }
                if let notice = model.limitNotice {
                    limitNoticeBanner(notice)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            bottomBar(homeClock: homeClock)
        }
        .frame(width: WorldClockTokens.Layout.panelSize.width, height: WorldClockTokens.Layout.panelSize.height)
        .worldClockSurface(in: shape, reduceTransparency: reduceTransparency, scrimOpacity: surfaceScrimOpacity)
        .overlay {
            shape
                .strokeBorder(
                    WorldClockTokens.Palette.borderTint.opacity(hairlineOpacity),
                    lineWidth: DesignTokens.Metrics.hairline
                )
                .allowsHitTesting(false)
        }
        .clipShape(shape)
        .panelPresentation(isPresented: model.isPresented)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(WorldClockTokens.Identifier.window)
        .onAppear { isSearchFocused = true }
        .onChange(of: model.isPresented) { _, presented in
            if presented {
                isSearchFocused = true
            }
        }
        .onChange(of: model.searchFocusNonce) { _, _ in
            isSearchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object is WorldClockPanel {
                isSearchFocused = true
            }
        }
    }

    // MARK: - Top Search & Status Bar

    private func topBar(homeClock: WorldClockDisplayedClock) -> some View {
        ZStack {
            WorldClockDragHandle()
            HStack(spacing: WorldClockTokens.Layout.barSpacing) {
                Image(systemName: WorldClockTokens.Symbol.search)
                    .font(WorldClockTokens.Typography.searchField)
                    .foregroundStyle(DesignTokens.Palette.appInk)
                    .frame(width: WorldClockTokens.Layout.searchIconWidth)
                    .accessibilityHidden(true)

                TextField(WorldClockTokens.Copy.searchPlaceholder, text: queryBinding)
                    .textFieldStyle(.plain)
                    .font(WorldClockTokens.Typography.searchField)
                    .focused($isSearchFocused)
                    .tint(DesignTokens.Palette.appInk)
                    .onSubmit { model.confirmSearchSelection() }
                    .accessibilityIdentifier(WorldClockTokens.Identifier.searchField)
                    .accessibilityLabel(WorldClockTokens.Copy.searchFieldLabel)

                if !model.searchQuery.isEmpty {
                    Button {
                        model.setSearchQuery("")
                        isSearchFocused = true
                    } label: {
                        Image(systemName: WorldClockTokens.Symbol.clear)
                            .foregroundStyle(.secondary)
                            .frame(
                                width: WorldClockTokens.Layout.clearButtonSize,
                                height: WorldClockTokens.Layout.clearButtonSize
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityLabel(WorldClockTokens.Copy.clearSearchLabel)
                }

                statusBadge(homeClock: homeClock)

                if model.isPreviewing {
                    Button(WorldClockTokens.Copy.resetNow) {
                        model.resetToNow()
                    }
                    .controlSize(.small)
                    .launcherButtonStyle()
                    .focusable(false)
                    .help(WorldClockTokens.Copy.resetNowHelp)
                    .accessibilityIdentifier(WorldClockTokens.Identifier.resetNow)
                }

                Button {
                    model.close()
                    model.onDismiss?()
                } label: {
                    Image(systemName: WorldClockTokens.Symbol.close)
                        .font(WorldClockTokens.Typography.closeIcon)
                        .foregroundStyle(.secondary)
                        .frame(
                            width: WorldClockTokens.Layout.closeButtonSize,
                            height: WorldClockTokens.Layout.closeButtonSize
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel(WorldClockTokens.Copy.closeLabel)
                .accessibilityIdentifier(WorldClockTokens.Identifier.closeButton)
            }
            .padding(.horizontal, WorldClockTokens.Layout.barHorizontalPadding)
        }
        .frame(height: WorldClockTokens.Layout.topBarHeight)
    }

    private func statusBadge(homeClock: WorldClockDisplayedClock) -> some View {
        let isPreview = model.isPreviewing
        let badgeColor = isPreview ? WorldClockTokens.Palette.previewBadgeTint : WorldClockTokens.Palette.liveBadgeDot
        let modeText = isPreview ? WorldClockTokens.Copy.previewLabel : WorldClockTokens.Copy.liveLabel
        let readout = "\(modeText)\(WorldClockTokens.Copy.separator)\(homeClock.formattedTime) \(homeClock.timeZoneAbbreviation)"

        return HStack(spacing: WorldClockTokens.Layout.statusBadgeSpacing) {
            Circle()
                .fill(badgeColor)
                .frame(width: WorldClockTokens.Layout.statusDotSize, height: WorldClockTokens.Layout.statusDotSize)
            Text(readout)
                .font(WorldClockTokens.Typography.statusBadge)
                .foregroundStyle(isPreview ? badgeColor : .primary)
                .lineLimit(1)
        }
        .padding(.horizontal, WorldClockTokens.Layout.statusBadgeHorizontalPadding)
        .padding(.vertical, WorldClockTokens.Layout.statusBadgeVerticalPadding)
        .background(badgeColor.opacity(WorldClockTokens.Palette.badgeFillOpacity), in: Capsule())
        .allowsHitTesting(false)
    }

    // MARK: - Search Dropdown & Cap Notice

    private var searchDropdownOverlay: some View {
        let shape = RoundedRectangle(cornerRadius: WorldClockTokens.Layout.dropdownCornerRadius)
        return VStack(alignment: .leading, spacing: 0) {
            if model.searchResults.isEmpty {
                Text(WorldClockTokens.Copy.noSearchMatches)
                    .font(WorldClockTokens.Typography.dropdownCountry)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, WorldClockTokens.Layout.dropdownRowHorizontalPadding)
                    .padding(.vertical, WorldClockTokens.Layout.dropdownRowVerticalPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: WorldClockTokens.Layout.dropdownRowSpacing) {
                            ForEach(Array(model.searchResults.enumerated()), id: \.element.id) { index, city in
                                searchResultRow(city: city, index: index)
                                    .id(city.id)
                            }
                        }
                        .padding(WorldClockTokens.Layout.dropdownPadding)
                    }
                    .onChange(of: model.selectedSearchIndex) { _, selectedIndex in
                        guard let selectedIndex, model.searchResults.indices.contains(selectedIndex) else { return }
                        proxy.scrollTo(model.searchResults[selectedIndex].id)
                    }
                }
            }
        }
        .frame(width: WorldClockTokens.Layout.dropdownWidth)
        .frame(maxHeight: WorldClockTokens.Layout.dropdownMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .overlayCardSurface(
            in: shape,
            snapshotMode: snapshotMode,
            reduceTransparency: reduceTransparency,
            borderColor: overlayBorderColor
        )
        .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
        .padding(.leading, WorldClockTokens.Layout.dropdownOffsetX)
        .padding(.top, WorldClockTokens.Layout.dropdownOffsetY)
        .accessibilityIdentifier(WorldClockTokens.Identifier.searchResults)
    }

    private func searchResultRow(city: WorldClockCity, index: Int) -> some View {
        let isSelected = model.selectedSearchIndex == index
        let isHome = city.id == model.homeCity.id
        let isPinned = model.selectedCities.contains(where: { $0.id == city.id })
        let clock = model.displayedClock(for: city, locale: locale, at: displayDate)
        let rowShape = RoundedRectangle(cornerRadius: WorldClockTokens.Layout.dropdownRowCornerRadius)

        return Button {
            model.confirmSearchCity(city)
        } label: {
            HStack(spacing: WorldClockTokens.Layout.barSpacing) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(city.name)
                        .font(WorldClockTokens.Typography.dropdownCity)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(city.country)\(WorldClockTokens.Copy.separator)\(clock.timeZoneAbbreviation)")
                        .font(WorldClockTokens.Typography.dropdownCountry)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isHome || isPinned {
                    Text(isHome ? WorldClockTokens.Copy.homeBadge : WorldClockTokens.Copy.pinnedBadge)
                        .font(WorldClockTokens.Typography.dropdownBadge)
                        .foregroundStyle(isHome ? WorldClockTokens.Palette.homeDot : DesignTokens.Palette.appInk)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (isHome ? WorldClockTokens.Palette.homeDot : DesignTokens.Palette.appInk)
                                .opacity(WorldClockTokens.Palette.badgeFillOpacity),
                            in: Capsule()
                        )
                }
                VStack(alignment: .trailing, spacing: 1) {
                    Text(clock.formattedTime)
                        .font(WorldClockTokens.Typography.dropdownTime)
                        .foregroundStyle(.primary)
                    Text(clock.offsetLabel)
                        .font(WorldClockTokens.Typography.dropdownCountry)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, WorldClockTokens.Layout.dropdownRowHorizontalPadding)
            .padding(.vertical, WorldClockTokens.Layout.dropdownRowVerticalPadding)
            .background(isSelected ? WorldClockTokens.Palette.dropdownSelectionFill : .clear, in: rowShape)
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                model.selectSearchIndex(index)
            }
        }
    }

    private func limitNoticeBanner(_ message: String) -> some View {
        HStack(spacing: WorldClockTokens.Map.pillHeaderSpacing) {
            Image(systemName: WorldClockTokens.Symbol.warning)
                .foregroundStyle(DesignTokens.Palette.warning)
            Text(message)
                .font(WorldClockTokens.Typography.notice)
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, WorldClockTokens.Layout.noticeHorizontalPadding)
        .padding(.vertical, WorldClockTokens.Layout.noticeVerticalPadding)
        .background(WorldClockTokens.Palette.noticeBackground, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(DesignTokens.Palette.warning.opacity(0.45), lineWidth: DesignTokens.Metrics.hairline)
        }
        .padding(.top, WorldClockTokens.Layout.noticeTopPadding)
        .frame(maxWidth: .infinity, alignment: .top)
        .transition(DesignTokens.motion(.opacity, reduceMotion: reduceMotion))
        .accessibilityIdentifier(WorldClockTokens.Identifier.limitNotice)
    }

    // MARK: - Bottom Local-Hour Slider Bar

    private func bottomBar(homeClock: WorldClockDisplayedClock) -> some View {
        ZStack {
            WorldClockDragHandle()
            HStack(spacing: WorldClockTokens.Layout.barSpacing) {
                Button {
                    model.isHomePickerPresented.toggle()
                } label: {
                    HStack(spacing: WorldClockTokens.Map.pillHeaderSpacing) {
                        Circle()
                            .fill(WorldClockTokens.Palette.homeDot)
                            .frame(
                                width: WorldClockTokens.Layout.homeDotBadgeSize,
                                height: WorldClockTokens.Layout.homeDotBadgeSize
                            )
                        Text(model.homeCity.name)
                            .font(WorldClockTokens.Typography.bottomHome)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)

                Slider(
                    value: sliderBinding,
                    in: Double(WorldClockTokens.Slider.minMinutes) ... Double(WorldClockTokens.Slider.maxMinutes),
                    step: Double(WorldClockTokens.Slider.stepMinutes)
                )
                .tint(WorldClockTokens.Palette.homeDot)
                .frame(minWidth: WorldClockTokens.Layout.sliderMinWidth, maxWidth: .infinity)
                .accessibilityIdentifier(WorldClockTokens.Identifier.slider)
                .accessibilityLabel(WorldClockTokens.Copy.sliderLabel)
                .accessibilityValue(homeClock.formattedTime)

                Text(homeClock.formattedTime)
                    .font(WorldClockTokens.Typography.bottomTime)
                    .foregroundStyle(model.isPreviewing ? WorldClockTokens.Palette.previewBadgeTint : .primary)
                    .lineLimit(1)

                KeyCapHint(
                    keys: [.text(DesignTokens.Copy.escapeKeyCap, spokenAs: DesignTokens.Copy.escapeKeySpoken)],
                    action: DesignTokens.Copy.actionClose
                )
                .font(DesignTokens.Typography.footer)
            }
            .padding(.horizontal, WorldClockTokens.Layout.barHorizontalPadding)
        }
        .frame(height: WorldClockTokens.Layout.bottomBarHeight)
    }
}

/// Transparent AppKit drag surface letting users reposition the floating World Clock panel by its chrome bars.
private struct WorldClockDragHandle: NSViewRepresentable {
    func makeNSView(context _: Context) -> DragView {
        DragView()
    }

    func updateNSView(_: DragView, context _: Context) {}

    final class DragView: NSView {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

private extension View {
    @ViewBuilder
    func worldClockSurface(
        in shape: RoundedRectangle,
        reduceTransparency: Bool,
        scrimOpacity: Double
    ) -> some View {
        if reduceTransparency {
            background(DesignTokens.Palette.surfaceTint)
        } else {
            background(DesignTokens.Palette.surfaceTint.opacity(scrimOpacity))
                .launcherGlass(
                    .regular.tint(DesignTokens.Palette.surfaceTint.opacity(DesignTokens.Palette.surfaceTintOpacity)),
                    in: shape
                )
        }
    }
}
