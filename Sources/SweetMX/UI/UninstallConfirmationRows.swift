// Scrollable notice stack and selectable/locked related-item row builders for the uninstall sheet.
//
// Extracted from `UninstallSheet` so the top-level sheet stays focused on layout budgeting and
// type-erased block composition while row/notice presentation lives in its own cohesive unit.

import SwiftUI

/// The notices above the list. Scrolls past `maxHeight` so a crowded sheet keeps its list readable
/// instead of cutting a row in half; with room to spare it is as tall as its notices.
struct UninstallNoticeStack: View {
    let model: UninstallSheetModel
    let maxHeight: CGFloat
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Metrics.uninstallBlockSpacing) {
                ForEach(Array(model.notices.enumerated()), id: \.offset) { _, notice in
                    UninstallNoticeView(notice: notice, model: model)
                }
            }
            // Shrink-wrap short notice stacks instead of reserving `maxHeight` of blank space.
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
        }
        .frame(height: min(contentHeight, maxHeight))
    }
}

/// The related rows in two groups: what can move, then what stays. Scrolls past a fixed height so a
/// long list cannot push the buttons off the launcher.
struct UninstallRowList: View {
    let model: UninstallSheetModel
    let maxHeight: CGFloat
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Metrics.uninstallRowSpacing) {
                    section(DesignTokens.Copy.uninstallSelectableSection, locked: false)
                    section(DesignTokens.Copy.uninstallLockedSection, locked: true)
                }
                // Shrink-wrap short lists instead of reserving `maxHeight` of blank space.
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
            }
            .frame(height: min(contentHeight, maxHeight))
            .onChange(of: model.focusedRow) { _, row in
                if let row {
                    proxy.scrollTo(model.rows[row].id)
                }
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, locked: Bool) -> some View {
        let indices = model.rows.indices.filter { model.rows[$0].isLocked == locked }
        if !indices.isEmpty {
            Text(title)
                .font(DesignTokens.Typography.uninstallSection)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(indices, id: \.self) { index in
                UninstallRowView(model: model, index: index)
                    .id(model.rows[index].id)
            }
        }
    }
}

/// One related item: kind, path, size, and what removing it does, or why it is locked.
private struct UninstallRowView: View {
    let model: UninstallSheetModel
    let index: Int

    private var row: UninstallSheetModel.Row {
        model.rows[index]
    }

    var body: some View {
        UninstallRowLayout(
            symbol: markSymbol,
            symbolColor: row.isLocked ? .secondary : .accentColor,
            kind: DesignTokens.Copy.uninstallKind(row.item.kind),
            kindMark: matchMark,
            title: nil,
            path: path,
            fullPath: model.fullPath(row.item.url),
            detail: detail,
            onReveal: row.isLocked ? { model.showInFinder(row.item.url) } : nil,
            revealDisabled: model.phase == .moving
        )
        .background(
            DesignTokens.Palette.appTint.opacity(model.focusedRow == index ? DesignTokens.Palette.uninstallFocusOpacity : 0),
            in: RoundedRectangle(cornerRadius: DesignTokens.Metrics.uninstallCornerRadius)
        )
        .contentShape(Rectangle())
        .onTapGesture { model.toggle(index) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityValue(spokenState)
        // Omit `.isToggle` on locked rows so VoiceOver never implies they can be checked.
        .accessibilityAddTraits(row.isLocked ? [] : .isToggle)
        .accessibilityActions {
            // A locked row cannot change, so it offers no action that would do nothing.
            if !row.isLocked {
                Button(DesignTokens.Copy.uninstallToggleAction) { model.toggle(index) }
            }
            Button(DesignTokens.Copy.uninstallShowInFinder) { model.showInFinder(row.item.url) }
        }
    }

    private var markSymbol: String {
        if row.isLocked {
            return DesignTokens.Symbol.uninstallLocked
        }
        return row.isTicked ? DesignTokens.Symbol.uninstallChecked : DesignTokens.Symbol.uninstallUnchecked
    }

    /// Only selectable rows carry the mark: on a locked row the lock reason already says how sure the scan is.
    private var matchMark: String? {
        guard !row.isLocked else { return nil }
        switch row.item.match {
        case .bundleID: return nil
        case .name: return DesignTokens.Copy.uninstallMatchedByName
        case .homebrew: return DesignTokens.Copy.uninstallListedByHomebrew
        }
    }

    private var path: String {
        model.displayPath(row.item.url)
    }

    private var size: String {
        row.item.sizeBytes.map(model.sizeText) ?? DesignTokens.Copy.uninstallSizeUnknown
    }

    private var detail: String {
        if let lock = row.item.lock {
            return DesignTokens.Copy.uninstallLockReason(lock)
        }
        return [size, DesignTokens.Copy.uninstallEffect(row.item.kind)].joined(separator: DesignTokens.Copy.uninstallDetailSeparator)
    }

    private var spokenLabel: String {
        [DesignTokens.Copy.uninstallKind(row.item.kind), path, size]
            .joined(separator: DesignTokens.Copy.labelSeparator)
    }

    private var spokenState: String {
        if let lock = row.item.lock {
            return DesignTokens.Copy.uninstallRowLocked(DesignTokens.Copy.uninstallLockReason(lock))
        }
        return row.isTicked ? DesignTokens.Copy.uninstallRowSelected : DesignTokens.Copy.uninstallRowNotSelected
    }
}

/// One notice from the scan, with the Homebrew command to copy or the vendor's page.
private struct UninstallNoticeView: View {
    let notice: UninstallNotice
    let model: UninstallSheetModel

    var body: some View {
        UninstallNoticeBox(
            title: DesignTokens.Copy.uninstallNoticeTitle(notice),
            message: DesignTokens.Copy.uninstallNoticeBody(notice),
            severity: severity
        ) {
            switch notice {
            case let .homebrew(command):
                Text(command)
                    .font(DesignTokens.Typography.uninstallCommand)
                    // Allow direct copying since SweetMX does not invoke Homebrew itself.
                    .textSelection(.enabled)
            case let .vendorUninstaller(_, page):
                Button(DesignTokens.Copy.uninstallOpenInstructions) { model.openInstructions(page) }
                    .buttonStyle(.link)
                    // Avoid closing the sheet via `leave()` during scanning or an active move.
                    .disabled(model.phase != .ready)
            case .blocked:
                EmptyView()
            }
        }
    }

    private var severity: UninstallNoticeSeverity {
        switch notice {
        case .homebrew: .information
        case .vendorUninstaller: .warning
        case .blocked: .blocking
        }
    }
}
