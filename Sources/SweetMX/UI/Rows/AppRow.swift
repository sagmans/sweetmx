// Application search result row and live-updating icon view for the launcher list.
//
// Keeps row equality scoped to displayed data and selection so typing skips unchanged rows, while
// `AppIconView` handles placeholder-to-icon swaps and derived glow updates in one reusable place.

import SwiftUI

/// One application result: icon, highlighted name, and a caption that tells same-named apps apart.
///
/// Equatable on its data and selection only, so typing re-renders the rows whose text changed instead of the
/// whole list. The icon cache arrives through the environment because it never changes for a given list.
struct AppRow: View, Equatable {
    let data: AppRowData
    let isSelected: Bool

    @Environment(\.appIcons) private var icons

    var body: some View {
        HStack(spacing: DesignTokens.Metrics.inlineSpacing) {
            AppIconView(bundlePath: data.id, icons: icons)
            VStack(alignment: .leading, spacing: DesignTokens.Metrics.rowTextSpacing) {
                HighlightedText(data.name, runs: data.runs, isSelected: isSelected, font: DesignTokens.Typography.rowTitle)
                if let caption {
                    Text(caption)
                        .font(DesignTokens.Typography.rowSubtitle)
                        .foregroundStyle(RowSubtitle.style(isSelected: isSelected))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Metrics.rowHorizontalPadding)
        .frame(height: DesignTokens.Layout.rowHeight)
    }

    /// Only the folder, to tell same-named apps apart. "Recent" is a section header now, so repeating it
    /// on each row would be noise.
    var caption: String? {
        data.location
    }

    /// Ignores the environment icon cache because it stays constant for the lifetime of the list.
    static func == (lhs: AppRow, rhs: AppRow) -> Bool {
        lhs.data == rhs.data && lhs.isSelected == rhs.isSelected
    }
}

/// Subtitle color shared by app and clip rows. Secondary text on the darker selection capsule loses
/// contrast, so a selected row uses the label color, as `HighlightedText` does for its matches.
enum RowSubtitle {
    static func style(isSelected: Bool) -> HierarchicalShapeStyle {
        isSelected ? .primary : .secondary
    }
}

/// An app icon that swaps in its cached artwork and glow as soon as background loading completes.
///
/// Uses atomic cache awaits via `.task(id:)` rather than subscribing to notifications after `body`,
/// and retains resolved values per path so `NSCache` evictions cannot stall a visible row on `app.dashed`.
struct AppIconView: View {
    let bundlePath: String
    let icons: AppIconCache
    /// Row icons use the full size and glow; the preview header reuses the view small and flat, so one
    /// view owns the placeholder-then-reload behavior.
    var size = DesignTokens.Layout.iconSize
    var glows = true

    /// Scoped by `bundlePath` so awaited values survive `NSCache` eviction without leaking across reused views.
    @State private var resolvedIcon: (path: String, image: NSImage)?
    @State private var resolvedAverage: (path: String, color: Color?)?

    /// Single pending stage for `.task(id:)`, avoiding illegal dual-missing states.
    private enum PendingLoad: Equatable {
        case icon(String)
        case average(String)
    }

    var body: some View {
        let iconState: AppIconCache.IconState = if let resolvedIcon, resolvedIcon.path == bundlePath {
            .cached(resolvedIcon.image)
        } else {
            icons.iconState(forBundlePath: bundlePath)
        }
        let averageState: AppIconCache.ColorState = if !glows {
            .cached(nil)
        } else if let resolvedAverage, resolvedAverage.path == bundlePath {
            .cached(resolvedAverage.color)
        } else if case let .cached(loadedIcon) = iconState {
            icons.averageColorState(forBundlePath: bundlePath, fallbackIcon: loadedIcon)
        } else {
            .pending
        }
        let pendingLoad: PendingLoad? = switch (iconState, averageState) {
        case (.pending, _): .icon(bundlePath)
        case (.cached, .pending): .average(bundlePath)
        default: nil
        }
        let glowColor: Color? = if case let .cached(color) = averageState {
            color
        } else {
            nil
        }
        let backingIcon: NSImage? = if case let .cached(image) = iconState {
            image
        } else {
            nil
        }

        // A placeholder has no representations; showing a symbol keeps the row from looking broken
        // while the real icon loads or if loading fails.
        Group {
            if iconState.image.representations.isEmpty {
                Image(systemName: DesignTokens.Symbol.missingIcon)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            } else {
                Image(nsImage: iconState.image)
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        // The glow borrows the icon's own tone so each app has a soft identity color; absent until the
        // background average lands, which triggers a second targeted update after the icon itself draws.
        .shadow(
            color: glowColor?.opacity(DesignTokens.Palette.iconGlowOpacity) ?? .clear,
            radius: DesignTokens.Metrics.iconGlowRadius
        )
        .task(id: pendingLoad) {
            guard let pendingLoad else { return }
            switch pendingLoad {
            case let .icon(path):
                if let image = await icons.ensureIconLoaded(bundlePath: path), !Task.isCancelled {
                    resolvedIcon = (path, image)
                }
            case let .average(path):
                if case let .cached(color) = await icons.ensureAverageLoaded(bundlePath: path, fallbackIcon: backingIcon),
                   !Task.isCancelled
                {
                    resolvedAverage = (path, color)
                }
            }
        }
        .accessibilityHidden(true)
    }
}
