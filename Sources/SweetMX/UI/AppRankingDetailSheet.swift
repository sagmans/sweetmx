// Non-activating glass sheet explaining why a launcher row ranked at its current position.
//
// Shares `ConfirmationSheetPanel` with clipboard and uninstall prompts so focus behavior and
// Escape/Return dismissal stay consistent without interrupting active apps behind the launcher.

import AppKit
import OSLog
import SwiftUI

/// Presents per-app match tier, score, rank, and pick frequency inside a launcher glass sheet.
enum AppRankingDetailSheet {
    private static let logger = Logger(subsystem: LogSubsystem.name, category: "ranking")

    /// Opens the detail sheet for `bundlePath` when app mode is active and no sheet is already attached.
    static func present(
        bundlePath: String,
        for model: LauncherModel,
        icons: AppIconCache,
        over window: NSWindow?
    ) {
        guard model.isPresented, model.mode == .applications, let window, window.attachedSheet == nil else { return }
        let explanation = model.rankingExplanation(for: bundlePath)
        let appName = model.apps.rows.first { $0.id == bundlePath }?.name
            ?? DesignTokens.fallbackApplicationName(for: bundlePath)
        let isPaused = model.apps.usageStore.isTrackingPaused
        let canReset = explanation.totalPicks > 0 && model.apps.usageStore.persistenceState != .refusedUnsafe

        let presented = ConfirmationSheetPanel.present(
            over: window,
            keyHandler: Self.handleKey,
            content: { sheet in
                AppRankingDetailView(
                    appName: appName,
                    explanation: explanation,
                    isTrackingPaused: isPaused,
                    canReset: canReset,
                    icons: icons,
                    onReset: { [weak model, weak sheet] in
                        model?.resetRanking(bundlePath: bundlePath)
                        guard let sheet, let parent = sheet.sheetParent else { return }
                        parent.endSheet(sheet, returnCode: .OK)
                    },
                    onOpenInspector: { [weak model, weak sheet] in
                        if let sheet, let parent = sheet.sheetParent {
                            parent.endSheet(sheet, returnCode: .OK)
                        }
                        model?.onDismiss(.completed)
                        DispatchQueue.main.async { [weak model] in
                            model?.onOpenRankingInspector?()
                        }
                    },
                    onClose: { [weak sheet] in
                        guard let sheet, let parent = sheet.sheetParent else { return }
                        parent.endSheet(sheet, returnCode: .OK)
                    }
                )
            }
        )
        if !presented {
            logger.error("Could not install the keyboard monitor for ranking details")
        }
    }

    private static func handleKey(_ event: NSEvent, sheet: ConfirmationSheetPanel) -> Bool {
        guard let parent = sheet.sheetParent else { return false }
        switch event.keyCode {
        case LauncherKeyCode.escape:
            parent.endSheet(sheet, returnCode: .cancel)
            return true
        case LauncherKeyCode.returnKey, LauncherKeyCode.keypadEnter:
            // Ignore auto-repeated Return presses or modified chords so held keys never dismiss unintentionally.
            guard !event.isARepeat else { return true }
            guard event.modifierFlags.isDisjoint(with: CopyClipShortcut.relevantModifiers) else { return false }
            parent.endSheet(sheet, returnCode: .OK)
            return true
        default:
            return false
        }
    }
}

/// Glass sheet content surfacing query match quality alongside local pick-frequency metrics.
struct AppRankingDetailView: View {
    let appName: String
    let explanation: AppRankingExplanation
    let isTrackingPaused: Bool
    let canReset: Bool
    let icons: AppIconCache
    let onReset: () -> Void
    let onOpenInspector: () -> Void
    let onClose: () -> Void

    @Environment(\.locale) private var locale
    @Environment(\.referenceDate) private var referenceDate

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Metrics.confirmationTextSpacing) {
            // Erase section boundaries so deeply nested TupleView metadata does not inflate Release symbols.
            AnyView(headerSection)

            if isTrackingPaused {
                AnyView(
                    Label(DesignTokens.Copy.rankingPausedBanner, systemImage: DesignTokens.Symbol.rankingPause)
                        .font(DesignTokens.Typography.rankingCaption)
                        .foregroundStyle(DesignTokens.Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                )
            }

            if !explanation.match.query.isEmpty {
                AnyView(matchSection)
            }

            AnyView(historySection)

            AnyView(actionButtons)
        }
        .padding(.top, DesignTokens.Metrics.confirmationTopPadding)
        .padding(.horizontal, DesignTokens.Metrics.confirmationHorizontalPadding)
        .padding(.bottom, DesignTokens.Metrics.confirmationBottomPadding)
        .frame(width: DesignTokens.Layout.rankingDetailSheetWidth)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(DesignTokens.Identifier.rankingDetailSheet)
    }

    private var headerSection: some View {
        HStack(spacing: DesignTokens.Metrics.inlineSpacing) {
            AppIconView(
                bundlePath: explanation.bundlePath,
                icons: icons,
                size: DesignTokens.Metrics.rankingDetailIconSize,
                glows: false
            )
            VStack(alignment: .leading, spacing: DesignTokens.Metrics.rankingRowStackSpacing) {
                Text(appName)
                    .font(DesignTokens.Typography.confirmationTitle)
                    .lineLimit(DesignTokens.Metrics.rankingSingleLineLimit)
                if !explanation.match.query.isEmpty {
                    Text(DesignTokens.Copy.rankingQueryCaption(explanation.match.query))
                        .font(DesignTokens.Typography.rankingCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(DesignTokens.Metrics.rankingSingleLineLimit)
                }
            }
        }
    }

    private var matchSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Metrics.confirmationTextSpacing) {
            Divider()
            RankingMetricRowView(
                label: DesignTokens.Copy.rankingMetricTier,
                value: DesignTokens.Copy.rankingMatchTier(explanation.match.tier)
            )
            RankingMetricRowView(
                label: DesignTokens.Copy.rankingMetricScore,
                value: explanation.match.score.formatted(.number.locale(locale))
            )
            RankingMetricRowView(
                label: DesignTokens.Copy.rankingMetricRank,
                value: explanation.match.rank.map { DesignTokens.Copy.rankingRankPosition($0, of: explanation.match.totalMatches) }
                    ?? DesignTokens.Copy.rankingNotMatched
            )
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Metrics.confirmationTextSpacing) {
            Divider()
            RankingMetricRowView(
                label: DesignTokens.Copy.rankingMetricPicks,
                value: DesignTokens.Copy.rankingPickCount(explanation.totalPicks)
            )
            RankingMetricRowView(
                label: DesignTokens.Copy.rankingMetricWeight,
                value: DesignTokens.rankingWeightText(explanation.effectiveWeight, locale: locale)
            )
            RankingMetricRowView(
                label: DesignTokens.Copy.rankingMetricLastPicked,
                value: explanation.lastPickedAt.map { DesignTokens.relativeTime($0, reference: referenceDate, locale: locale) }
                    ?? DesignTokens.Copy.rankingNeverPicked
            )
        }
    }

    private var actionButtons: some View {
        HStack(spacing: DesignTokens.Metrics.tightSpacing) {
            if canReset {
                Button(DesignTokens.Copy.rankingResetButton, action: onReset)
                    .launcherButtonStyle()
            }
            Button(DesignTokens.Copy.rankingOpenInspector, action: onOpenInspector)
                .launcherButtonStyle()
            Spacer(minLength: 0)
            Button(DesignTokens.Copy.rankingDone, action: onClose)
                .launcherButtonStyle(prominent: true)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.top, DesignTokens.Metrics.confirmationButtonTopSpacing)
    }
}

/// Shared key-value row aligning metric labels and monospaced numeric values cleanly.
private struct RankingMetricRowView: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: DesignTokens.Metrics.rankingSpacing) {
            Text(label)
                .font(DesignTokens.Typography.confirmationBody)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value)
                .font(DesignTokens.Typography.rankingMetric)
                .lineLimit(DesignTokens.Metrics.rankingSingleLineLimit)
        }
    }
}
