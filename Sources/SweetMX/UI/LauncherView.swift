// Root SwiftUI layout composing search bar, results list, clipboard preview pane, and footer.
//
// Hosts body and preview inside one `GlassEffectContainer` so mode switches animate panel width
// and surface merging cohesively around the shared panel presentation modifier.

import SwiftUI

/// Root of the launcher: one glass body that holds search, list and footer, plus a second glass shape
/// for the clip preview in the same container so the two read as one liquid surface.
struct LauncherView: View {
    @Bindable var model: LauncherModel

    @Namespace private var glassSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorContrast

    private var tint: Color {
        model.mode == .clipboard ? DesignTokens.Palette.clipTint : DesignTokens.Palette.appTint
    }

    private var hairlineOpacity: Double {
        DesignTokens.contrast(
            DesignTokens.Palette.accentHairlineOpacity,
            increased: DesignTokens.Palette.increasedAccentHairlineOpacity,
            contrast: colorContrast
        )
    }

    private var size: CGSize {
        model.mode == .clipboard ? DesignTokens.Layout.clipPanelSize : DesignTokens.Layout.appPanelSize
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Layout.cornerRadius)
        GlassEffectContainer(spacing: DesignTokens.Metrics.glassMergeSpacing) {
            // A flexible body keeps the search bar and footer fixed whatever the result count; without
            // it an empty state shrinks and the stack centers in the fixed-size panel.
            VStack(spacing: 0) {
                SearchBar(model: model)
                Divider()
                HStack(spacing: 0) {
                    ResultsList(model: model)
                        .frame(width: model.mode == .clipboard ? DesignTokens.Layout.clipListWidth : nil)
                        .frame(maxHeight: .infinity)
                    if model.mode == .clipboard {
                        ClipPreviewPane(model: model)
                            .launcherGlass(.regular, in: .rect(cornerRadius: DesignTokens.Metrics.previewCornerRadius))
                            .glassEffectID(DesignTokens.Glass.previewID, in: glassSpace)
                            .padding(DesignTokens.Metrics.previewInset)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                Divider()
                FooterBar(model: model)
            }
            .frame(width: size.width, height: size.height)
            .launcherGlass(
                .regular.tint(DesignTokens.Palette.surfaceTint.opacity(DesignTokens.Palette.surfaceTintOpacity)),
                in: .rect(cornerRadius: DesignTokens.Layout.cornerRadius)
            )
            // Sharing a container with the preview, the body needs an id too or the two surfaces cannot
            // morph into each other when the mode adds or removes the preview.
            .glassEffectID(DesignTokens.Glass.bodyID, in: glassSpace)
            // The wash is the same in both modes, so the hairline carries the mode accent.
            .overlay {
                shape
                    .strokeBorder(tint.opacity(hairlineOpacity), lineWidth: DesignTokens.Metrics.hairline)
                    // Keep the decorative border from intercepting clicks along panel edges.
                    .allowsHitTesting(false)
            }
        }
        // Top alignment keeps the search bar anchored while mode changes resize the panel height/width.
        .frame(width: size.width, height: size.height, alignment: .top)
        // Clip outside `GlassEffectContainer` because its backdrop shadow renders past inner clips,
        // filling the panel's rectangular window spandrels.
        .clipShape(shape)
        .panelPresentation(isPresented: model.isPresented)
        .animation(DesignTokens.motion(DesignTokens.Motion.open, reduceMotion: reduceMotion), value: model.mode)
    }
}
