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

    private var hairlineOpacity: Double {
        DesignTokens.contrast(
            DesignTokens.Palette.accentHairlineOpacity,
            increased: DesignTokens.Palette.increasedAccentHairlineOpacity,
            contrast: colorContrast
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            ScratchpadHeaderBar(taskSummary: model.taskSummary, onDismiss: model.onDismiss)
            Divider()
            if let banner = model.banner {
                ScratchpadBannerBar(banner: banner, onRetry: model.retry, onStartFresh: model.startFresh)
                Divider()
            }
            ZStack(alignment: .topLeading) {
                ScratchpadEditorView(model: model, onAttachTextView: onAttachTextView)
                if model.isEmpty, model.isEditable {
                    Text(ScratchpadTokens.Copy.placeholder)
                        .font(ScratchpadTokens.Typography.placeholder)
                        .foregroundStyle(ScratchpadTokens.Palette.placeholderInk)
                        .padding(.leading, ScratchpadTokens.Layout.placeholderLeadingOffset)
                        .padding(.top, ScratchpadTokens.Layout.placeholderTopOffset)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ScratchpadFooterBar(canClearDone: model.canClearDone, onClearDone: model.clearDoneTasks)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .launcherGlass(
            .regular.tint(DesignTokens.Palette.surfaceTint.opacity(DesignTokens.Palette.surfaceTintOpacity)),
            in: .rect(cornerRadius: ScratchpadTokens.Layout.cornerRadius)
        )
        .overlay {
            RoundedRectangle(cornerRadius: ScratchpadTokens.Layout.cornerRadius)
                .strokeBorder(
                    ScratchpadTokens.Palette.accentTint.opacity(hairlineOpacity),
                    lineWidth: DesignTokens.Metrics.hairline
                )
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: ScratchpadTokens.Layout.cornerRadius))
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
            }
            if banner.canStartFresh {
                Button(ScratchpadTokens.Copy.startFresh, role: .destructive, action: onStartFresh)
                    .controlSize(.small)
                    .tint(DesignTokens.Palette.destructiveAction)
                    .launcherButtonStyle(prominent: true)
            }
        }
        .padding(.horizontal, ScratchpadTokens.Layout.bannerHorizontalPadding)
        .padding(.vertical, ScratchpadTokens.Layout.bannerVerticalPadding)
        .background(tint.opacity(ScratchpadTokens.Palette.bannerFillOpacity))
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
            KeyCapHint(
                keys: [.text(ScratchpadTokens.Copy.boldKeyCap, spokenAs: ScratchpadTokens.Copy.boldKeySpoken)],
                action: ScratchpadTokens.Copy.actionBold
            )
            KeyCapHint(
                keys: [.text(DesignTokens.Copy.escapeKeyCap, spokenAs: DesignTokens.Copy.escapeKeySpoken)],
                action: DesignTokens.Copy.actionClose
            )
            Spacer(minLength: 0)
            if canClearDone {
                Button(ScratchpadTokens.Copy.clearDone, action: onClearDone)
                    .buttonStyle(.plain)
                    .font(ScratchpadTokens.Typography.clearDone)
                    .foregroundStyle(ScratchpadTokens.Palette.accentInk)
                    .accessibilityIdentifier(ScratchpadTokens.Identifier.clearDone)
            }
        }
        .font(DesignTokens.Typography.footer)
        .padding(.horizontal, ScratchpadTokens.Layout.horizontalPadding)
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
