// Process-wide cached AppKit font, color, and paragraph style palette for Quick Scratchpad.
//
// Separating immutable appearance-aware attribute bundles from `ScratchpadStyler` keeps live
// Markdown styling free of per-keystroke font and paragraph allocations while serving both light
// and dark appearances through dynamic `NSColor` instances.

import AppKit

/// Shared AppKit typography, color, and paragraph attribute bundles used by `ScratchpadStyler`.
final class ScratchpadStylePalette {
    /// List families whose hanging indents are cached by clamped leading-space depth.
    enum ListKind: Hashable {
        case task
        case bullet
        case ordered

        var baseIndent: CGFloat {
            switch self {
            case .task: ScratchpadTokens.Editor.taskHangingIndent
            case .bullet: ScratchpadTokens.Editor.bulletHangingIndent
            case .ordered: ScratchpadTokens.Editor.orderedHangingIndent
            }
        }
    }

    private struct HeadingStyle {
        let boldFont: NSFont
        let italicFont: NSFont
        let paragraph: NSParagraphStyle
        let attributes: [NSAttributedString.Key: Any]
    }

    private struct HangingIndentKey: Hashable {
        let kind: ListKind
        let indentLength: Int
    }

    static let shared = ScratchpadStylePalette()

    let bodyFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
    let codeFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeFontSize, weight: .medium)
    let taskMarkerFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.taskMarkerFontSize, weight: .regular)
    let hiddenSyntaxFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.hiddenSyntaxFontSize, weight: .regular)

    let editorAccent: NSColor
    let syntaxMutedColor: NSColor
    let completedColor: NSColor
    let linkColor: NSColor
    let codeBlockBackground: NSColor
    let codeBlockBorder: NSColor
    let blockquoteBar: NSColor
    let checkboxStroke: NSColor
    let checkboxCheckmark: NSColor

    let bodyParagraph: NSParagraphStyle
    let blockquoteParagraph: NSParagraphStyle
    let codeParagraph: NSParagraphStyle

    let bodyAttributes: [NSAttributedString.Key: Any]
    let completedTaskAttributes: [NSAttributedString.Key: Any]
    let hiddenTaskMarkerAttributes: [NSAttributedString.Key: Any]
    let collapsedSyntaxAttributes: [NSAttributedString.Key: Any]
    let inlineCodeAttributes: [NSAttributedString.Key: Any]
    let codeFenceAttributes: [NSAttributedString.Key: Any]
    let codeBlockAttributes: [NSAttributedString.Key: Any]
    let blockquoteAttributes: [NSAttributedString.Key: Any]

    private let bodyBoldFont: NSFont
    private let bodyItalicFont: NSFont
    private let boldColor: NSColor
    private let italicColor: NSColor
    private let headings: [HeadingStyle]
    private var hangingIndentCache: [HangingIndentKey: NSParagraphStyle] = [:]

    private init() {
        let palette = ScratchpadTokens.Palette.self
        let color = DesignTokens.Palette.dynamicNSColor

        editorAccent = color(palette.editorAccent)
        syntaxMutedColor = color(palette.syntax)
        completedColor = color(palette.completed)
        linkColor = color(palette.link)
        boldColor = color(palette.bold)
        italicColor = color(palette.italic)
        codeBlockBackground = color(palette.codeBlockBackground)
        codeBlockBorder = color(palette.codeBlockBorder)
        blockquoteBar = color(palette.blockquoteBar)
        checkboxStroke = color(palette.checkboxStroke)
        checkboxCheckmark = color(palette.checkboxCheckmark)

        let fontManager = NSFontManager.shared
        bodyBoldFont = fontManager.convert(bodyFont, toHaveTrait: .boldFontMask)
        bodyItalicFont = fontManager.convert(bodyFont, toHaveTrait: .italicFontMask)

        let body = NSMutableParagraphStyle()
        body.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        body.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        body.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        bodyParagraph = body

        let quote = NSMutableParagraphStyle()
        quote.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        quote.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        quote.firstLineHeadIndent = ScratchpadTokens.Editor.blockquoteIndent
        quote.headIndent = ScratchpadTokens.Editor.blockquoteIndent
        blockquoteParagraph = quote

        let code = NSMutableParagraphStyle()
        code.lineSpacing = ScratchpadTokens.Editor.lineSpacing * ScratchpadTokens.Editor.codeLineSpacingScale
        code.paragraphSpacing = ScratchpadTokens.Editor.codeParagraphSpacing
        code.firstLineHeadIndent = ScratchpadTokens.Editor.codeBlockTextIndent
        code.headIndent = ScratchpadTokens.Editor.codeBlockTextIndent
        code.tailIndent = -ScratchpadTokens.Editor.codeBlockTextIndent
        codeParagraph = code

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
        inlineCodeAttributes = [
            .font: codeFont,
            .foregroundColor: color(palette.inlineCode),
            .backgroundColor: color(palette.inlineCodeBackground),
        ]
        codeFenceAttributes = [
            .font: codeFont,
            .foregroundColor: color(palette.codeFence),
            .paragraphStyle: codeParagraph,
        ]
        codeBlockAttributes = [
            .font: codeFont,
            .foregroundColor: color(palette.codeBlock),
            .paragraphStyle: codeParagraph,
        ]
        blockquoteAttributes = [
            .font: bodyFont,
            .foregroundColor: color(palette.blockquote),
            .paragraphStyle: blockquoteParagraph,
        ]
        headings = Self.makeHeadings(fontManager: fontManager, color: color(palette.heading))
    }

    private static func makeHeadings(fontManager: NSFontManager, color: NSColor) -> [HeadingStyle] {
        let headingSpecs: [(size: CGFloat, spacingBefore: CGFloat)] = [
            (ScratchpadTokens.Editor.heading1FontSize, ScratchpadTokens.Editor.heading1SpacingBefore),
            (ScratchpadTokens.Editor.heading2FontSize, ScratchpadTokens.Editor.heading2SpacingBefore),
            (ScratchpadTokens.Editor.heading3FontSize, ScratchpadTokens.Editor.heading3SpacingBefore),
        ]
        var builtHeadings: [HeadingStyle] = []
        builtHeadings.reserveCapacity(headingSpecs.count)
        for spec in headingSpecs {
            let font = NSFont.systemFont(ofSize: spec.size, weight: .semibold)
            let style = NSMutableParagraphStyle()
            style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
            style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
            style.paragraphSpacingBefore = spec.spacingBefore
            builtHeadings.append(HeadingStyle(
                boldFont: fontManager.convert(font, toHaveTrait: .boldFontMask),
                italicFont: fontManager.convert(font, toHaveTrait: .italicFontMask),
                paragraph: style,
                attributes: [
                    .font: font,
                    .foregroundColor: color,
                    .paragraphStyle: style,
                ]
            ))
        }
        return builtHeadings
    }

    func headingAttributes(level: Int) -> [NSAttributedString.Key: Any] {
        headings[headingIndex(for: level)].attributes
    }

    func headingParagraph(level: Int) -> NSParagraphStyle {
        headings[headingIndex(for: level)].paragraph
    }

    /// Resolves the font and optional foreground tint for bold/italic spans while preserving heading
    /// hierarchy and completed-task dimming.
    func emphasisStyle(
        bold: Bool,
        for kind: MarkdownSyntax.LineKind,
        isCompletedTask: Bool
    ) -> (font: NSFont, color: NSColor?) {
        if case let .heading(level, _) = kind {
            let heading = headings[headingIndex(for: level)]
            return (bold ? heading.boldFont : heading.italicFont, nil)
        }
        let font = bold ? bodyBoldFont : bodyItalicFont
        return (font, isCompletedTask ? nil : (bold ? boldColor : italicColor))
    }

    /// Returns a cached paragraph style for a list line, clamping visual indentation to prevent
    /// unbounded cache growth and narrow columns on deeply indented pastes.
    func hangingIndent(kind: ListKind, indentLength: Int) -> NSParagraphStyle {
        let clampedIndent = min(max(0, indentLength), ScratchpadTokens.Editor.maxHangingIndentSpaces)
        let key = HangingIndentKey(kind: kind, indentLength: clampedIndent)
        if let cached = hangingIndentCache[key] {
            return cached
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        style.headIndent = kind.baseIndent + CGFloat(clampedIndent) * ScratchpadTokens.Editor.indentPerSpace
        hangingIndentCache[key] = style
        return style
    }

    private func headingIndex(for level: Int) -> Int {
        min(max(0, level - 1), headings.count - 1)
    }
}
