// Visual, typography, copy, geometry, and accessibility tokens for Quick Scratchpad.
//
// Centralizes every dimension, color, font scale, and label used by `ScratchpadPanel`,
// `ScratchpadView`, `ScratchpadTextView`, `ScratchpadStyler`, and `ScratchpadController` so the
// floating scratchpad stays visually cohesive with SweetMX's macOS 26 Liquid Glass launcher and
// shares one source of truth with `DesignTokens`, `ScratchpadFrame`, and `ScratchpadStore`.

import AppKit
import SwiftUI

/// Namespaced visual, typography, layout, copy, and accessibility tokens owned by Quick Scratchpad.
enum ScratchpadTokens {
    /// Geometry and spacing for the floating scratchpad panel and its chrome.
    enum Layout {
        static let defaultSize = CGSize(width: 440, height: 520)
        static let minSize = CGSize(
            width: ScratchpadFrame.Limit.widthRange.lowerBound,
            height: ScratchpadFrame.Limit.heightRange.lowerBound
        )
        static let maxSize = CGSize(
            width: ScratchpadFrame.Limit.widthRange.upperBound,
            height: ScratchpadFrame.Limit.heightRange.upperBound
        )
        /// Default normalized screen-relative anchor placing the scratchpad in the calm right-upper third.
        static let defaultRelX: Double = 0.92
        static let defaultRelY: Double = 0.16
        static let cornerRadius: CGFloat = 22
        static let headerHeight: CGFloat = 38
        static let footerHeight: CGFloat = 32
        static let horizontalPadding: CGFloat = 16
        static let headerSpacing: CGFloat = 8
        static let footerHintSpacing: CGFloat = 12
        static let badgeHorizontalPadding: CGFloat = 7
        static let badgeVerticalPadding: CGFloat = 2
        static let closeButtonSize: CGFloat = 22
        static let bannerHorizontalPadding: CGFloat = 14
        static let bannerVerticalPadding: CGFloat = 8
        static let bannerSpacing: CGFloat = 8
        static let editorInset = CGSize(width: 14, height: 12)
        static let placeholderLeadingOffset: CGFloat = 20
        static let placeholderTopOffset: CGFloat = 12
    }

    /// Timing constants for frame persistence debouncing.
    enum Timing {
        static let frameSaveDelay: Duration = .milliseconds(250)
    }

    /// Colors tuned to harmonize with SweetMX's violet-slate Liquid Glass palette in light and dark modes.
    enum Palette {
        static let accentTint = DesignTokens.Palette.appTint
        static let accentInk = DesignTokens.Palette.appInk
        static let badgeFillOpacity: Double = 0.14
        static let bannerFillOpacity: Double = 0.14
        static let inlineCodeBackgroundOpacity: CGFloat = 0.12
        static let codeBlockBackgroundOpacity: CGFloat = 0.09
        static let codeBlockBorderOpacity: CGFloat = 0.18
        static let blockquoteBarOpacity: CGFloat = 0.55
        static let checkboxStrokeAlpha: CGFloat = 0.45

        private static let inkLight = DesignTokens.Palette.appInkLightRGB
        private static let inkDark = DesignTokens.Palette.appInkDarkRGB
        private static let checkboxStrokeLight: (CGFloat, CGFloat, CGFloat) = (0.18, 0.16, 0.24)
        private static let checkboxStrokeDark: (CGFloat, CGFloat, CGFloat) = (0.90, 0.88, 0.96)
        private static let checkmarkLight: (CGFloat, CGFloat, CGFloat) = (1, 1, 1)
        private static let checkmarkDark: (CGFloat, CGFloat, CGFloat) = (0.10, 0.08, 0.15)

        /// Accent color for checked checkboxes and clickable links in AppKit text rendering.
        static let editorAccent = DesignTokens.Palette.dynamicNSColor(light: inkLight, dark: inkDark)

        /// Subtle tinted fill behind inline code spans, resolving dynamically per appearance.
        static let inlineCodeBackground = DesignTokens.Palette.dynamicNSColor(
            light: inkLight,
            dark: inkDark,
            alpha: inlineCodeBackgroundOpacity
        )

        /// Subtle tinted wash behind fenced code block regions.
        static let codeBlockBackground = DesignTokens.Palette.dynamicNSColor(
            light: inkLight,
            dark: inkDark,
            alpha: codeBlockBackgroundOpacity
        )

        /// Subtle outline around fenced code block cards.
        static let codeBlockBorder = DesignTokens.Palette.dynamicNSColor(
            light: inkLight,
            dark: inkDark,
            alpha: codeBlockBorderOpacity
        )

        /// Vertical bar accent beside blockquote lines.
        static let blockquoteBar = DesignTokens.Palette.dynamicNSColor(
            light: inkLight,
            dark: inkDark,
            alpha: blockquoteBarOpacity
        )

        /// Unchecked checkbox outline color, resolving dynamically for light and dark surfaces.
        static let checkboxStroke = DesignTokens.Palette.dynamicNSColor(
            light: checkboxStrokeLight,
            dark: checkboxStrokeDark,
            alpha: checkboxStrokeAlpha
        )

        /// Crisp checkmark glyph color contrasting strongly against `editorAccent` in light and dark modes.
        static let checkboxCheckmark = DesignTokens.Palette.dynamicNSColor(
            light: checkmarkLight,
            dark: checkmarkDark
        )
    }

    /// SwiftUI text hierarchy for the header, banner, placeholder, and footer.
    enum Typography {
        static let headerTitle = Font.subheadline.weight(.semibold)
        static let taskBadge = Font.caption.weight(.medium).monospacedDigit()
        static let banner = Font.caption.weight(.medium)
        static let clearDone = Font.callout.weight(.medium)
        static let closeIcon = Font.caption.weight(.semibold)
        static let placeholder = Font.system(size: Editor.bodyFontSize, weight: .regular)
    }

    /// AppKit font metrics, paragraph geometry, and vector checkbox sizing for `ScratchpadStyler`.
    enum Editor {
        static let bodyFontSize: CGFloat = 13.5
        static let heading1FontSize: CGFloat = 19
        static let heading2FontSize: CGFloat = 16.5
        static let heading3FontSize: CGFloat = 14.5
        static let codeFontSize: CGFloat = 12.5
        /// Fixed-pitch font size for hidden `- [ ] ` / `- [x] ` marker slots so checked and unchecked
        /// checkboxes occupy the exact same width with zero horizontal jitter.
        static let taskMarkerFontSize: CGFloat = 7.0
        /// Near-zero font size used to visually collapse inactive Markdown delimiters without mutating text.
        static let hiddenSyntaxFontSize: CGFloat = 0.1
        static let lineSpacing: CGFloat = 4
        static let paragraphSpacing: CGFloat = 4
        static let minimumLineHeight: CGFloat = 19
        static let codeLineSpacingScale: CGFloat = 0.75
        static let codeParagraphSpacing: CGFloat = 1
        static let heading1SpacingBefore: CGFloat = 6
        static let heading2SpacingBefore: CGFloat = 4
        static let heading3SpacingBefore: CGFloat = 2
        static let taskHangingIndent: CGFloat = 26
        static let bulletHangingIndent: CGFloat = 16
        static let orderedHangingIndent: CGFloat = 22
        static let indentPerSpace: CGFloat = 6.5
        /// Caps visual hanging-indent caching and wrapping so deeply indented pasted text stays readable.
        static let maxHangingIndentSpaces = 16
        static let blockquoteIndent: CGFloat = 14
        static let blockquoteBarWidth: CGFloat = 2.5
        static let blockquoteBarLeadingOffset: CGFloat = 3
        static let blockquoteBarVerticalInset: CGFloat = 1.5
        static let codeBlockCornerRadius: CGFloat = 8
        static let codeBlockHorizontalInset: CGFloat = 6
        static let codeBlockVerticalInset: CGFloat = 2
        static let checkboxSide: CGFloat = 14.5
        static let checkboxCornerRadius: CGFloat = 4
        static let checkboxLineWidth: CGFloat = 1.35
        static let checkboxHitPadding: CGFloat = 5
        static let checkboxOffsetX: CGFloat = 1
        static let checkboxOpticalShiftY: CGFloat = 0.5
        static let halfFactor: CGFloat = 0.5
        static let pairFactor: CGFloat = 2
        static let checkmarkStrokeWidth: CGFloat = 1.8
        static let checkmarkStartXFraction: CGFloat = 0.24
        static let checkmarkStartYFraction: CGFloat = 0.52
        static let checkmarkMidXFraction: CGFloat = 0.43
        static let checkmarkMidYFraction: CGFloat = 0.71
        static let checkmarkEndXFraction: CGFloat = 0.76
        static let checkmarkEndYFraction: CGFloat = 0.30
    }

    /// SF Symbol names for scratchpad chrome.
    enum Symbol {
        static let close = "xmark"
        static let warning = DesignTokens.Symbol.warning
        static let error = DesignTokens.Symbol.error
    }

    /// User-facing strings, banner notices, footer hints, and Undo action names for Quick Scratchpad.
    enum Copy {
        static let title = "Scratchpad"
        static let placeholder = "Write a note or type - [ ] for a task…"
        static let windowLabel = "Quick Scratchpad"
        static let windowHelp = "Floating Markdown scratchpad and to-do list"
        static let editorLabel = "Scratchpad editor"
        static let closeLabel = "Close scratchpad"
        static let clearDone = "Clear Done"
        static let retry = "Retry"
        static let startFresh = "Start Fresh"
        static let overLimitBanner = "Over \(ScratchpadStore.maxKiB) KiB limit — trim to save"
        static let corruptBanner = "Scratchpad file contains invalid UTF-8 and is locked read-only."
        static let refusedUnsafeBanner = "Scratchpad file failed security or \(ScratchpadStore.maxKiB) KiB size checks and is locked read-only."
        static let taskKeyCap = "⌘⏎"
        static let taskKeySpoken = "Command Return"
        static let actionTask = "Task"
        static let boldKeyCap = "⌘B"
        static let boldKeySpoken = "Command B"
        static let actionBold = "Bold"
        static let undoToggleCheckbox = "Toggle Task"
        static let undoClearDone = "Clear Done Tasks"
        static let undoPasteClip = "Paste Clip"
        static let undoFormat = "Format Markdown"
        static let undoIndent = "Indent"
        static let undoOutdent = "Outdent"
        static let undoNewListItem = "New List Item"

        static func taskCounter(completed: Int, total: Int) -> String {
            "\(completed)/\(total)"
        }

        static func taskCounterSpoken(completed: Int, total: Int) -> String {
            "\(completed) of \(total) tasks completed"
        }
    }

    /// Accessibility identifiers for Quick Scratchpad automation and tests.
    enum Identifier {
        static let window = "SweetMXScratchpadWindow"
        static let editor = "SweetMXScratchpadEditor"
        static let clearDone = "SweetMXScratchpadClearDone"
    }
}
