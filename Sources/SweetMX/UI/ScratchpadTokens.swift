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

    /// Named sRGB and opacity constants tuned to SweetMX's violet-plum Liquid Glass identity.
    ///
    /// Scalar channel and opacity constants fold at compile time into `ScratchpadStylePalette.shared`
    /// so every dynamic AppKit `NSColor` is instantiated once without per-token lazy global thunks.
    enum Palette {
        static var accentTint: Color {
            DesignTokens.Palette.appTint
        }

        static var accentInk: Color {
            DesignTokens.Palette.appInk
        }

        /// Soft lavender placeholder tint keeping the empty-editor hint legible over Liquid Glass.
        static var placeholderInk: Color {
            Color(nsColor: ScratchpadStylePalette.shared.completedColor)
        }

        static let badgeFillOpacity: Double = 0.14
        static let bannerFillOpacity: Double = 0.14
        static let inlineCodeBackgroundLightOpacity: CGFloat = 0.18
        static let inlineCodeBackgroundDarkOpacity: CGFloat = 0.24
        static let codeBlockBackgroundLightOpacity: CGFloat = 0.82
        static let codeBlockBackgroundDarkOpacity: CGFloat = 0.84
        static let codeBlockBorderLightOpacity: CGFloat = 0.38
        static let codeBlockBorderDarkOpacity: CGFloat = 0.36
        static let blockquoteBarOpacity: CGFloat = 0.82
        static let checkboxStrokeAlpha: CGFloat = 0.80

        /// Checked checkbox fill and text insertion caret.
        static let editorAccentLightRGB: (CGFloat, CGFloat, CGFloat) = (0.34, 0.20, 0.60)
        static let editorAccentDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.78, 0.70, 0.99)
        /// Royal-violet (light) and luminous-lavender (dark) heading ink.
        static let headingLightRGB: (CGFloat, CGFloat, CGFloat) = (0.27, 0.14, 0.55)
        static let headingDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.85, 0.75, 1.00)
        /// High-contrast plum-tinted ink giving bold emphasis warmth beyond font weight.
        static let boldLightRGB: (CGFloat, CGFloat, CGFloat) = (0.20, 0.10, 0.36)
        static let boldDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.95, 0.90, 1.00)
        /// Orchid-plum (light) and rose-lilac (dark) italic ink harmonizing with `clipInk`.
        static let italicLightRGB: (CGFloat, CGFloat, CGFloat) = (0.46, 0.14, 0.42)
        static let italicDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.98, 0.72, 0.88)
        /// Vivid iris-indigo (light) and periwinkle-lavender (dark) clickable link ink.
        static let linkLightRGB: (CGFloat, CGFloat, CGFloat) = (0.20, 0.19, 0.74)
        static let linkDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.68, 0.72, 1.00)
        /// Plum-magenta (light) and bright orchid (dark) monospace inline-code ink.
        static let inlineCodeLightRGB: (CGFloat, CGFloat, CGFloat) = (0.40, 0.12, 0.46)
        static let inlineCodeDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.95, 0.74, 1.00)
        /// Tinted lavender pill backing inline code spans over Liquid Glass.
        static let inlineCodeFillLightRGB: (CGFloat, CGFloat, CGFloat) = (0.44, 0.28, 0.70)
        static let inlineCodeFillDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.62, 0.50, 0.92)
        /// Frosted lavender (light) and deep eggplant-slate (dark) fenced code card fill.
        static let codeBlockFillLightRGB: (CGFloat, CGFloat, CGFloat) = (0.96, 0.94, 0.99)
        static let codeBlockFillDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.09, 0.07, 0.15)
        /// Crisp violet outline framing fenced code cards over Liquid Glass.
        static let codeBlockBorderLightRGB: (CGFloat, CGFloat, CGFloat) = (0.42, 0.30, 0.66)
        static let codeBlockBorderDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.68, 0.58, 0.92)
        /// Ultra-high-contrast royal-plum (light) and lilac-white (dark) fenced code ink.
        static let codeBlockInkLightRGB: (CGFloat, CGFloat, CGFloat) = (0.16, 0.09, 0.30)
        static let codeBlockInkDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.94, 0.91, 1.00)
        /// Readable slate-violet (light) and soft lavender (dark) fence delimiter and tag ink.
        static let codeFenceLightRGB: (CGFloat, CGFloat, CGFloat) = (0.36, 0.23, 0.58)
        static let codeFenceDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.77, 0.69, 0.97)
        /// Amethyst-tinted ink replacing washed-out gray on blockquote lines.
        static let blockquoteInkLightRGB: (CGFloat, CGFloat, CGFloat) = (0.30, 0.19, 0.46)
        static let blockquoteInkDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.85, 0.79, 0.97)
        /// High-visibility violet vertical accent bar beside blockquotes.
        static let blockquoteBarLightRGB: (CGFloat, CGFloat, CGFloat) = (0.42, 0.28, 0.70)
        static let blockquoteBarDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.76, 0.66, 0.98)
        /// Dusty-violet (light) and dusty-lavender (dark) ink for completed tasks and strikethrough.
        static let completedLightRGB: (CGFloat, CGFloat, CGFloat) = (0.38, 0.30, 0.52)
        static let completedDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.71, 0.65, 0.84)
        /// Readable purple-violet ink for list markers, active delimiters, and unchecked checkbox borders.
        static let syntaxLightRGB: (CGFloat, CGFloat, CGFloat) = (0.36, 0.25, 0.56)
        static let syntaxDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.76, 0.68, 0.96)
        /// Crisp checkmark glyph contrasting strongly against `editorAccent`.
        static let checkmarkLightRGB: (CGFloat, CGFloat, CGFloat) = (1, 1, 1)
        static let checkmarkDarkRGB: (CGFloat, CGFloat, CGFloat) = (0.10, 0.08, 0.15)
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
        static let codeBlockHorizontalInset: CGFloat = 4
        static let codeBlockVerticalInset: CGFloat = 4
        /// Inner leading and trailing text indent inside fenced code cards so glyphs never crowd the border.
        static let codeBlockTextIndent: CGFloat = 6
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
        static let editor = "SweetMXScratchpadEditor"
        static let clearDone = "SweetMXScratchpadClearDone"
    }
}
