// macOS 26 Liquid Glass root view for Quick Scratchpad.
//
// Composes a minimal drag header (`Scratchpad`, task counter badge, close button), conditional
// recovery or size-limit banner, live Markdown editor with calm placeholder, and minimal footer
// sharing `KeyCapHint` and Liquid Glass styling with SweetMX's launcher.

import AppKit
import SwiftUI

/// Root SwiftUI surface hosted inside `ScratchpadPanel`.
struct ScratchpadView: View {
    @Bindable var model: ScratchpadModel
    let onAttachTextView: (ScratchpadTextView) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.launcherSnapshotMode) private var snapshotMode
    @Environment(\.colorSchemeContrast) private var colorContrast
    @State private var phase = Phase.leaving

    private enum Phase {
        case entering
        case shown
        case leaving
    }

    private var hairlineOpacity: Double {
        DesignTokens.contrast(
            DesignTokens.Palette.accentHairlineOpacity,
            increased: DesignTokens.Palette.increasedAccentHairlineOpacity,
            contrast: colorContrast
        )
    }

    private var displayedPhase: Phase {
        snapshotMode ? .shown : phase
    }

    private var scale: CGFloat {
        guard !reduceMotion else { return 1 }
        return switch displayedPhase {
        case .entering: DesignTokens.Motion.openScale
        case .shown: 1
        case .leaving: DesignTokens.Motion.closeScale
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if let banner = model.banner {
                bannerBar(banner)
                Divider()
            }
            editorSurface
            Divider()
            footerBar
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
        .scaleEffect(scale, anchor: .top)
        .opacity(displayedPhase == .shown ? 1 : 0)
        .onChange(of: model.isPresented, initial: true) { _, presented in
            present(presented)
        }
    }

    // MARK: - Subviews

    private var headerBar: some View {
        ZStack {
            WindowDragHandle()
            HStack(spacing: ScratchpadTokens.Layout.headerSpacing) {
                Text(ScratchpadTokens.Copy.title)
                    .font(ScratchpadTokens.Typography.headerTitle)
                    .foregroundStyle(.primary)
                    .allowsHitTesting(false)

                if model.taskSummary.total > 0 {
                    Text(ScratchpadTokens.Copy.taskCounter(
                        completed: model.taskSummary.completed,
                        total: model.taskSummary.total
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
                        completed: model.taskSummary.completed,
                        total: model.taskSummary.total
                    ))
                    .allowsHitTesting(false)
                }

                Spacer(minLength: 0)

                Button {
                    model.onDismiss()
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

    private func bannerBar(_ banner: ScratchpadModel.Banner) -> some View {
        let tint: Color = banner.severity == .warning ? DesignTokens.Palette.warning : DesignTokens.Palette.error
        let symbol = banner.severity == .warning ? ScratchpadTokens.Symbol.warning : ScratchpadTokens.Symbol.error

        return HStack(spacing: ScratchpadTokens.Layout.bannerSpacing) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(banner.message)
                .font(ScratchpadTokens.Typography.banner)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if banner.canRetry {
                Button(ScratchpadTokens.Copy.retry) {
                    model.retry()
                }
                .controlSize(.small)
                .launcherButtonStyle()
            }
            if banner.canStartFresh {
                Button(ScratchpadTokens.Copy.startFresh, role: .destructive) {
                    model.startFresh()
                }
                .controlSize(.small)
                .tint(DesignTokens.Palette.destructiveAction)
                .launcherButtonStyle(prominent: true)
            }
        }
        .padding(.horizontal, ScratchpadTokens.Layout.bannerHorizontalPadding)
        .padding(.vertical, ScratchpadTokens.Layout.bannerVerticalPadding)
        .background(tint.opacity(ScratchpadTokens.Palette.bannerFillOpacity))
    }

    private var editorSurface: some View {
        ZStack(alignment: .topLeading) {
            ScratchpadEditorView(model: model, onAttachTextView: onAttachTextView)
            if model.text.isEmpty, model.isEditable {
                Text(ScratchpadTokens.Copy.placeholder)
                    .font(ScratchpadTokens.Typography.placeholder)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, ScratchpadTokens.Layout.placeholderLeadingOffset)
                    .padding(.top, ScratchpadTokens.Layout.placeholderTopOffset)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerBar: some View {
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
            if model.canClearDone {
                Button(ScratchpadTokens.Copy.clearDone) {
                    model.clearDoneTasks()
                }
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

    private func present(_ presented: Bool) {
        if presented {
            phase = .entering
            Task { @MainActor in
                withAnimation(DesignTokens.motion(DesignTokens.Motion.open, reduceMotion: reduceMotion)) {
                    phase = .shown
                }
            }
        } else {
            withAnimation(DesignTokens.motion(DesignTokens.Motion.close, reduceMotion: reduceMotion)) {
                phase = .leaving
            }
        }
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
