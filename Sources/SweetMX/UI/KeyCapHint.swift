// Shared footer key-cap badge and action hint view for SweetMX panels.
//
// Reused by `FooterBar` and `ScratchpadView` so keyboard hints keep identical proportions,
// Increase Contrast edges, Reduce Transparency fills, and VoiceOver labels across every panel.

import SwiftUI

/// One key face rendered inside a `KeyCapHint`.
///
/// Uses an SF Symbol where macOS provides a clear glyph and explicit text with a spoken label
/// where symbols are ambiguous (such as `esc`).
enum KeyCap: Hashable {
    case symbol(String)
    case text(String, spokenAs: String)
}

/// Compact key-cap cluster followed by its action name for panel footers.
struct KeyCapHint: View {
    /// Solid fill instead of glass: a key cap is a label, and an opaque system fill also stays
    /// legible under Reduce Transparency.
    private static let keyCapShape = RoundedRectangle(cornerRadius: DesignTokens.Metrics.keyCapCornerRadius)

    let keys: [KeyCap]
    let action: String

    var body: some View {
        HStack(spacing: DesignTokens.Metrics.hintSpacing) {
            ForEach(keys, id: \.self) { key in
                keyCap(key)
                    .font(DesignTokens.Typography.keyCap)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, DesignTokens.Metrics.keyCapHorizontalPadding)
                    .padding(.vertical, DesignTokens.Metrics.keyCapVerticalPadding)
                    .frame(minWidth: DesignTokens.Metrics.keyCapMinWidth)
                    .background(.quaternary, in: Self.keyCapShape)
                    // The system separator color strengthens itself under Increase Contrast, so the cap
                    // keeps a visible edge without a contrast branch here.
                    .overlay {
                        Self.keyCapShape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: DesignTokens.Metrics.hairline)
                    }
            }
            Text(action)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(.secondary)
        // Combine key caps and action text so VoiceOver announces one shortcut hint.
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func keyCap(_ cap: KeyCap) -> some View {
        switch cap {
        case let .symbol(name):
            Image(systemName: name)
        case let .text(label, spokenAs):
            Text(label).accessibilityLabel(spokenAs)
        }
    }
}
