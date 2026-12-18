// Process-wide cached AppKit font, color, and paragraph style palette for Quick Scratchpad.
//
// Separating immutable appearance-aware attribute bundles and measured list-prefix metrics from
// `ScratchpadStyler` keeps live Markdown styling free of per-keystroke allocations while serving
// both light and dark appearances through dynamic `NSColor` instances with zero hanging-indent drift.

import AppKit

/// Shared AppKit typography, color, and paragraph attribute bundles used by `ScratchpadStyler`.
final class ScratchpadStylePalette {
    /// List families whose exact measured hanging indents are cached by clamped visual indent width.
    enum ListKind: Hashable {
        /// Task checkbox line sharing the hidden `- [ ] ` prefix advance width.
        case task
        /// Unordered bullet (`-`, `*`, `+`) with distinct glyph widths.
        case bullet(MarkdownSyntax.BulletMarker)
        /// Numbered list bucketed by digit count (`1` through `maxOrderedDigitBucket`).
        case ordered(digitCount: Int)
    }

    /// Positional variants of fenced code paragraphs providing symmetric card padding and outer
    /// clearance directly on the code block's first and last visible lines.
    enum CodeBodyRole: Hashable {
        /// Interior line carrying only compact inter-line spacing.
        case middle
        /// Top visible line carrying `codeBlockFirstLineSpacingBefore` card clearance.
        case first
        /// Bottom visible line carrying `codeBlockLastLineSpacingAfter` padding and gap.
        case last
        /// Sole visible line combining both top and bottom card spacing on one paragraph.
        case single
    }

    private struct HeadingStyle {
        let boldAttributes: [NSAttributedString.Key: Any]
        let italicAttributes: [NSAttributedString.Key: Any]
        let attributes: [NSAttributedString.Key: Any]
    }

    private struct HangingIndentKey: Hashable {
        let kind: ListKind
        let indentWidth: Int
    }

    private struct ResolvedColors {
        let editorAccent: NSColor
        let syntaxMuted: NSColor
        let completed: NSColor
        let link: NSColor
        let bold: NSColor
        let italic: NSColor
        let heading: NSColor
        let inlineCode: NSColor
        let inlineCodeBackground: NSColor
        let inlineCodeBorder: NSColor
        let codeBlock: NSColor
        let codeBlockBackground: NSColor
        let codeBlockBorder: NSColor
        let codeLanguageBadgeFill: NSColor
        let codeFence: NSColor
        let blockquote: NSColor
        let blockquoteBar: NSColor
        let checkboxStroke: NSColor
        let checkboxCheckmark: NSColor

        init() {
            let p = ScratchpadTokens.Palette.self
            let c = DesignTokens.Palette.dynamicNSColor
            editorAccent = c(p.editorAccent)
            syntaxMuted = c(p.syntax)
            completed = c(p.completed)
            link = c(p.link)
            bold = c(p.bold)
            italic = c(p.italic)
            heading = c(p.heading)
            inlineCode = c(p.inlineCode)
            inlineCodeBackground = c(p.inlineCodeBackground)
            inlineCodeBorder = c(p.inlineCodeBorder)
            codeBlock = c(p.codeBlock)
            codeBlockBackground = c(p.codeBlockBackground)
            codeBlockBorder = c(p.codeBlockBorder)
            codeLanguageBadgeFill = c(p.codeLanguageBadgeFill)
            codeFence = c(p.codeFence)
            blockquote = c(p.blockquote)
            blockquoteBar = c(p.blockquoteBar)
            checkboxStroke = c(p.checkboxStroke)
            checkboxCheckmark = c(p.checkboxCheckmark)
        }
    }

    private struct ListPrefixMetrics {
        let indentSpaceAdvance: CGFloat
        let taskMarkerAdvance: CGFloat
        let dashBulletAdvance: CGFloat
        let asteriskBulletAdvance: CGFloat
        let plusBulletAdvance: CGFloat
        let orderedDigitAdvance: CGFloat
        let orderedDotSpaceAdvance: CGFloat

        init(bodyFont: NSFont, indentSpaceFont: NSFont, taskMarkerFont: NSFont, orderedMarkerFont: NSFont) {
            let bodySpace = ScratchpadStylePalette.measureWidth(" ", font: bodyFont)
            indentSpaceAdvance = ScratchpadStylePalette.measureWidth(" ", font: indentSpaceFont)
            // Matches `styleTaskMarker`: `- [ ]` in `taskMarkerFont` plus trailing space in `bodyFont`.
            taskMarkerAdvance = ScratchpadStylePalette.measureWidth("- [ ]", font: taskMarkerFont) + bodySpace
            dashBulletAdvance = ScratchpadStylePalette.measureWidth("- ", font: bodyFont)
            asteriskBulletAdvance = ScratchpadStylePalette.measureWidth("* ", font: bodyFont)
            plusBulletAdvance = ScratchpadStylePalette.measureWidth("+ ", font: bodyFont)
            orderedDigitAdvance = ScratchpadStylePalette.measureWidth("0", font: orderedMarkerFont)
            orderedDotSpaceAdvance = ScratchpadStylePalette.measureWidth(". ", font: orderedMarkerFont)
        }
    }

    static let shared = ScratchpadStylePalette()

    let bodyFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
    let codeFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeFontSize, weight: .medium)
    let indentSpaceFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.indentSpaceFontSize, weight: .regular)

    let editorAccent: NSColor
    let syntaxMutedColor: NSColor
    let completedColor: NSColor
    let linkColor: NSColor
    let inlineCodeBackground: NSColor
    let inlineCodeBorder: NSColor
    let codeBlockBackground: NSColor
    let codeBlockBorder: NSColor
    let codeLanguageBadgeFill: NSColor
    let blockquoteBar: NSColor
    let checkboxStroke: NSColor
    let checkboxCheckmark: NSColor

    let bodyParagraph: NSParagraphStyle
    let blockquoteParagraph: NSParagraphStyle
    let collapsedFenceParagraph: NSParagraphStyle

    let bodyAttributes: [NSAttributedString.Key: Any]
    let completedTaskAttributes: [NSAttributedString.Key: Any]
    let hiddenTaskMarkerAttributes: [NSAttributedString.Key: Any]
    let collapsedSyntaxAttributes: [NSAttributedString.Key: Any]
    let inlineCodeAttributes: [NSAttributedString.Key: Any]
    let codeFenceAttributes: [NSAttributedString.Key: Any]
    let codeBlockAttributes: [NSAttributedString.Key: Any]
    let codeLanguageTagAttributes: [NSAttributedString.Key: Any]
    let blockquoteAttributes: [NSAttributedString.Key: Any]
    let orderedMarkerAttributes: [NSAttributedString.Key: Any]

    private let boldAttributes: [NSAttributedString.Key: Any]
    private let italicAttributes: [NSAttributedString.Key: Any]
    private let dimmedBoldAttributes: [NSAttributedString.Key: Any]
    private let dimmedItalicAttributes: [NSAttributedString.Key: Any]
    private let headings: [HeadingStyle]
    private let codeMiddleParagraph: NSParagraphStyle
    private let codeFirstParagraph: NSParagraphStyle
    private let codeLastParagraph: NSParagraphStyle
    private let codeSingleParagraph: NSParagraphStyle
    private let listMetrics: ListPrefixMetrics
    private var hangingIndentCache: [HangingIndentKey: NSParagraphStyle] = [:]

    private init() {
        let colors = ResolvedColors()
        let orderedMarkerFont = NSFont.monospacedDigitSystemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
        let codeLanguageTagFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeLanguageTagFontSize, weight: .medium)
        let taskMarkerFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.taskMarkerFontSize, weight: .regular)
        let hiddenSyntaxFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.hiddenSyntaxFontSize, weight: .regular)

        editorAccent = colors.editorAccent
        syntaxMutedColor = colors.syntaxMuted
        completedColor = colors.completed
        linkColor = colors.link
        inlineCodeBackground = colors.inlineCodeBackground
        inlineCodeBorder = colors.inlineCodeBorder
        codeBlockBackground = colors.codeBlockBackground
        codeBlockBorder = colors.codeBlockBorder
        codeLanguageBadgeFill = colors.codeLanguageBadgeFill
        blockquoteBar = colors.blockquoteBar
        checkboxStroke = colors.checkboxStroke
        checkboxCheckmark = colors.checkboxCheckmark

        let fontManager = NSFontManager.shared
        let bodyBold = fontManager.convert(bodyFont, toHaveTrait: .boldFontMask)
        let bodyItalic = fontManager.convert(bodyFont, toHaveTrait: .italicFontMask)
        boldAttributes = [.font: bodyBold, .foregroundColor: colors.bold]
        italicAttributes = [.font: bodyItalic, .foregroundColor: colors.italic]
        dimmedBoldAttributes = [.font: bodyBold]
        dimmedItalicAttributes = [.font: bodyItalic]

        listMetrics = ListPrefixMetrics(
            bodyFont: bodyFont,
            indentSpaceFont: indentSpaceFont,
            taskMarkerFont: taskMarkerFont,
            orderedMarkerFont: orderedMarkerFont
        )

        bodyParagraph = Self.makeBodyParagraph()
        blockquoteParagraph = Self.makeBodyParagraph(
            headIndent: ScratchpadTokens.Editor.blockquoteIndent,
            firstLineHeadIndent: ScratchpadTokens.Editor.blockquoteIndent
        )
        let firstBefore = ScratchpadTokens.Editor.codeBlockFirstLineSpacingBefore
        let midAfter = ScratchpadTokens.Editor.codeParagraphSpacing
        let lastAfter = ScratchpadTokens.Editor.codeBlockLastLineSpacingAfter
        codeMiddleParagraph = Self.makeCodeParagraph(spacingBefore: 0, spacingAfter: midAfter)
        codeFirstParagraph = Self.makeCodeParagraph(spacingBefore: firstBefore, spacingAfter: midAfter)
        codeLastParagraph = Self.makeCodeParagraph(spacingBefore: 0, spacingAfter: lastAfter)
        codeSingleParagraph = Self.makeCodeParagraph(spacingBefore: firstBefore, spacingAfter: lastAfter)
        collapsedFenceParagraph = Self.makeCollapsedFenceParagraph()

        bodyAttributes = [.font: bodyFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: bodyParagraph]
        completedTaskAttributes = [
            .foregroundColor: completedColor,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            .strikethroughColor: completedColor,
        ]
        hiddenTaskMarkerAttributes = [.font: taskMarkerFont, .foregroundColor: NSColor.clear]
        collapsedSyntaxAttributes = [.font: hiddenSyntaxFont, .foregroundColor: NSColor.clear]
        // Rounded padded inline code pills are drawn in `drawBackground` so raw rectangular highlights never clip glyphs.
        inlineCodeAttributes = [.font: codeFont, .foregroundColor: colors.inlineCode]
        codeFenceAttributes = [.font: codeFont, .foregroundColor: colors.codeFence, .paragraphStyle: codeMiddleParagraph]
        codeBlockAttributes = [.font: codeFont, .foregroundColor: colors.codeBlock, .paragraphStyle: codeMiddleParagraph]
        codeLanguageTagAttributes = [.font: codeLanguageTagFont, .foregroundColor: colors.codeFence]
        blockquoteAttributes = [.font: bodyFont, .foregroundColor: colors.blockquote, .paragraphStyle: blockquoteParagraph]
        orderedMarkerAttributes = [.font: orderedMarkerFont, .foregroundColor: syntaxMutedColor]
        headings = Self.makeHeadings(fontManager: fontManager, color: colors.heading)
    }

    private static func measureWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    private static func makeCollapsedFenceParagraph() -> NSParagraphStyle {
        let collapsed = NSMutableParagraphStyle()
        collapsed.minimumLineHeight = 0
        collapsed.maximumLineHeight = ScratchpadTokens.Editor.collapsedFenceMaxLineHeight
        collapsed.lineSpacing = 0
        collapsed.paragraphSpacing = 0
        collapsed.paragraphSpacingBefore = 0
        return collapsed
    }

    private static func makeBodyParagraph(
        headIndent: CGFloat = 0,
        firstLineHeadIndent: CGFloat = 0,
        tabInterval: CGFloat? = nil
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        style.headIndent = headIndent
        style.firstLineHeadIndent = firstLineHeadIndent
        if let tabInterval {
            // Clear AppKit's 12 default 28pt tab stops so `defaultTabInterval` governs column 0 onward.
            style.tabStops = []
            style.defaultTabInterval = tabInterval
        }
        return style
    }

    private static func makeCodeParagraph(spacingBefore: CGFloat, spacingAfter: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = ScratchpadTokens.Editor.codeMinimumLineHeight
        style.lineSpacing = ScratchpadTokens.Editor.codeLineSpacing
        style.paragraphSpacing = spacingAfter
        style.paragraphSpacingBefore = spacingBefore
        style.firstLineHeadIndent = ScratchpadTokens.Editor.codeBlockTextIndent
        style.headIndent = ScratchpadTokens.Editor.codeBlockTextIndent
        // Negative `tailIndent` measures inward from the trailing container edge in AppKit.
        style.tailIndent = -ScratchpadTokens.Editor.codeBlockTextIndent
        return style
    }

    private static func makeHeadings(fontManager: NSFontManager, color: NSColor) -> [HeadingStyle] {
        let headingSpecs: [(size: CGFloat, lineHeight: CGFloat, spacingBefore: CGFloat)] = [
            (ScratchpadTokens.Editor.heading1FontSize, ScratchpadTokens.Editor.heading1LineHeight, ScratchpadTokens.Editor.heading1SpacingBefore),
            (ScratchpadTokens.Editor.heading2FontSize, ScratchpadTokens.Editor.heading2LineHeight, ScratchpadTokens.Editor.heading2SpacingBefore),
            (ScratchpadTokens.Editor.heading3FontSize, ScratchpadTokens.Editor.heading3LineHeight, ScratchpadTokens.Editor.heading3SpacingBefore),
        ]
        return headingSpecs.map { spec in
            let font = NSFont.systemFont(ofSize: spec.size, weight: .semibold)
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = spec.lineHeight
            paragraph.lineSpacing = ScratchpadTokens.Editor.headingLineSpacing
            paragraph.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
            paragraph.paragraphSpacingBefore = spec.spacingBefore
            return HeadingStyle(
                boldAttributes: [.font: fontManager.convert(font, toHaveTrait: .boldFontMask)],
                italicAttributes: [.font: fontManager.convert(font, toHaveTrait: .italicFontMask)],
                attributes: [
                    .font: font,
                    .foregroundColor: color,
                    .paragraphStyle: paragraph,
                ]
            )
        }
    }

    /// Returns base paragraph and font attributes for a heading level clamped to `1...headings.count`.
    func headingAttributes(level: Int) -> [NSAttributedString.Key: Any] {
        headings[headingIndex(for: level)].attributes
    }

    /// Returns the paragraph style providing top/bottom card clearance for `role`.
    func codeBodyParagraph(for role: CodeBodyRole) -> NSParagraphStyle {
        switch role {
        case .middle: codeMiddleParagraph
        case .first: codeFirstParagraph
        case .last: codeLastParagraph
        case .single: codeSingleParagraph
        }
    }

    /// Returns cached emphasis attributes for bold/italic spans while preserving heading ink
    /// and completed-task dimming derived directly from `kind`.
    func emphasisAttributes(bold: Bool, for kind: MarkdownSyntax.LineKind) -> [NSAttributedString.Key: Any] {
        switch kind {
        case let .heading(level, _):
            let heading = headings[headingIndex(for: level)]
            return bold ? heading.boldAttributes : heading.italicAttributes
        case let .task(task) where task.checked:
            return bold ? dimmedBoldAttributes : dimmedItalicAttributes
        case .paragraph, .task, .bullet, .ordered, .blockquote, .codeFence, .codeBlockLine:
            return bold ? boldAttributes : italicAttributes
        }
    }

    /// Returns a cached paragraph style whose `headIndent` matches the exact measured pixel width
    /// of leading visual indentation plus the line's list marker.
    func hangingIndent(kind: ListKind, indentWidth: Int) -> NSParagraphStyle {
        let clampedIndent = min(max(0, indentWidth), ScratchpadTokens.Editor.maxHangingIndentSpaces)
        let normalizedKind: ListKind = switch kind {
        case let .ordered(digits):
            .ordered(digitCount: min(max(1, digits), ScratchpadTokens.Editor.maxOrderedDigitBucket))
        case .task, .bullet:
            kind
        }
        let key = HangingIndentKey(kind: normalizedKind, indentWidth: clampedIndent)
        if let cached = hangingIndentCache[key] {
            return cached
        }
        let tabInterval = listMetrics.indentSpaceAdvance * CGFloat(MarkdownSyntax.Token.tabIndentWidth)
        let headIndent = CGFloat(clampedIndent) * listMetrics.indentSpaceAdvance + markerWidth(for: normalizedKind)
        let style = Self.makeBodyParagraph(headIndent: headIndent, tabInterval: tabInterval)
        hangingIndentCache[key] = style
        return style
    }

    private func markerWidth(for kind: ListKind) -> CGFloat {
        switch kind {
        case .task:
            listMetrics.taskMarkerAdvance
        case let .bullet(marker):
            switch marker {
            case .dash: listMetrics.dashBulletAdvance
            case .asterisk: listMetrics.asteriskBulletAdvance
            case .plus: listMetrics.plusBulletAdvance
            }
        case let .ordered(digitCount):
            CGFloat(digitCount) * listMetrics.orderedDigitAdvance + listMetrics.orderedDotSpaceAdvance
        }
    }

    private func headingIndex(for level: Int) -> Int {
        min(max(0, level - 1), headings.count - 1)
    }
}
