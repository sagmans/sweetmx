// Process-wide cached AppKit font, color, and paragraph style palette for Quick Scratchpad.
//
// Separating immutable appearance-aware attribute bundles and measured list-prefix metrics from
// `ScratchpadStyler` keeps live Markdown styling free of per-keystroke allocations while serving
// both light and dark appearances through dynamic `NSColor` instances with zero hanging-indent drift.

import AppKit

/// Shared AppKit typography, color, and paragraph attribute bundles used by `ScratchpadStyler`.
final class ScratchpadStylePalette {
    /// List families whose exact measured hanging indents are cached by clamped leading-space depth.
    enum ListKind: Hashable {
        case task
        case bullet(UInt16)
        case ordered(digitCount: Int)
    }

    /// Positional variants of fenced code body paragraphs providing symmetric card padding and
    /// outer separation without inflating collapsed fence delimiter lines.
    enum CodeBodyRole: Hashable {
        case middle
        case first
        case last
        case single
        case firstAfterCode
        case singleAfterCode
    }

    private struct HeadingStyle {
        let boldAttributes: [NSAttributedString.Key: Any]
        let italicAttributes: [NSAttributedString.Key: Any]
        let paragraph: NSParagraphStyle
        let afterCodeParagraph: NSParagraphStyle
        let attributes: [NSAttributedString.Key: Any]
    }

    private struct HangingIndentKey: Hashable {
        let kind: ListKind
        let indentLength: Int
        let afterCodeBlock: Bool
    }

    static let shared = ScratchpadStylePalette()

    let bodyFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
    let orderedMarkerFont = NSFont.monospacedDigitSystemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
    let codeFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeFontSize, weight: .medium)
    let codeLanguageTagFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeLanguageTagFontSize, weight: .medium)
    let taskMarkerFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.taskMarkerFontSize, weight: .regular)
    let indentSpaceFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.indentSpaceFontSize, weight: .regular)
    let hiddenSyntaxFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.hiddenSyntaxFontSize, weight: .regular)

    let editorAccent: NSColor
    let syntaxMutedColor: NSColor
    let completedColor: NSColor
    let linkColor: NSColor
    let inlineCodeBackground: NSColor
    let inlineCodeBorder: NSColor
    let codeBlockBackground: NSColor
    let codeBlockBorder: NSColor
    let codeLanguageBadgeFill: NSColor
    let codeFenceColor: NSColor
    let blockquoteBar: NSColor
    let checkboxStroke: NSColor
    let checkboxCheckmark: NSColor

    let bodyParagraph: NSParagraphStyle
    let bodyAfterCodeParagraph: NSParagraphStyle
    let blockquoteParagraph: NSParagraphStyle
    let blockquoteAfterCodeParagraph: NSParagraphStyle
    let codeParagraph: NSParagraphStyle
    let collapsedFenceParagraph: NSParagraphStyle
    let activeOpeningFenceParagraph: NSParagraphStyle
    let activeOpeningFenceAfterCodeParagraph: NSParagraphStyle
    let activeClosingFenceParagraph: NSParagraphStyle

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
            taskMarkerAdvance = ScratchpadStylePalette.measureWidth("- [ ]", font: taskMarkerFont) + bodySpace
            dashBulletAdvance = ScratchpadStylePalette.measureWidth("- ", font: bodyFont)
            asteriskBulletAdvance = ScratchpadStylePalette.measureWidth("* ", font: bodyFont)
            plusBulletAdvance = ScratchpadStylePalette.measureWidth("+ ", font: bodyFont)
            orderedDigitAdvance = ScratchpadStylePalette.measureWidth("0", font: orderedMarkerFont)
            orderedDotSpaceAdvance = ScratchpadStylePalette.measureWidth(". ", font: orderedMarkerFont)
        }
    }

    private let boldAttributes: [NSAttributedString.Key: Any]
    private let italicAttributes: [NSAttributedString.Key: Any]
    private let dimmedBoldAttributes: [NSAttributedString.Key: Any]
    private let dimmedItalicAttributes: [NSAttributedString.Key: Any]
    private let headings: [HeadingStyle]
    private let codeBodyParagraphs: [CodeBodyRole: NSParagraphStyle]
    private let listMetrics: ListPrefixMetrics
    private var hangingIndentCache: [HangingIndentKey: NSParagraphStyle] = [:]

    private init() {
        let palette = ScratchpadTokens.Palette.self
        let color = DesignTokens.Palette.dynamicNSColor

        editorAccent = color(palette.editorAccent)
        syntaxMutedColor = color(palette.syntax)
        completedColor = color(palette.completed)
        linkColor = color(palette.link)
        inlineCodeBackground = color(palette.inlineCodeBackground)
        inlineCodeBorder = color(palette.inlineCodeBorder)
        codeBlockBackground = color(palette.codeBlockBackground)
        codeBlockBorder = color(palette.codeBlockBorder)
        codeLanguageBadgeFill = color(palette.codeLanguageBadgeFill)
        codeFenceColor = color(palette.codeFence)
        blockquoteBar = color(palette.blockquoteBar)
        checkboxStroke = color(palette.checkboxStroke)
        checkboxCheckmark = color(palette.checkboxCheckmark)

        let fontManager = NSFontManager.shared
        let bodyBoldFont = fontManager.convert(bodyFont, toHaveTrait: .boldFontMask)
        let bodyItalicFont = fontManager.convert(bodyFont, toHaveTrait: .italicFontMask)
        boldAttributes = [.font: bodyBoldFont, .foregroundColor: color(palette.bold)]
        italicAttributes = [.font: bodyItalicFont, .foregroundColor: color(palette.italic)]
        dimmedBoldAttributes = [.font: bodyBoldFont]
        dimmedItalicAttributes = [.font: bodyItalicFont]

        listMetrics = ListPrefixMetrics(
            bodyFont: bodyFont,
            indentSpaceFont: indentSpaceFont,
            taskMarkerFont: taskMarkerFont,
            orderedMarkerFont: orderedMarkerFont
        )

        bodyParagraph = Self.makeBodyParagraph(spacingBefore: 0)
        bodyAfterCodeParagraph = Self.makeBodyParagraph(spacingBefore: ScratchpadTokens.Editor.codeBlockTrailingBlockSpacingBefore)
        blockquoteParagraph = Self.makeBlockquoteParagraph(spacingBefore: 0)
        blockquoteAfterCodeParagraph = Self.makeBlockquoteParagraph(spacingBefore: ScratchpadTokens.Editor.codeBlockTrailingBlockSpacingBefore)

        let baseCode = Self.makeCodeParagraph(spacingBefore: 0, spacingAfter: ScratchpadTokens.Editor.codeParagraphSpacing)
        codeParagraph = baseCode
        codeBodyParagraphs = Self.makeCodeBodyParagraphs(base: baseCode)
        collapsedFenceParagraph = Self.makeCollapsedFenceParagraph()
        activeOpeningFenceParagraph = codeBodyParagraphs[.first] ?? baseCode
        activeOpeningFenceAfterCodeParagraph = codeBodyParagraphs[.firstAfterCode] ?? baseCode
        activeClosingFenceParagraph = codeBodyParagraphs[.last] ?? baseCode

        bodyAttributes = [
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: bodyParagraph,
        ]
        completedTaskAttributes = [
            .foregroundColor: completedColor,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            .strikethroughColor: completedColor,
        ]
        hiddenTaskMarkerAttributes = [
            .font: taskMarkerFont,
            .foregroundColor: NSColor.clear,
        ]
        collapsedSyntaxAttributes = [
            .font: hiddenSyntaxFont,
            .foregroundColor: NSColor.clear,
        ]
        // Rounded padded inline code pills are drawn in `drawBackground` so raw rectangular highlights never clip glyphs.
        inlineCodeAttributes = [
            .font: codeFont,
            .foregroundColor: color(palette.inlineCode),
        ]
        codeFenceAttributes = [
            .font: codeFont,
            .foregroundColor: codeFenceColor,
            .paragraphStyle: baseCode,
        ]
        codeBlockAttributes = [
            .font: codeFont,
            .foregroundColor: color(palette.codeBlock),
            .paragraphStyle: baseCode,
        ]
        codeLanguageTagAttributes = [
            .font: codeLanguageTagFont,
            .foregroundColor: codeFenceColor,
        ]
        blockquoteAttributes = [
            .font: bodyFont,
            .foregroundColor: color(palette.blockquote),
            .paragraphStyle: blockquoteParagraph,
        ]
        orderedMarkerAttributes = [
            .font: orderedMarkerFont,
            .foregroundColor: syntaxMutedColor,
        ]
        headings = Self.makeHeadings(fontManager: fontManager, color: color(palette.heading))
    }

    private static func measureWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    private static func makeCodeBodyParagraphs(base: NSParagraphStyle) -> [CodeBodyRole: NSParagraphStyle] {
        let firstBefore = ScratchpadTokens.Editor.codeBlockFirstLineSpacingBefore
        let adjacentBefore = ScratchpadTokens.Editor.codeBlockAdjacentSpacingBefore
        let midAfter = ScratchpadTokens.Editor.codeParagraphSpacing
        let lastAfter = ScratchpadTokens.Editor.codeBlockLastLineSpacingAfter
        return [
            .middle: base,
            .first: makeCodeParagraph(spacingBefore: firstBefore, spacingAfter: midAfter),
            .last: makeCodeParagraph(spacingBefore: 0, spacingAfter: lastAfter),
            .single: makeCodeParagraph(spacingBefore: firstBefore, spacingAfter: lastAfter),
            .firstAfterCode: makeCodeParagraph(spacingBefore: adjacentBefore, spacingAfter: midAfter),
            .singleAfterCode: makeCodeParagraph(spacingBefore: adjacentBefore, spacingAfter: lastAfter),
        ]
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

    private static func makeBodyParagraph(spacingBefore: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        style.paragraphSpacingBefore = spacingBefore
        return style
    }

    private static func makeBlockquoteParagraph(spacingBefore: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        style.paragraphSpacingBefore = spacingBefore
        style.firstLineHeadIndent = ScratchpadTokens.Editor.blockquoteIndent
        style.headIndent = ScratchpadTokens.Editor.blockquoteIndent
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
            let normal = makeHeadingParagraph(lineHeight: spec.lineHeight, spacingBefore: spec.spacingBefore)
            let afterCode = makeHeadingParagraph(
                lineHeight: spec.lineHeight,
                spacingBefore: max(spec.spacingBefore, ScratchpadTokens.Editor.codeBlockTrailingBlockSpacingBefore)
            )
            return HeadingStyle(
                boldAttributes: [.font: fontManager.convert(font, toHaveTrait: .boldFontMask)],
                italicAttributes: [.font: fontManager.convert(font, toHaveTrait: .italicFontMask)],
                paragraph: normal,
                afterCodeParagraph: afterCode,
                attributes: [
                    .font: font,
                    .foregroundColor: color,
                    .paragraphStyle: normal,
                ]
            )
        }
    }

    private static func makeHeadingParagraph(lineHeight: CGFloat, spacingBefore: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.lineSpacing = ScratchpadTokens.Editor.headingLineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.paragraphSpacingBefore = spacingBefore
        return style
    }

    func headingAttributes(level: Int) -> [NSAttributedString.Key: Any] {
        headings[headingIndex(for: level)].attributes
    }

    func headingParagraph(level: Int, afterCodeBlock: Bool = false) -> NSParagraphStyle {
        let heading = headings[headingIndex(for: level)]
        return afterCodeBlock ? heading.afterCodeParagraph : heading.paragraph
    }

    func codeBodyParagraph(for role: CodeBodyRole) -> NSParagraphStyle {
        codeBodyParagraphs[role] ?? codeParagraph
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
    /// of leading `indentSpaceFont` indentation plus the line's list marker.
    func hangingIndent(kind: ListKind, indentLength: Int, afterCodeBlock: Bool = false) -> NSParagraphStyle {
        let clampedIndent = min(max(0, indentLength), ScratchpadTokens.Editor.maxHangingIndentSpaces)
        let normalizedKind: ListKind = switch kind {
        case let .ordered(digits):
            .ordered(digitCount: min(max(1, digits), ScratchpadTokens.Editor.maxOrderedDigitBucket))
        case .task, .bullet:
            kind
        }
        let key = HangingIndentKey(kind: normalizedKind, indentLength: clampedIndent, afterCodeBlock: afterCodeBlock)
        if let cached = hangingIndentCache[key] {
            return cached
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        style.paragraphSpacingBefore = afterCodeBlock ? ScratchpadTokens.Editor.codeBlockTrailingBlockSpacingBefore : 0
        style.defaultTabInterval = listMetrics.indentSpaceAdvance * CGFloat(MarkdownSyntax.Token.tabIndentWidth)
        style.headIndent = CGFloat(clampedIndent) * listMetrics.indentSpaceAdvance + markerWidth(for: normalizedKind)
        hangingIndentCache[key] = style
        return style
    }

    private func markerWidth(for kind: ListKind) -> CGFloat {
        switch kind {
        case .task:
            listMetrics.taskMarkerAdvance
        case let .bullet(unit):
            switch unit {
            case MarkdownSyntax.CodeUnit.asterisk: listMetrics.asteriskBulletAdvance
            case MarkdownSyntax.CodeUnit.plus: listMetrics.plusBulletAdvance
            default: listMetrics.dashBulletAdvance
            }
        case let .ordered(digitCount):
            CGFloat(digitCount) * listMetrics.orderedDigitAdvance + listMetrics.orderedDotSpaceAdvance
        }
    }

    private func headingIndex(for level: Int) -> Int {
        min(max(0, level - 1), headings.count - 1)
    }
}
