// macOS 26 Liquid Glass root view for Quick Scratchpad.
//
// Composes a minimal drag header (`Scratchpad`, task counter badge, close button), conditional
// recovery or size-limit banner, live Markdown editor with calm placeholder, and minimal footer
// sharing `KeyCapHint`, `panelPresentation`, and Liquid Glass styling with SweetMX's launcher.

import AppKit
import SwiftUI

/// Root SwiftUI surface hosted inside `ScratchpadPanel`.
struct ScratchpadView: View {
    @Bindable var model: ScratchpadModel
    let onAttachTextView: (ScratchpadTextView) -> Void

    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var hairlineOpacity: Double {
        DesignTokens.contrast(
            DesignTokens.Palette.accentHairlineOpacity,
            increased: DesignTokens.Palette.increasedAccentHairlineOpacity,
            contrast: colorContrast
        )
    }

    private var surfaceScrimOpacity: Double {
        DesignTokens.contrast(
            ScratchpadTokens.Palette.surfaceScrimOpacity,
            increased: ScratchpadTokens.Palette.increasedSurfaceScrimOpacity,
            contrast: colorContrast
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ScratchpadTokens.Layout.cornerRadius)
        VStack(spacing: 0) {
            ScratchpadHeaderBar(taskSummary: model.taskSummary, onDismiss: model.onDismiss)
                .scratchpadDogfoodFrame(.header)
            Divider()
            if let banner = model.banner {
                ScratchpadBannerBar(banner: banner, onRetry: model.retry, onStartFresh: model.startFresh)
                    .scratchpadDogfoodFrame(.banner)
                Divider()
            }
            ZStack(alignment: .topLeading) {
                ScratchpadEditorView(model: model, onAttachTextView: onAttachTextView)
                if model.isEmpty, model.isEditable {
                    Text(ScratchpadTokens.Copy.placeholder)
                        .font(ScratchpadTokens.Typography.placeholder)
                        .foregroundStyle(ScratchpadTokens.Palette.placeholderInk)
                        .scratchpadDogfoodFrame(.placeholder)
                        .padding(.leading, ScratchpadTokens.Layout.placeholderLeadingOffset)
                        .padding(.top, ScratchpadTokens.Layout.placeholderTopOffset)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scratchpadDogfoodFrame(.editor)
            Divider()
            ScratchpadFooterBar(canClearDone: model.canClearDone, onClearDone: model.clearDoneTasks)
                .scratchpadDogfoodFrame(.footer)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scratchpadDogfoodRootCoordinateSpace()
        .scratchpadSurface(in: shape, reduceTransparency: reduceTransparency, scrimOpacity: surfaceScrimOpacity)
        .overlay {
            shape
                .strokeBorder(
                    ScratchpadTokens.Palette.accentTint.opacity(hairlineOpacity),
                    lineWidth: DesignTokens.Metrics.hairline
                )
                .allowsHitTesting(false)
        }
        .clipShape(shape)
        .panelPresentation(isPresented: model.isPresented)
    }
}

/// Top drag header carrying the title, task completion counter badge, and close button.
private struct ScratchpadHeaderBar: View {
    let taskSummary: MarkdownSyntax.TaskSummary
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            WindowDragHandle()
            HStack(spacing: ScratchpadTokens.Layout.headerSpacing) {
                Text(ScratchpadTokens.Copy.title)
                    .font(ScratchpadTokens.Typography.headerTitle)
                    .foregroundStyle(.primary)
                    .scratchpadDogfoodFrame(.headerTitle)
                    .allowsHitTesting(false)

                if taskSummary.total > 0 {
                    Text(ScratchpadTokens.Copy.taskCounter(
                        completed: taskSummary.completed,
                        total: taskSummary.total
                    ))
                    .font(ScratchpadTokens.Typography.taskBadge)
                    .foregroundStyle(ScratchpadTokens.Palette.accentInk)
                    .padding(.horizontal, ScratchpadTokens.Layout.badgeHorizontalPadding)
                    .padding(.vertical, ScratchpadTokens.Layout.badgeVerticalPadding)
                    .background(
                        ScratchpadTokens.Palette.accentTint.opacity(ScratchpadTokens.Palette.badgeFillOpacity),
                        in: Capsule()
                    )
                    .accessibilityLabel(ScratchpadTokens.Copy.taskCounterSpoken(
                        completed: taskSummary.completed,
                        total: taskSummary.total
                    ))
                    .scratchpadDogfoodFrame(.headerBadge)
                    .allowsHitTesting(false)
                }

                Spacer(minLength: 0)

                Button {
                    onDismiss()
                } label: {
                    Image(systemName: ScratchpadTokens.Symbol.close)
                        .font(ScratchpadTokens.Typography.closeIcon)
                        .foregroundStyle(.secondary)
                        .frame(
                            width: ScratchpadTokens.Layout.closeButtonSize,
                            height: ScratchpadTokens.Layout.closeButtonSize
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ScratchpadTokens.Copy.closeLabel)
                .scratchpadDogfoodFrame(.headerClose)
            }
            .padding(.horizontal, ScratchpadTokens.Layout.horizontalPadding)
        }
        .frame(height: ScratchpadTokens.Layout.headerHeight)
    }
}

/// Conditional recovery or size-limit banner shown above the editor when writes pause or lock.
private struct ScratchpadBannerBar: View {
    let banner: ScratchpadModel.Banner
    let onRetry: () -> Void
    let onStartFresh: () -> Void

    var body: some View {
        let tint: Color = banner.severity == .warning ? DesignTokens.Palette.warning : DesignTokens.Palette.error
        let symbol = banner.severity == .warning ? ScratchpadTokens.Symbol.warning : ScratchpadTokens.Symbol.error

        HStack(spacing: ScratchpadTokens.Layout.bannerSpacing) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(banner.message)
                .font(ScratchpadTokens.Typography.banner)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if banner.canRetry {
                Button(ScratchpadTokens.Copy.retry, action: onRetry)
                    .controlSize(.small)
                    .launcherButtonStyle()
                    .scratchpadDogfoodFrame(.bannerRetry)
            }
            if banner.canStartFresh {
                Button(ScratchpadTokens.Copy.startFresh, role: .destructive, action: onStartFresh)
                    .controlSize(.small)
                    .tint(DesignTokens.Palette.destructiveAction)
                    .launcherButtonStyle(prominent: true)
                    .scratchpadDogfoodFrame(.bannerStartFresh)
            }
        }
        .padding(.horizontal, ScratchpadTokens.Layout.bannerHorizontalPadding)
        .padding(.vertical, ScratchpadTokens.Layout.bannerVerticalPadding)
        .background(tint.opacity(ScratchpadTokens.Palette.bannerFillOpacity), in: Rectangle())
    }
}

/// Minimal footer strip advertising core keyboard hints and the conditional `Clear Done` action.
private struct ScratchpadFooterBar: View {
    let canClearDone: Bool
    let onClearDone: () -> Void

    var body: some View {
        HStack(spacing: ScratchpadTokens.Layout.footerHintSpacing) {
            KeyCapHint(
                keys: [.text(ScratchpadTokens.Copy.taskKeyCap, spokenAs: ScratchpadTokens.Copy.taskKeySpoken)],
                action: ScratchpadTokens.Copy.actionTask
            )
            .scratchpadDogfoodFrame(.footerTaskHint)
            KeyCapHint(
                keys: [.text(ScratchpadTokens.Copy.boldKeyCap, spokenAs: ScratchpadTokens.Copy.boldKeySpoken)],
                action: ScratchpadTokens.Copy.actionBold
            )
            .scratchpadDogfoodFrame(.footerBoldHint)
            KeyCapHint(
                keys: [.text(DesignTokens.Copy.escapeKeyCap, spokenAs: DesignTokens.Copy.escapeKeySpoken)],
                action: DesignTokens.Copy.actionClose
            )
            .scratchpadDogfoodFrame(.footerCloseHint)
            Spacer(minLength: 0)
            if canClearDone {
                Button(ScratchpadTokens.Copy.clearDone, action: onClearDone)
                    .buttonStyle(.plain)
                    .font(ScratchpadTokens.Typography.clearDone)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(ScratchpadTokens.Palette.accentInk)
                    .accessibilityIdentifier(ScratchpadTokens.Identifier.clearDone)
                    .scratchpadDogfoodFrame(.footerClearDone)
            }
        }
        .font(DesignTokens.Typography.footer)
        .padding(.horizontal, ScratchpadTokens.Layout.footerHorizontalPadding)
        .frame(height: ScratchpadTokens.Layout.footerHeight)
    }
}

/// Transparent AppKit drag surface backing the borderless panel's top header strip.
private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context _: Context) -> DragSurfaceView {
        DragSurfaceView()
    }

    func updateNSView(_: DragSurfaceView, context _: Context) {}

    final class DragSurfaceView: NSView {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

/// Identifies chrome elements tracked during isolated debug dogfood geometry measurements.
enum ScratchpadDogfoodFrameKey {
    case header
    case headerTitle
    case headerBadge
    case headerClose
    case banner
    case bannerRetry
    case bannerStartFresh
    case editor
    case placeholder
    case footer
    case footerTaskHint
    case footerBoldHint
    case footerCloseHint
    case footerClearDone
}

private extension View {
    /// Applies Liquid Glass with a calm readability scrim, or a solid surface under Reduce Transparency.
    @ViewBuilder
    func scratchpadSurface(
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

    @inline(__always)
    func scratchpadDogfoodRootCoordinateSpace() -> some View {
        #if DEBUG
            coordinateSpace(name: ScratchpadDogfoodFrameRegistry.coordinateSpaceName)
        #else
            self
        #endif
    }

    @inline(__always)
    func scratchpadDogfoodFrame(_ key: ScratchpadDogfoodFrameKey) -> some View {
        #if DEBUG
            modifier(ScratchpadDogfoodFrameProbe(key: key))
        #else
            self
        #endif
    }
}
