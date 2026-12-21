// Design, layout, color, typography, copy, and accessibility tokens for the World Clock panel.
//
// Centralizes every geometry constant, dynamic light/dark/high-contrast swatch, and accessibility
// identifier so the model, map canvas, floating panel, and tests agree on one source of truth.

import AppKit
import Foundation
import SwiftUI

/// Namespaced design tokens for SweetMX's floating World Clock surface.
enum WorldClockTokens {
    /// Fixed panel geometry, chrome bar dimensions, and floating overlay sizing.
    enum Layout {
        static let panelSize = CGSize(width: 760, height: 440)
        static let cornerRadius: CGFloat = DesignTokens.Layout.cornerRadius
        static let topBarHeight: CGFloat = 44
        static let bottomBarHeight: CGFloat = 48
        static let barHorizontalPadding: CGFloat = 16
        static let barSpacing: CGFloat = 10
        static let searchIconWidth: CGFloat = 16
        static let clearButtonSize: CGFloat = 16
        static let closeButtonSize: CGFloat = 22
        static let statusBadgeHorizontalPadding: CGFloat = 8
        static let statusBadgeVerticalPadding: CGFloat = 3
        static let statusDotSize: CGFloat = 6
        static let statusBadgeSpacing: CGFloat = 5
        static let dropdownWidth: CGFloat = 340
        static let dropdownMaxHeight: CGFloat = 220
        static let dropdownOffsetX: CGFloat = 14
        static let dropdownOffsetY: CGFloat = 8
        static let dropdownCornerRadius: CGFloat = 14
        static let dropdownPadding: CGFloat = 6
        static let dropdownRowHorizontalPadding: CGFloat = 10
        static let dropdownRowVerticalPadding: CGFloat = 6
        static let dropdownRowCornerRadius: CGFloat = 8
        static let dropdownRowSpacing: CGFloat = 2
        static let homePickerWidth: CGFloat = 236
        static let homePickerMaxHeight: CGFloat = 220
        static let homePickerMinHeight: CGFloat = 120
        static let homePickerChromeHeight: CGFloat = 76
        static let homePickerCornerRadius: CGFloat = 12
        static let homePickerPadding: CGFloat = 6
        static let homePickerMargin: CGFloat = 12
        static let homePickerZIndexOffset: Double = 10
        static let overlayShadowOpacity: Double = 0.25
        static let overlayShadowRadius: CGFloat = 14
        static let overlayShadowY: CGFloat = 6
        static let noticeTopPadding: CGFloat = 10
        static let noticeHorizontalPadding: CGFloat = 12
        static let noticeVerticalPadding: CGFloat = 6
        static let sliderMinWidth: CGFloat = 190
        static let homeDotBadgeSize: CGFloat = 7
        static let searchResultLimit = 12
    }

    /// Local-hour slider domain and step granularity (00:00 through 23:45 in 15-minute steps).
    enum Slider {
        static let minMinutes = 0
        static let maxMinutes = 1425
        static let stepMinutes = 15
        static let minutesPerHour = 60
        static let minutesPerDay = 1440
        static let hoursPerDay = 24
    }

    /// Map canvas hit-testing, terminator sampling, dot proportions, and pin pill sizing.
    enum Map {
        static let hoverHitRadius: CGFloat = 24
        static let pinInset: CGFloat = 8
        static let pinDotClearance: CGFloat = 9
        static let homePinPriority = 100
        static let selectedPinPriority = 10
        static let meridianLineWidth: CGFloat = 0.75
        static let landStrokeWidth: CGFloat = 0.6
        static let terminatorSamples = 181
        static let terminatorGlowWidth: CGFloat = 8
        static let terminatorHaloWidth: CGFloat = 3
        static let terminatorStrokeWidth: CGFloat = 1.25
        static let homeDotRadius: CGFloat = 4.2
        static let homeDotHaloRadius: CGFloat = 9
        static let cityDotRadius: CGFloat = 3.2
        static let cityDotHaloRadius: CGFloat = 6.5
        static let hoverDotRadius: CGFloat = 3.2
        static let hoverDotRingRadius: CGFloat = 6.5
        static let dotRingWidth: CGFloat = 1.25
        static let leaderLineWidth: CGFloat = 1
        static let pillCornerRadius: CGFloat = 8
        static let pillHorizontalPadding: CGFloat = 7
        static let pillVerticalPadding: CGFloat = 4
        static let pillLineSpacing: CGFloat = 1
        static let pillHeaderSpacing: CGFloat = 5
        static let pillMinWidth: CGFloat = 96
        static let pillMaxWidth: CGFloat = 210
        static let pillHoverExtraWidth: CGFloat = 40
        static let pillHeight: CGFloat = 34
        static let pillWidthSafetyMargin: CGFloat = 12
        static let pillMinTitleGap: CGFloat = 6
        static let hoveredTitleMaxGap: CGFloat = 10
        static let pillHomeIndicatorSize: CGFloat = 6
        static let pillHomeSpacing: CGFloat = 4
        static let pillRemoveButtonSize: CGFloat = 14
        static let pillRemoveButtonInset: CGFloat = 4
        static let removeIconFontSize: CGFloat = 8
        static let pillBorderWidth: CGFloat = 0.75
        static let pillIncreasedBorderWidth: CGFloat = 1.25
        static let pillDefaultZIndex: Double = 1
        static let pillHoveredZIndex: Double = 20
        static let hoverPreviewBottomMargin: CGFloat = 10
        static let hoverPreviewHorizontalPadding: CGFloat = 10
        static let hoverPreviewVerticalPadding: CGFloat = 5
        static let hoverPreviewIconSize: CGFloat = 10
        static let homeArrowOffsetY: CGFloat = 4
    }

    /// Timing thresholds for minute-aligned live updates.
    enum Timing {
        static let secondsPerMinute = 60.0
        static let minimumTickerDelaySeconds = 0.05
        static let tickerPostMinuteMarginSeconds = 0.02
    }

    /// Dynamic Light, Dark, and Increase Contrast sRGB swatches aligned with SweetMX's glass palette.
    enum Palette {
        private static let opaque: CGFloat = 1

        static let borderTint = DesignTokens.Palette.appTint
        static let cityDot = DesignTokens.Palette.appInk
        static let surfaceScrimOpacity: Double = 0.45
        static let increasedSurfaceScrimOpacity: Double = 0.76
        static let meridianOpacity: Double = 0.36
        static let increasedMeridianOpacity: Double = 0.64
        static let badgeFillOpacity: Double = 0.16

        /// Deep obsidian ocean in Dark Mode and soft slate mist in Light Mode.
        static let ocean = DesignTokens.Palette.dynamicColor(
            light: (0.76, 0.81, 0.88),
            dark: (0.055, 0.060, 0.098)
        )
        /// Subtle solar-illuminated ocean wash clipped to the daylight hemisphere.
        static let daylightOcean = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.86, 0.90, 0.95, opaque),
            dark: (0.095, 0.110, 0.175, opaque)
        )))
        /// 2-hour longitude graticule meridians (`-150°` through `+150°`).
        static let meridian = DesignTokens.Palette.dynamicColor(
            light: (0.60, 0.66, 0.76),
            dark: (0.24, 0.26, 0.36)
        )
        /// Nighttime landmass fill keeping continents distinct from the dark/mist ocean.
        static let nightLand = DesignTokens.Palette.dynamicColor(
            light: (0.82, 0.85, 0.895),
            dark: (0.130, 0.135, 0.195)
        )
        /// Nighttime coastline hairline improving land edge readability without visual noise.
        static let nightLandStroke = DesignTokens.Palette.dynamicColor(
            light: (0.68, 0.73, 0.80),
            dark: (0.21, 0.22, 0.31)
        )
        /// Brighter daylit landmass fill clipped inside the solar terminator.
        static let daylightLand = DesignTokens.Palette.dynamicColor(
            light: (0.965, 0.970, 0.985),
            dark: (0.255, 0.275, 0.385)
        )
        /// Crisp daylit coastline hairline separating bright continents from sunlit ocean.
        static let daylightLandStroke = DesignTokens.Palette.dynamicColor(
            light: (0.81, 0.85, 0.91),
            dark: (0.37, 0.40, 0.54)
        )
        /// Wide twilight glow surrounding the solar terminator curve.
        static let terminatorGlow = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.88, 0.55, 0.05, 0.22),
            dark: (0.96, 0.62, 0.04, 0.26)
        )))
        /// Mid-width twilight halo framing the terminator core stroke.
        static let terminatorHalo = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.86, 0.52, 0.04, 0.42),
            dark: (0.97, 0.66, 0.12, 0.48)
        )))
        /// Crisp solar terminator line separating day and night hemispheres.
        static let terminatorStroke = DesignTokens.Palette.dynamicColor(
            light: (0.80, 0.46, 0.02),
            dark: (0.98, 0.72, 0.18)
        )
        /// Warm amber Home city anchor dot (`#F59E0B` in dark, rich high-contrast amber in light).
        static let homeDot = DesignTokens.Palette.dynamicColor(
            light: (0.84, 0.48, 0.02),
            dark: (0.961, 0.620, 0.043)
        )
        /// Soft amber halo behind the Home anchor dot.
        static let homeDotHalo = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.84, 0.48, 0.02, 0.28),
            dark: (0.961, 0.620, 0.043, 0.34)
        )))
        /// Soft violet halo behind selected city anchor dots.
        static let cityDotHalo = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.30, 0.25, 0.47, 0.24),
            dark: (0.78, 0.72, 0.98, 0.30)
        )))
        /// High-contrast ring separating anchor dots from surrounding ocean or land fills.
        static let dotRing = DesignTokens.Palette.dynamicColor(
            light: (0.99, 0.99, 1.0),
            dark: (0.08, 0.08, 0.12)
        )
        /// Subtle marker color for hovered unselected catalog cities on the map.
        static let hoverDot = DesignTokens.Palette.dynamicColor(
            light: (0.32, 0.30, 0.48),
            dark: (0.82, 0.80, 0.96)
        )
        /// Hairline leader connecting displaced selected city pills back to their anchor dot.
        static let leaderLine = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.30, 0.25, 0.47, 0.56),
            dark: (0.78, 0.72, 0.98, 0.60)
        )))
        /// Amber leader connecting a displaced Home pill back to the Home anchor dot.
        static let homeLeaderLine = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.80, 0.46, 0.02, 0.74),
            dark: (0.961, 0.620, 0.043, 0.76)
        )))
        /// Frosted pill backdrop keeping placed city labels legible over both day and night terrain.
        static let pillFill = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.98, 0.98, 0.995, 0.90),
            dark: (0.10, 0.10, 0.15, 0.88)
        )))
        /// Elevated pill backdrop on pointer hover.
        static let pillHoveredFill = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (1.0, 1.0, 1.0, 0.98),
            dark: (0.15, 0.14, 0.22, 0.97)
        )))
        /// Standard and high-contrast pill borders for selected cities.
        static let pillBorder = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.30, 0.25, 0.47, 0.24),
            dark: (0.78, 0.72, 0.98, 0.28)
        )))
        static let pillBorderIncreased = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.30, 0.25, 0.47, 0.68),
            dark: (0.78, 0.72, 0.98, 0.72)
        )))
        /// Warm amber borders distinguishing the Home city pill.
        static let homePillBorder = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.82, 0.48, 0.02, 0.52),
            dark: (0.961, 0.620, 0.043, 0.58)
        )))
        static let homePillBorderIncreased = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.82, 0.48, 0.02, 0.88),
            dark: (0.961, 0.620, 0.043, 0.92)
        )))
        /// Frosted card fill and hairline border for floating search dropdown, hover bar, and Home picker.
        static let overlayCardFill = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.965, 0.955, 0.99, 0.985),
            dark: (0.11, 0.105, 0.165, 0.985)
        )))
        static let overlayCardBorder = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.30, 0.25, 0.47, 0.22),
            dark: (0.78, 0.72, 0.98, 0.24)
        )))
        static let overlayCardBorderIncreased = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.30, 0.25, 0.47, 0.64),
            dark: (0.78, 0.72, 0.98, 0.68)
        )))
        static let dropdownSelectionFill = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.42, 0.36, 0.62, 0.20),
            dark: (0.44, 0.36, 0.68, 0.40)
        )))
        static let liveBadgeDot = DesignTokens.Palette.dynamicColor(
            light: (0.12, 0.56, 0.28),
            dark: (0.29, 0.84, 0.49)
        )
        static let previewBadgeTint = DesignTokens.Palette.dynamicColor(
            light: (0.82, 0.48, 0.02),
            dark: (0.961, 0.620, 0.043)
        )
        static let noticeBackground = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.98, 0.93, 0.84, 0.96),
            dark: (0.22, 0.15, 0.07, 0.95)
        )))
        static let removeButtonFill = Color(nsColor: DesignTokens.Palette.dynamicNSColor((
            light: (0.30, 0.25, 0.47, 0.14),
            dark: (0.78, 0.72, 0.98, 0.20)
        )))
    }

    /// Typography shared across the World Clock top bar, map pills, overlays, and slider footer.
    enum Typography {
        static let pinCityFontSize: CGFloat = 11
        static let pinMetaFontSize: CGFloat = 9.5

        static let searchField = Font.body
        static let statusBadge = Font.caption.weight(.medium).monospacedDigit()
        static let resetButton = Font.caption.weight(.semibold)
        static let pinCity = Font.system(size: pinCityFontSize, weight: .semibold)
        static let pinTime = Font.system(size: pinCityFontSize, weight: .semibold).monospacedDigit()
        static let pinMeta = Font.system(size: pinMetaFontSize, weight: .medium)
        static let hoverTitle = Font.caption.weight(.semibold)
        static let hoverMeta = Font.caption.monospacedDigit()
        static let dropdownCity = Font.callout.weight(.medium)
        static let dropdownCountry = Font.caption
        static let dropdownTime = Font.callout.weight(.medium).monospacedDigit()
        static let dropdownBadge = Font.caption2.weight(.semibold)
        static let bottomHome = Font.callout.weight(.medium)
        static let bottomTime = Font.callout.weight(.semibold).monospacedDigit()
        static let homePickerHeader = Font.caption.weight(.semibold)
        static let homePickerRow = Font.callout
        static let closeIcon = Font.caption.weight(.semibold)
        static let notice = Font.caption.weight(.medium)

        /// AppKit fonts matching `pinCity` / `pinTime` / `pinMeta` for exact `WorldClockPinLayout` sizing.
        static let pinTitleNSFont = NSFont.systemFont(ofSize: pinCityFontSize, weight: .semibold)
        static let pinTimeNSFont = NSFont.monospacedDigitSystemFont(ofSize: pinCityFontSize, weight: .semibold)
        static let pinMetaNSFont = NSFont.systemFont(ofSize: pinMetaFontSize, weight: .medium)
    }

    /// SF Symbol names centralized so views hold no inline symbol strings.
    enum Symbol {
        static let search = DesignTokens.Symbol.appMode
        static let clear = "xmark.circle.fill"
        static let close = "xmark"
        static let checkmark = "checkmark"
        static let resetAuto = "arrow.counterclockwise"
        static let warning = DesignTokens.Symbol.warning
        static let addPin = "plus.circle.fill"
        static let chevronDown = "chevron.down"
    }

    /// Accessibility identifiers pinned for UI automation and tests.
    enum Identifier {
        static let window = "SweetMXWorldClockWindow"
        static let searchField = "SweetMXWorldClockSearchField"
        static let map = "SweetMXWorldClockMap"
        static let slider = "SweetMXWorldClockSlider"
        static let resetNow = "SweetMXWorldClockResetNow"
        static let searchResults = "SweetMXWorldClockSearchResults"
        static let homePicker = "SweetMXWorldClockHomePicker"
        static let closeButton = "SweetMXWorldClockClose"
        static let limitNotice = "SweetMXWorldClockLimitNotice"

        static func pin(_ id: String) -> String {
            "SweetMXWorldClockPin_\(id)"
        }
    }

    /// User-facing strings, badges, and VoiceOver labels for the World Clock panel.
    enum Copy {
        static let windowLabel = "World Clock"
        static let windowHelp = "Compare local times across cities and solar daylight on the world map"
        static let searchPlaceholder = "Search city, country, or click map…"
        static let searchFieldLabel = "Search cities"
        static let clearSearchLabel = "Clear search"
        static let closeLabel = "Close World Clock"
        static let mapLabel = "World time zone map"
        static let mapHelp = "Click near a city to add or remove it, or click the home pin to change your home city"
        static let liveLabel = "Live"
        static let previewLabel = "Preview"
        static let resetNow = "Now"
        static let resetNowHelp = "Return to current live time"
        static let homeBadge = "Home"
        static let sameOffset = "Same"
        static let pinnedBadge = "Pinned"
        static let today = "Today"
        static let yesterday = "Yesterday"
        static let tomorrow = "Tomorrow"
        static let clickToAdd = "Click to add"
        static let clickToRemove = "Click to remove"
        static let homePickerTitle = "Home City"
        static let resetHomeAutomatic = "Reset to Automatic"
        static let noSearchMatches = "No matching cities"
        static let maxCitiesNotice = "Maximum of \(WorldClockCatalog.maxSelectedCities) cities pinned. Remove one to add another."
        static let sliderLabel = "Local hour preview"
        static let separator = " · "
        static let cityCountrySeparator = ", "

        static func removePinLabel(_ cityName: String) -> String {
            "Remove \(cityName)"
        }

        static func dayDeltaLabel(days: Int) -> String {
            switch days {
            case 0: today
            case -1: yesterday
            case 1: tomorrow
            default: days > 0 ? "+\(days)d" : "\(days)d"
            }
        }
    }
}
