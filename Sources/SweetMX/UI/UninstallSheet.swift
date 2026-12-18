// Top-level uninstall sheet view coordinating confirmation layout budgeting and result handoff.
//
// Measures notice and list heights dynamically so the sheet stays within the launcher panel height
// while guaranteeing at least one full row remains visible before notices begin scrolling.

import SwiftUI

/// The content of the uninstall sheet: the confirmation while the person decides, the result list
/// after a move that left something behind. One view for both, so the result appears in the same
/// sheet window instead of a second prompt.
///
/// `UninstallPrompt` hosts it; `UninstallSheetModel` owns every decision, and this view only draws it.
struct UninstallSheetView: View {
    let model: UninstallSheetModel

    var body: some View {
        Group {
            if model.showsResults {
                AnyView(UninstallResultView(model: model))
            } else {
                AnyView(UninstallConfirmationView(model: model))
            }
        }
        .padding(DesignTokens.Metrics.uninstallSheetPadding)
        .frame(width: DesignTokens.Metrics.uninstallSheetWidth, alignment: .leading)
        // The sheet window follows the content, so it must report its full height, not the window's.
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self, of: \.size) { model.onSizeChange($0) }
    }
}

/// The question: what the app is, what else can move, what stays, and the one destructive button.
private struct UninstallConfirmationView: View {
    let model: UninstallSheetModel
    @FocusState private var listFocused: Bool
    /// Measured heights of the whole confirmation and of its list, so the list can give up exactly the
    /// room the rest needs and the sheet stays within the launcher panel.
    @State private var contentHeight: CGFloat = 0
    @State private var listHeight: CGFloat = 0
    @State private var noticesHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Metrics.uninstallBlockSpacing) {
            // Erased at each block boundary. Measured once, this saved about 14 KiB of app binary.
            AnyView(header)
            if let refusal = model.refusal {
                // The header already says the app cannot be removed; the box gives only the reason.
                UninstallNoticeBox(title: nil, message: DesignTokens.Copy.uninstallRefusal(refusal), severity: .blocking)
            }
            if !model.notices.isEmpty {
                UninstallNoticeStack(model: model, maxHeight: noticesLimit)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { noticesHeight = $0 }
            }
            AnyView(content)
            AnyView(footer)
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
    }

    /// Height the panel leaves for the blocks inside the padding.
    private var room: CGFloat {
        DesignTokens.Metrics.uninstallSheetMaxHeight - 2 * DesignTokens.Metrics.uninstallSheetPadding
    }

    /// Everything that never gives way (header, choice, footer, gaps), so the two blocks that do can
    /// share what is left.
    private var fixedHeight: CGFloat {
        contentHeight - listHeight - noticesHeight
    }

    /// The list's height limit: what is left of the panel height after everything else, up to the usual
    /// maximum. It never drops below one whole row: a half row says nothing, and the notices give way
    /// first (see `noticesLimit`).
    private var listLimit: CGFloat {
        let left = room - fixedHeight - noticesHeight
        return min(max(left, DesignTokens.Metrics.uninstallListMinHeight), DesignTokens.Metrics.uninstallListMaxHeight)
    }

    /// The notices' height limit: what the panel leaves once the list has its one-row floor. Past it the
    /// notices scroll, so every notice stays reachable and the sheet stays within the launcher.
    private var noticesLimit: CGFloat {
        max(room - fixedHeight - DesignTokens.Metrics.uninstallListMinHeight, DesignTokens.Metrics.uninstallNoticesMinHeight)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Metrics.uninstallLineSpacing) {
            Text(model.title)
                .font(DesignTokens.Typography.confirmationTitle)
                .accessibilityAddTraits(.isHeader)
            Text(model.appLocation)
                .font(DesignTokens.Typography.uninstallDetail)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.fullPath(URL(fileURLWithPath: model.bundlePath)))
            if model.appIsRunning, !model.isBlocked {
                Text(DesignTokens.Copy.uninstallAppRunning(model.displayName))
                    .font(DesignTokens.Typography.uninstallDetail)
                    .foregroundStyle(DesignTokens.Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .scanning:
            HStack(spacing: DesignTokens.Metrics.tightSpacing) {
                ProgressView().controlSize(.small)
                Text(DesignTokens.Copy.uninstallScanning)
                    .font(DesignTokens.Typography.uninstallDetail)
                    .foregroundStyle(.secondary)
            }
        case .ready, .moving, .finished:
            if !model.isBlocked {
                choice
                list
            }
        }
    }

    @ViewBuilder
    private var choice: some View {
        if model.rows.contains(where: { !$0.isLocked }) {
            // A mix of ticks selects no segment: neither name would be true.
            Picker(DesignTokens.Copy.uninstallChoiceLabel, selection: Binding<UninstallSheetModel.Choice?>(
                get: { model.choice },
                set: { $0.map(model.setChoice) }
            )) {
                Text(DesignTokens.Copy.uninstallChoiceAppOnly).tag(UninstallSheetModel.Choice?.some(.appOnly))
                Text(DesignTokens.Copy.uninstallChoiceEverything).tag(UninstallSheetModel.Choice?.some(.everything))
            }
            .pickerStyle(.segmented)
            // Picker's title already supplies the VoiceOver label when visually hidden; adding
            // .accessibilityLabel here makes macOS speak "What to move, What to move".
            .labelsHidden()
            .accessibilityHint(DesignTokens.Copy.uninstallChoiceHelp)
            .help(DesignTokens.Copy.uninstallChoiceHelp)
            .disabled(!model.canChoose)
        }
    }

    @ViewBuilder
    private var list: some View {
        if model.rows.isEmpty {
            Text(DesignTokens.Copy.uninstallNoRelatedItems)
                .font(DesignTokens.Typography.uninstallDetail)
                .foregroundStyle(.secondary)
        } else {
            UninstallRowList(model: model, maxHeight: listLimit)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { listHeight = $0 }
                // Drop focus outside `.ready` so Space cannot toggle items while scanning or moving.
                .focusable(model.phase == .ready)
                .focused($listFocused)
                .onKeyPress(.space) {
                    model.toggleFocusedRow()
                    return .handled
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(DesignTokens.Copy.uninstallRelatedListLabel)
                .accessibilityHint(DesignTokens.Copy.uninstallRelatedListHelp)
                .onAppear { listFocused = true }
                .onChange(of: model.listFocusRequests) { listFocused = true }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Metrics.uninstallLineSpacing) {
            if model.phase == .moving {
                HStack(spacing: DesignTokens.Metrics.tightSpacing) {
                    ProgressView().controlSize(.small)
                    Text(DesignTokens.Copy.uninstallMoving)
                }
                .font(DesignTokens.Typography.uninstallDetail)
            } else if !model.isBlocked {
                Text(DesignTokens.Copy.uninstallTrashFooter)
                if model.hasLockedRows {
                    Text(DesignTokens.Copy.uninstallSomeItemsStay)
                }
            }
            buttons
                .padding(.top, DesignTokens.Metrics.confirmationButtonTopSpacing)
            if let note = model.administratorNote {
                Text(note)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(DesignTokens.Typography.uninstallDetail)
        .foregroundStyle(.secondary)
    }

    private var buttons: some View {
        HStack(spacing: DesignTokens.Metrics.inlineSpacing) {
            Spacer(minLength: 0)
            Button(DesignTokens.Copy.cancel) { model.close() }
                .launcherButtonStyle()
                .disabled(!model.canCancel)
            if model.isBlocked {
                exitButton
            } else {
                Button(role: .destructive) {
                    model.confirm()
                } label: {
                    Text(model.confirmTitle)
                }
                .launcherButtonStyle(prominent: true)
                .tint(DesignTokens.Palette.destructiveAction)
                .disabled(!model.canConfirm)
                .help(DesignTokens.Copy.uninstallConfirmHelp)
            }
        }
        .controlSize(.large)
        .foregroundStyle(.primary)
    }

    /// A blocked or refused app gets a way to finish elsewhere: the vendor page when a blocking notice
    /// names one, Finder otherwise.
    @ViewBuilder
    private var exitButton: some View {
        if let page = model.blockingPage {
            Button(DesignTokens.Copy.uninstallOpenInstructions) { model.openInstructions(page) }
                .launcherButtonStyle(prominent: true)
        } else {
            Button(DesignTokens.Copy.uninstallShowInFinder) {
                model.showInFinder(URL(fileURLWithPath: model.bundlePath))
            }
            .launcherButtonStyle(prominent: true)
        }
    }
}
