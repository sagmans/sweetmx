// Visual, typography, copy, geometry, and accessibility tokens for Quick Scratchpad.
//
// Centralizes every dimension, color, font scale, and label used by `ScratchpadPanel`,
// `ScratchpadView`, `ScratchpadTextView`, `ScratchpadStyler`, and `ScratchpadController` so the
// floating scratchpad stays visually cohesive with SweetMX's macOS 26 Liquid Glass launcher and
// shares one source of truth with `DesignTokens`, `ScratchpadFrame`, and `ScratchpadStore`.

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
        static let footerHorizontalPadding: CGFloat = 14
        static let headerSpacing: CGFloat = 8
        static let footerHintSpacing: CGFloat = 8
        static let badgeHorizontalPadding: CGFloat = 7
        static let badgeVerticalPadding: CGFloat = 2
        static let closeButtonSize: CGFloat = 22
        static let bannerHorizontalPadding: CGFloat = 14
        static let bannerVerticalPadding: CGFloat = 8
        static let bannerSpacing: CGFloat = 8
        static let editorInset = CGSize(width: 14, height: 12)
        /// Matches `editorInset.width + Editor.lineFragmentPadding` so the empty placeholder sits
        /// flush on the live TextKit caret column.
        static let placeholderLeadingOffset: CGFloat = editorInset.width + Editor.lineFragmentPadding
        /// Matches `editorInset.height + Editor.placeholderBaselineShift` so the empty placeholder's
        /// optical baseline matches TextKit's first line under `Editor.minimumLineHeight`.
        static let placeholderTopOffset: CGFloat = editorInset.height + Editor.placeholderBaselineShift
    }

    /// Timing constants for frame persistence debouncing.
    enum Timing {
        static let frameSaveDelay: Duration = .milliseconds(250)
    }

    /// Named sRGB + alpha swatches tuned to SweetMX's violet-plum Liquid Glass identity.
    ///
    /// Compile-time `DynamicRGBA` swatches fold cleanly into `ScratchpadStylePalette.shared` so every
    /// dynamic AppKit `NSColor` is instantiated once without per-token lazy global thunks or cycles.
    enum Palette {
        static let accentTint = DesignTokens.Palette.appTint
        static let accentInk = DesignTokens.Palette.appInk
        static let badgeFillOpacity: Double = 0.14
        static let bannerFillOpacity: Double = 0.14
        /// Subtle translucent readability wash layered above Liquid Glass so floating inactive
        /// scratchpad text clears WCAG AA contrast even over bright, high-contrast wallpapers.
        static let surfaceScrimOpacity: Double = 0.52
        /// Stronger readability wash when macOS Increase Contrast is enabled.
        static let increasedSurfaceScrimOpacity: Double = 0.78

        private static let opaque: CGFloat = 1
        private static let inlineCodeFillLightAlpha: CGFloat = 0.14
        private static let inlineCodeFillDarkAlpha: CGFloat = 0.22
        private static let inlineCodeBorderLightAlpha: CGFloat = 0.24
        private static let inlineCodeBorderDarkAlpha: CGFloat = 0.28
        private static let codeBlockFillLightAlpha: CGFloat = 0.84
        private static let codeBlockFillDarkAlpha: CGFloat = 0.86
        private static let codeBlockBorderLightAlpha: CGFloat = 0.38
        private static let codeBlockBorderDarkAlpha: CGFloat = 0.36
        private static let codeBadgeFillLightAlpha: CGFloat = 0.10
        private static let codeBadgeFillDarkAlpha: CGFloat = 0.16
        private static let blockquoteBarAlpha: CGFloat = 0.82
        private static let checkboxStrokeAlpha: CGFloat = 0.80

        /// Checked checkbox fill and text insertion caret.
        static let editorAccent: DesignTokens.DynamicRGBA = ((0.34, 0.20, 0.60, opaque), (0.78, 0.70, 0.99, opaque))
        /// Royal-violet (light) and luminous-lavender (dark) heading ink.
        static let heading: DesignTokens.DynamicRGBA = ((0.27, 0.14, 0.55, opaque), (0.85, 0.75, 1.00, opaque))
        /// High-contrast plum-tinted ink giving bold emphasis warmth beyond font weight.
        static let bold: DesignTokens.DynamicRGBA = ((0.20, 0.10, 0.36, opaque), (0.95, 0.90, 1.00, opaque))
        /// Orchid-plum (light) and rose-lilac (dark) italic ink harmonizing with `clipInk`.
        static let italic: DesignTokens.DynamicRGBA = ((0.46, 0.14, 0.42, opaque), (0.98, 0.72, 0.88, opaque))
        /// Vivid iris-indigo (light) and periwinkle-lavender (dark) clickable link ink.
        static let link: DesignTokens.DynamicRGBA = ((0.20, 0.19, 0.74, opaque), (0.68, 0.72, 1.00, opaque))
        /// Plum-magenta (light) and bright orchid (dark) monospace inline-code ink.
        static let inlineCode: DesignTokens.DynamicRGBA = ((0.40, 0.12, 0.46, opaque), (0.95, 0.74, 1.00, opaque))
        /// Tinted lavender pill backing inline code spans over Liquid Glass.
        static let inlineCodeBackground: DesignTokens.DynamicRGBA = (
            (0.44, 0.28, 0.70, inlineCodeFillLightAlpha),
            (0.62, 0.50, 0.92, inlineCodeFillDarkAlpha)
        )
        /// Soft hairline outline framing rounded inline code pills without harsh boxes.
        static let inlineCodeBorder: DesignTokens.DynamicRGBA = (
            (0.42, 0.28, 0.68, inlineCodeBorderLightAlpha),
            (0.70, 0.60, 0.96, inlineCodeBorderDarkAlpha)
        )
        /// Subtle badge backing for the top-right language label on inactive fenced code cards.
        static let codeLanguageBadgeFill: DesignTokens.DynamicRGBA = (
            (0.42, 0.28, 0.68, codeBadgeFillLightAlpha),
            (0.74, 0.66, 0.96, codeBadgeFillDarkAlpha)
        )
        /// Frosted lavender (light) and deep eggplant-slate (dark) fenced code card fill.
        static let codeBlockBackground: DesignTokens.DynamicRGBA = (
            (0.96, 0.94, 0.99, codeBlockFillLightAlpha),
            (0.09, 0.07, 0.15, codeBlockFillDarkAlpha)
        )
        /// Crisp violet outline framing fenced code cards over Liquid Glass.
        static let codeBlockBorder: DesignTokens.DynamicRGBA = (
            (0.42, 0.30, 0.66, codeBlockBorderLightAlpha),
            (0.68, 0.58, 0.92, codeBlockBorderDarkAlpha)
        )
        /// Ultra-high-contrast royal-plum (light) and lilac-white (dark) fenced code ink.
        static let codeBlock: DesignTokens.DynamicRGBA = ((0.16, 0.09, 0.30, opaque), (0.94, 0.91, 1.00, opaque))
        /// Readable slate-violet (light) and soft lavender (dark) fence delimiter and tag ink.
        static let codeFence: DesignTokens.DynamicRGBA = ((0.36, 0.23, 0.58, opaque), (0.77, 0.69, 0.97, opaque))
        /// Amethyst-tinted ink replacing washed-out gray on blockquote lines.
        static let blockquote: DesignTokens.DynamicRGBA = ((0.30, 0.19, 0.46, opaque), (0.85, 0.79, 0.97, opaque))
        /// High-visibility violet vertical accent bar beside blockquotes.
        static let blockquoteBar: DesignTokens.DynamicRGBA = (
            (0.42, 0.28, 0.70, blockquoteBarAlpha),
            (0.76, 0.66, 0.98, blockquoteBarAlpha)
        )
        /// Dusty-violet (light) and dusty-lavender (dark) ink for completed tasks and strikethrough.
        static let completed: DesignTokens.DynamicRGBA = ((0.38, 0.30, 0.52, opaque), (0.71, 0.65, 0.84, opaque))
        /// Readable purple-violet ink for list markers and active-line Markdown delimiters.
        static let syntax: DesignTokens.DynamicRGBA = ((0.36, 0.25, 0.56, opaque), (0.76, 0.68, 0.96, opaque))
        /// Unchecked checkbox outline sharing the violet `syntax` hue at glass-ready opacity.
        static let checkboxStroke: DesignTokens.DynamicRGBA = (
            (syntax.light.0, syntax.light.1, syntax.light.2, checkboxStrokeAlpha),
            (syntax.dark.0, syntax.dark.1, syntax.dark.2, checkboxStrokeAlpha)
        )
        /// Crisp checkmark glyph contrasting strongly against `editorAccent`.
        static let checkboxCheckmark: DesignTokens.DynamicRGBA = ((1, 1, 1, opaque), (0.10, 0.08, 0.15, opaque))
        /// Soft lavender placeholder tint keeping the empty-editor hint legible over Liquid Glass.
        static let placeholderInk = DesignTokens.Palette.dynamicColor(
            light: (0.38, 0.30, 0.52),
            dark: (0.72, 0.66, 0.86)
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
        /// Pinned explicitly on `NSTextContainer` so placeholder and blockquote alignment never drift.
        static let lineFragmentPadding: CGFloat = 5
        /// Vertical shift aligning the SwiftUI placeholder with TextKit's `minimumLineHeight` baseline.
        static let placeholderBaselineShift: CGFloat = 3
        static let bodyFontSize: CGFloat = 13.5
        static let heading1FontSize: CGFloat = 19
        static let heading2FontSize: CGFloat = 16.5
        static let heading3FontSize: CGFloat = 14.5
        static let heading1LineHeight: CGFloat = 25
        static let heading2LineHeight: CGFloat = 22
        static let heading3LineHeight: CGFloat = 20
        static let headingLineSpacing: CGFloat = 3
        static let codeFontSize: CGFloat = 12.5
        static let codeLanguageTagFontSize: CGFloat = 10
        /// Fixed-pitch font size for hidden `- [ ] ` / `- [x] ` marker slots so checked and unchecked
        /// checkboxes keep zero horizontal toggle jitter and a tight optical gap to body text.
        static let taskMarkerFontSize: CGFloat = 5.8
        /// Fixed-pitch font applied to list leading spaces so nested items step cleanly by ~13.8 pt
        /// per 2-space level and wrapped lines match line 1 with zero drift.
        static let indentSpaceFontSize: CGFloat = 11.5
        /// Sub-millipoint font size used to visually collapse inactive Markdown delimiters so even
        /// 100-character link URLs add < 0.1 pt horizontal phantom space without mutating text.
        static let hiddenSyntaxFontSize: CGFloat = 0.001
        /// Maximum line height applied to collapsed inactive code fence lines so no ghost rows remain.
        static let collapsedFenceMaxLineHeight: CGFloat = 0.5
        static let lineSpacing: CGFloat = 4
        static let paragraphSpacing: CGFloat = 4
        static let minimumLineHeight: CGFloat = 19
        static let codeMinimumLineHeight: CGFloat = 18
        static let codeLineSpacing: CGFloat = 3
        static let codeParagraphSpacing: CGFloat = 1
        static let codeBlockFirstLineSpacingBefore: CGFloat = 6
        /// Bottom paragraph spacing on the final visible line of a fenced code block, covering both
        /// `codeBlockInnerVerticalPadding` and outer clearance before the following block.
        static let codeBlockLastLineSpacingAfter: CGFloat = 13
        static let heading1SpacingBefore: CGFloat = 10
        static let heading2SpacingBefore: CGFloat = 8
        static let heading3SpacingBefore: CGFloat = 5
        /// Caps visual hanging-indent caching and wrapping so deeply indented pasted text stays readable.
        static let maxHangingIndentSpaces = 16
        /// Caps cached ordered-list digit buckets (`1.` through 6-digit numbers) for bounded memory.
        static let maxOrderedDigitBucket = 6
        static let blockquoteIndent: CGFloat = 13
        static let blockquoteBarWidth: CGFloat = 3
        static let blockquoteBarLeadingOffset: CGFloat = 1.5
        static let blockquoteBarVerticalInset: CGFloat = 1.5
        static let codeBlockCornerRadius: CGFloat = 8
        static let codeBlockHorizontalInset: CGFloat = 4
        static let codeBlockInnerVerticalPadding: CGFloat = 8
        /// Inner leading and trailing text indent inside fenced code cards so glyphs never crowd borders.
        static let codeBlockTextIndent: CGFloat = 8
        static let codeLanguageBadgePaddingX: CGFloat = 6
        static let codeLanguageBadgePaddingY: CGFloat = 2
        static let codeLanguageBadgeInsetX: CGFloat = 8
        static let codeLanguageBadgeInsetY: CGFloat = 5
        /// Minimum horizontal clearance between first-line code glyphs and the top-right language badge.
        static let codeLanguageBadgeMinClearance: CGFloat = 10
        static let codeLanguageBadgeCornerRadius: CGFloat = 4
        static let inlineCodePillPaddingX: CGFloat = 1.8
        static let inlineCodePillPaddingY: CGFloat = 1.5
        static let inlineCodePillCornerRadius: CGFloat = 4
        static let inlineCodePillBorderWidth: CGFloat = 0.5
        static let checkboxSide: CGFloat = 14.5
        static let checkboxCornerRadius: CGFloat = 4
        static let checkboxLineWidth: CGFloat = 1.35
        /// Expands clickable checkbox hit targets beyond `checkboxSide` for forgiving pointer clicks.
        static let checkboxHitPadding: CGFloat = 5
        static let checkboxOffsetX: CGFloat = 0.5
        /// Snaps overlay edges and checkboxes to half-point (`1 px` on `@2x` Retina) boundaries.
        static let retinaSnapScale: CGFloat = 2
        static let halfFactor: CGFloat = 0.5
        static let pairFactor: CGFloat = 2
        static let checkmarkStrokeWidth: CGFloat = 1.8
        /// Checkmark vertices in flipped (top-down Y) checkbox fractions dipping at `midYFraction`.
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
        static let placeholder = "Write a note, or type [] or - [ ] for a task…"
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
        static let undoCreateTask = "Create Task"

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
        static let header = "SweetMXScratchpadHeader"
        static let headerTitle = "SweetMXScratchpadHeaderTitle"
        static let headerBadge = "SweetMXScratchpadHeaderBadge"
        static let headerClose = "SweetMXScratchpadHeaderClose"
        static let banner = "SweetMXScratchpadBanner"
        static let bannerRetry = "SweetMXScratchpadBannerRetry"
        static let bannerStartFresh = "SweetMXScratchpadBannerStartFresh"
        static let editor = "SweetMXScratchpadEditor"
        static let placeholder = "SweetMXScratchpadPlaceholder"
        static let footer = "SweetMXScratchpadFooter"
        static let footerTaskHint = "SweetMXScratchpadFooterTaskHint"
        static let footerBoldHint = "SweetMXScratchpadFooterBoldHint"
        static let footerCloseHint = "SweetMXScratchpadFooterCloseHint"
        static let clearDone = "SweetMXScratchpadClearDone"
    }
}
