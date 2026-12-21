// Reusable SwiftUI inspector showing local pick counts, decayed weights, and reset controls.
//
// Designed cleanly without window-controller coupling so it hosts identically inside the standalone
// menu-bar window now and a unified Settings pane later without touching launcher hot paths.

import Foundation
import SwiftUI

/// Sort order choices offered in `AppRankingInspectorView`.
enum AppRankingSortOrder: String, CaseIterable, Identifiable {
    case weight
    case picks
    case recent
    case name

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .weight: DesignTokens.Copy.rankingSortWeight
        case .picks: DesignTokens.Copy.rankingSortPicks
        case .recent: DesignTokens.Copy.rankingSortRecent
        case .name: DesignTokens.Copy.rankingSortName
        }
    }
}

/// Precomputed row value displayed by `RankingInspectorRowView` without repeating formatting logic.
private struct RankingInspectorRow: Identifiable {
    let bundlePath: String
    let displayName: String
    let isInstalled: Bool
    let totalPicks: Int
    let effectiveWeight: Double
    let lastPickedAt: Date
    let normalizedStrength: Double

    var id: String {
        bundlePath
    }
}

/// Inspects local SweetMX app ranking state and exposes individual, stale, and bulk resets.
struct AppRankingInspectorView: View {
    @Bindable var usageStore: AppUsageStore
    let installedApps: [ApplicationInfo]
    /// Complete-scan bundle paths enabling Not Installed badges and Clean Uninstalled; `nil` while scan is partial.
    let verifiedInstalledPaths: Set<String>?
    let onReset: (String) -> Void
    let onCleanUninstalled: () -> Void
    let onRequestClearAll: () -> Void

    @State private var filterText = ""
    @State private var sortOrder: AppRankingSortOrder = .weight

    var body: some View {
        let records = usageStore.records()
        let namesByPath = Dictionary(
            installedApps.map { ($0.bundlePath, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let rows = Self.buildRows(
            records: records,
            namesByPath: namesByPath,
            verifiedPaths: verifiedInstalledPaths,
            filter: filterText,
            sortOrder: sortOrder
        )
        let uninstalledCount = Self.uninstalledRecordCount(
            records: records,
            verifiedPaths: verifiedInstalledPaths,
            persistenceState: usageStore.persistenceState
        )
        let isReadOnly = usageStore.persistenceState == .refusedUnsafe
        let canClearAll = !isReadOnly && (!records.isEmpty || usageStore.persistenceState == .corruptPreserved)

        VStack(spacing: DesignTokens.Metrics.rankingSpacing) {
            // Type-erase top-level blocks so nested generic view types stay compact in Release builds.
            AnyView(InspectorToolbarView(
                filterText: $filterText,
                sortOrder: $sortOrder,
                isTrackingPaused: Binding(
                    get: { usageStore.isTrackingPaused },
                    set: { usageStore.setTrackingPaused($0) }
                )
            ))

            if usageStore.persistenceState != .healthy {
                AnyView(InspectorStatusBannerView(persistenceState: usageStore.persistenceState))
            }

            AnyView(contentArea(rows: rows, totalCount: records.count, isReadOnly: isReadOnly))

            Divider()

            AnyView(InspectorFooterView(
                uninstalledCount: uninstalledCount,
                isReadOnly: isReadOnly,
                canClearAll: canClearAll,
                onCleanUninstalled: onCleanUninstalled,
                onRequestClearAll: onRequestClearAll
            ))
        }
        .padding(DesignTokens.Metrics.rankingPadding)
    }

    @ViewBuilder
    private func contentArea(rows: [RankingInspectorRow], totalCount: Int, isReadOnly: Bool) -> some View {
        if rows.isEmpty {
            let isFilteredEmpty = totalCount > 0 && !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ContentUnavailableView(
                isFilteredEmpty ? DesignTokens.Copy.rankingNoMatchesTitle : DesignTokens.Copy.rankingEmptyTitle,
                systemImage: DesignTokens.Symbol.rankingEmpty,
                description: isFilteredEmpty ? nil : Text(DesignTokens.Copy.rankingEmptyDescription)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: DesignTokens.Metrics.rankingRowSpacing) {
                    ForEach(rows) { row in
                        RankingInspectorRowView(
                            row: row,
                            isReadOnly: isReadOnly,
                            onReset: { onReset(row.bundlePath) }
                        )
                    }
                }
            }
        }
    }

    /// Combines installed names, filter text, relative bar normalization, and chosen sort order off `body`.
    private static func buildRows(
        records: [AppUsageRecord],
        namesByPath: [String: String],
        verifiedPaths: Set<String>?,
        filter: String,
        sortOrder: AppRankingSortOrder
    ) -> [RankingInspectorRow] {
        let maxWeight = records.map(\.effectiveWeight).max() ?? 0
        let trimmedFilter = filter.trimmingCharacters(in: .whitespacesAndNewlines)

        let mapped: [RankingInspectorRow] = records.compactMap { record in
            let displayName = namesByPath[record.bundlePath] ?? DesignTokens.fallbackApplicationName(for: record.bundlePath)
            if !trimmedFilter.isEmpty,
               !displayName.localizedStandardContains(trimmedFilter),
               !record.bundlePath.localizedStandardContains(trimmedFilter)
            {
                return nil
            }
            let strength = maxWeight > 0
                ? min(max(record.effectiveWeight / maxWeight, DesignTokens.Metrics.rankingMinimumStrength), DesignTokens.Metrics.rankingMaximumStrength)
                : 0
            // Treat missing entries as installed until all scan roots complete without errors or truncation.
            let isInstalled = verifiedPaths.map { $0.contains(record.bundlePath) } ?? true
            return RankingInspectorRow(
                bundlePath: record.bundlePath,
                displayName: displayName,
                isInstalled: isInstalled,
                totalPicks: record.totalPicks,
                effectiveWeight: record.effectiveWeight,
                lastPickedAt: record.lastPickedAt,
                normalizedStrength: strength
            )
        }

        return mapped.sorted { lhs, rhs in
            compareRows(lhs, rhs, by: sortOrder)
        }
    }

    private static func compareRows(_ lhs: RankingInspectorRow, _ rhs: RankingInspectorRow, by sortOrder: AppRankingSortOrder) -> Bool {
        switch sortOrder {
        case .weight:
            return lhs.effectiveWeight != rhs.effectiveWeight
                ? lhs.effectiveWeight > rhs.effectiveWeight
                : compareByNameThenPath(lhs, rhs)
        case .picks:
            if lhs.totalPicks != rhs.totalPicks {
                return lhs.totalPicks > rhs.totalPicks
            }
            return lhs.effectiveWeight != rhs.effectiveWeight
                ? lhs.effectiveWeight > rhs.effectiveWeight
                : compareByNameThenPath(lhs, rhs)
        case .recent:
            return lhs.lastPickedAt != rhs.lastPickedAt
                ? lhs.lastPickedAt > rhs.lastPickedAt
                : compareByNameThenPath(lhs, rhs)
        case .name:
            return compareByNameThenPath(lhs, rhs)
        }
    }

    private static func compareByNameThenPath(_ lhs: RankingInspectorRow, _ rhs: RankingInspectorRow) -> Bool {
        let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        return nameOrder != .orderedSame ? nameOrder == .orderedAscending : lhs.bundlePath < rhs.bundlePath
    }

    private static func uninstalledRecordCount(
        records: [AppUsageRecord],
        verifiedPaths: Set<String>?,
        persistenceState: AppUsageStore.PersistenceState
    ) -> Int {
        guard persistenceState == .healthy, let verifiedPaths, !verifiedPaths.isEmpty else { return 0 }
        return records.count { !verifiedPaths.contains($0.bundlePath) }
    }
}

/// Top search filter, sort picker, and tracking pause toggle for `AppRankingInspectorView`.
private struct InspectorToolbarView: View {
    @Binding var filterText: String
    @Binding var sortOrder: AppRankingSortOrder
    @Binding var isTrackingPaused: Bool

    var body: some View {
        HStack(spacing: DesignTokens.Metrics.rankingSpacing) {
            TextField(DesignTokens.Copy.rankingFilterPlaceholder, text: $filterText)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(DesignTokens.Identifier.rankingFilterField)

            Picker(DesignTokens.Copy.rankingSortLabel, selection: $sortOrder) {
                ForEach(AppRankingSortOrder.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .labelsHidden()
            .frame(width: DesignTokens.Metrics.rankingSortPickerWidth)
            .accessibilityLabel(DesignTokens.Copy.rankingSortLabel)
            .accessibilityIdentifier(DesignTokens.Identifier.rankingSortPicker)

            Toggle(DesignTokens.Copy.rankingPauseTracking, isOn: $isTrackingPaused)
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityIdentifier(DesignTokens.Identifier.rankingPauseToggle)
        }
    }
}

/// Safe persistence banner surfaced only when disk state is corrupt or refused unsafe (zero file paths).
private struct InspectorStatusBannerView: View {
    let persistenceState: AppUsageStore.PersistenceState

    var body: some View {
        let isUnsafe = persistenceState == .refusedUnsafe
        let tint = isUnsafe ? DesignTokens.Palette.error : DesignTokens.Palette.warning
        let symbol = isUnsafe ? DesignTokens.Symbol.error : DesignTokens.Symbol.warning
        let message = isUnsafe ? DesignTokens.Copy.rankingRefusedUnsafeBanner : DesignTokens.Copy.rankingCorruptBanner

        HStack(spacing: DesignTokens.Metrics.rankingBannerSpacing) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .font(DesignTokens.Typography.rankingCaption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Metrics.rankingBannerPadding)
        .background(tint.opacity(DesignTokens.Palette.rankingBannerOpacity), in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.rankingRowCornerRadius))
    }
}

/// Single row displaying app identity, decayed strength meter, picks, timestamp, and per-app reset.
private struct RankingInspectorRowView: View {
    let row: RankingInspectorRow
    let isReadOnly: Bool
    let onReset: () -> Void

    @Environment(\.appIcons) private var iconCache
    @Environment(\.locale) private var locale
    @Environment(\.referenceDate) private var referenceDate

    var body: some View {
        let strengthPercent = Int((row.normalizedStrength * DesignTokens.Metrics.rankingPercentScale).rounded())

        HStack(spacing: DesignTokens.Metrics.rankingSpacing) {
            AppIconView(
                bundlePath: row.bundlePath,
                icons: iconCache,
                size: DesignTokens.Metrics.rankingIconSize,
                glows: false
            )

            VStack(alignment: .leading, spacing: DesignTokens.Metrics.rankingRowStackSpacing) {
                HStack(spacing: DesignTokens.Metrics.tightSpacing) {
                    Text(row.displayName)
                        .font(DesignTokens.Typography.rankingRowTitle)
                        .lineLimit(DesignTokens.Metrics.rankingSingleLineLimit)
                    if !row.isInstalled {
                        Text(DesignTokens.Copy.rankingNotInstalledBadge)
                            .font(DesignTokens.Typography.rankingBadge)
                            .foregroundStyle(DesignTokens.Palette.warning)
                            .padding(.horizontal, DesignTokens.Metrics.rankingBadgeHorizontalPadding)
                            .padding(.vertical, DesignTokens.Metrics.rankingBadgeVerticalPadding)
                            .background(DesignTokens.Palette.warning.opacity(DesignTokens.Palette.rankingBannerOpacity), in: Capsule())
                    }
                }
                Text("\(DesignTokens.Copy.rankingPickCount(row.totalPicks))\(DesignTokens.Copy.rankingMetadataSeparator)\(DesignTokens.relativeTime(row.lastPickedAt, reference: referenceDate, locale: locale))")
                    .font(DesignTokens.Typography.rankingCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(DesignTokens.Metrics.rankingSingleLineLimit)
            }

            Spacer(minLength: 0)

            strengthMeter(percent: strengthPercent)

            Text(DesignTokens.rankingWeightText(row.effectiveWeight, locale: locale))
                .font(DesignTokens.Typography.rankingMetric)
                .frame(minWidth: DesignTokens.Metrics.rankingWeightDigitMinWidth, alignment: .trailing)

            Button(DesignTokens.Copy.rankingResetButton, action: onReset)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isReadOnly)
                .accessibilityLabel(DesignTokens.Copy.rankingResetAccessibilityLabel(for: row.displayName))
        }
        .padding(.vertical, DesignTokens.Metrics.rankingRowVerticalPadding)
        .padding(.horizontal, DesignTokens.Metrics.rankingRowHorizontalPadding)
        .background(.primary.opacity(DesignTokens.Palette.rankingRowFillOpacity), in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.rankingRowCornerRadius))
    }

    private func strengthMeter(percent: Int) -> some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(.primary.opacity(DesignTokens.Palette.rankingBarTrackOpacity))
            Capsule()
                .fill(DesignTokens.Palette.appInk)
                .frame(width: DesignTokens.Metrics.rankingBarWidth * row.normalizedStrength)
        }
        .frame(width: DesignTokens.Metrics.rankingBarWidth, height: DesignTokens.Metrics.rankingBarHeight)
        .accessibilityLabel(DesignTokens.Copy.rankingRelativeStrengthAccessibility(percent))
    }
}

/// Footer surfacing formula summary alongside stale pruning and bulk reset controls.
private struct InspectorFooterView: View {
    let uninstalledCount: Int
    let isReadOnly: Bool
    let canClearAll: Bool
    let onCleanUninstalled: () -> Void
    let onRequestClearAll: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Metrics.rankingSpacing) {
            Text(DesignTokens.Copy.rankingFormulaCaption)
                .font(DesignTokens.Typography.rankingCaption)
                .foregroundStyle(.secondary)
                .lineLimit(DesignTokens.Metrics.rankingSingleLineLimit)

            Spacer(minLength: 0)

            Button(DesignTokens.Copy.rankingCleanUninstalled, action: onCleanUninstalled)
                .buttonStyle(.bordered)
                .disabled(uninstalledCount == 0 || isReadOnly)
                .accessibilityIdentifier(DesignTokens.Identifier.rankingCleanUninstalledButton)

            Button(DesignTokens.Copy.rankingClearAll, role: .destructive, action: onRequestClearAll)
                .buttonStyle(.bordered)
                .disabled(!canClearAll)
                .accessibilityIdentifier(DesignTokens.Identifier.rankingClearAllButton)
        }
    }
}
