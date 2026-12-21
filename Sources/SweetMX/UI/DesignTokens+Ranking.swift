// Copy, metrics, typography, colors, symbols, and accessibility IDs for app-ranking UI surfaces.
//
// Centralizes all constants for `AppRankingInspectorView`, `AppRankingDetailSheet`, and context
// menus so views avoid inline literals and share consistent VoiceOver phrasing.

import Foundation
import SwiftUI

extension DesignTokens.Copy {
    // MARK: - Context Menu & Window Chrome

    static let rankingDetailsMenu = "Ranking Details…"
    static let resetRankingMenu = "Reset Ranking"
    static let rankingWindowTitle = "App Ranking"
    static let rankingFilterPlaceholder = "Filter applications…"
    static let rankingPauseTracking = "Pause Tracking"
    static let rankingResetButton = "Reset"
    static let rankingCleanUninstalled = "Clean Uninstalled"
    static let rankingClearAll = "Clear All…"
    static let rankingFormulaCaption = "30-day half-life · Same-tier boost only · Stored locally"

    // MARK: - Confirmations & Banners

    static let rankingClearAllTitle = "Clear all app ranking history?"
    static let rankingClearAllExplanation = "Removes saved pick counts and weights for every app. Tracking preference stays unchanged."
    static let rankingClearAllConfirm = "Clear All"
    static let rankingCorruptBanner = "Saved ranking file could not be read and stays intact on disk. Use Clear All… to replace it."
    static let rankingRefusedUnsafeBanner = "Ranking file failed local safety checks. History is read-only for this session."
    static let rankingPausedBanner = "Tracking is paused. Existing weights still apply until cleared or decayed."

    // MARK: - Empty States & Badges

    static let rankingEmptyTitle = "No app ranking history yet"
    static let rankingEmptyDescription = "Apps launched from SweetMX gain frequency weight with a 30-day half-life."
    static let rankingNoMatchesTitle = "No matching applications"
    static let rankingNotInstalledBadge = "Not Installed"

    // MARK: - Sort Labels & Detail Metrics

    static let rankingSortLabel = "Sort by"
    static let rankingSortWeight = "Effective Weight"
    static let rankingSortPicks = "Total Picks"
    static let rankingSortRecent = "Last Picked"
    static let rankingSortName = "Name"
    static let rankingMetadataSeparator = " · "
    static let rankingDone = "Done"
    static let rankingOpenInspector = "Open Inspector…"
    static let rankingMetricTier = "Match Tier"
    static let rankingMetricScore = "Match Score"
    static let rankingMetricRank = "Result Rank"
    static let rankingMetricPicks = "Lifetime Picks"
    static let rankingMetricWeight = "Effective Weight"
    static let rankingMetricLastPicked = "Last Picked"
    static let rankingNeverPicked = "Never picked"
    static let rankingNotMatched = "Unranked"
    static let rankingResetAccessibilitySuffix = " ranking"

    /// Maps each coarse match tier to a clear user-facing label without leaking internal enum names.
    static func rankingMatchTier(_ tier: MatchTier) -> String {
        switch tier {
        case .exact: "Exact Match"
        case .prefixOrWordStart: "Prefix / Word Start"
        case .interiorSubstring: "Interior Substring"
        case .fuzzy: "Fuzzy Match"
        case .none: "No Match"
        }
    }

    static func rankingPickCount(_ count: Int) -> String {
        count == 1 ? "1 pick" : "\(count.formatted()) picks"
    }

    static func rankingRankPosition(_ rank: Int, of total: Int) -> String {
        "#\(rank) of \(total)"
    }

    static func rankingQueryCaption(_ query: String) -> String {
        "For query “\(query)”"
    }

    static func rankingRelativeStrengthAccessibility(_ percent: Int) -> String {
        "\(percent)% of top weight"
    }

    static func rankingResetAccessibilityLabel(for appName: String) -> String {
        "\(rankingResetButton) \(appName)\(rankingResetAccessibilitySuffix)"
    }
}

extension DesignTokens.Layout {
    static let rankingWindowDefaultSize = CGSize(width: 580, height: 460)
    static let rankingWindowMinSize = CGSize(width: 480, height: 340)
    static let rankingDetailSheetWidth: CGFloat = 360
}

extension DesignTokens.Metrics {
    static let rankingPadding: CGFloat = 16
    static let rankingSpacing: CGFloat = 12
    static let rankingBannerPadding: CGFloat = 10
    static let rankingBannerSpacing: CGFloat = 8
    static let rankingRowSpacing: CGFloat = 8
    static let rankingRowStackSpacing: CGFloat = 2
    static let rankingRowVerticalPadding: CGFloat = 8
    static let rankingRowHorizontalPadding: CGFloat = 10
    static let rankingRowCornerRadius: CGFloat = 8
    static let rankingIconSize: CGFloat = 24
    static let rankingDetailIconSize: CGFloat = 32
    static let rankingBarWidth: CGFloat = 68
    static let rankingBarHeight: CGFloat = 6
    static let rankingBadgeHorizontalPadding: CGFloat = 6
    static let rankingBadgeVerticalPadding: CGFloat = 2
    static let rankingWeightDigitMinWidth: CGFloat = 46
    static let rankingWeightPrecision = 2
    static let rankingPercentScale: Double = 100
    static let rankingSortPickerWidth: CGFloat = 160
    static let rankingSingleLineLimit = 1
    static let rankingMinimumStrength: Double = 0
    static let rankingMaximumStrength: Double = 1
}

extension DesignTokens.Typography {
    static let rankingRowTitle = Font.headline
    static let rankingMetric = Font.callout.monospacedDigit()
    static let rankingCaption = Font.caption
    static let rankingBadge = Font.caption.weight(.medium)
}

extension DesignTokens.Palette {
    static let rankingBannerOpacity: Double = 0.14
    static let rankingRowFillOpacity: Double = 0.06
    static let rankingBarTrackOpacity: Double = 0.16
}

extension DesignTokens.Symbol {
    static let rankingEmpty = "chart.bar.doc.horizontal"
    static let rankingPause = "pause.circle"
}

extension DesignTokens.Identifier {
    static let rankingWindow = "SweetMXAppRankingWindow"
    static let rankingFilterField = "AppRankingFilterField"
    static let rankingSortPicker = "AppRankingSortPicker"
    static let rankingClearAllButton = "AppRankingClearAllButton"
    static let rankingCleanUninstalledButton = "AppRankingCleanUninstalledButton"
    static let rankingPauseToggle = "AppRankingPauseToggle"
    static let rankingDetailSheet = "AppRankingDetailSheet"
}

extension DesignTokens {
    /// Derives a clean app name from a `.app` bundle path when the app is no longer installed.
    static func fallbackApplicationName(for bundlePath: String) -> String {
        URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
    }

    /// Formats a decayed ranking weight with fixed fractional precision for aligned UI columns.
    static func rankingWeightText(_ weight: Double, locale: Locale) -> String {
        weight.formatted(.number.precision(.fractionLength(Metrics.rankingWeightPrecision)).locale(locale))
    }
}
