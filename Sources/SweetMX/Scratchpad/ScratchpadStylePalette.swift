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
    let bodyBoldFont: NSFont
    let bodyItalicFont: NSFont
    let codeFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeFontSize, weight: .regular)
    let taskMarkerFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.taskMarkerFontSize, weight: .regular)
    let hiddenSyntaxFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.hiddenSyntaxFontSize, weight: .regular)
    let syntaxMutedColor = NSColor.tertiaryLabelColor
    let completedColor = NSColor.secondaryLabelColor
    let linkColor = ScratchpadTokens.Palette.editorAccent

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

    private let headings: [HeadingStyle]
    private var hangingIndentCache: [HangingIndentKey: NSParagraphStyle] = [:]

    private init() {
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
            .foregroundColor: NSColor.labelColor,
            .backgroundColor: ScratchpadTokens.Palette.inlineCodeBackground,
        ]
        codeFenceAttributes = [
            .font: codeFont,
            .foregroundColor: syntaxMutedColor,
            .paragraphStyle: codeParagraph,
        ]
        codeBlockAttributes = [
            .font: codeFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: codeParagraph,
        ]
        blockquoteAttributes = [
            .font: bodyFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: blockquoteParagraph,
        ]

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
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: style,
                ]
            ))
        }
        headings = builtHeadings
    }

    func headingAttributes(level: Int) -> [NSAttributedString.Key: Any] {
        headings[headingIndex(for: level)].attributes
    }

    func headingParagraph(level: Int) -> NSParagraphStyle {
        headings[headingIndex(for: level)].paragraph
    }

    func boldFont(for kind: MarkdownSyntax.LineKind) -> NSFont {
        if case let .heading(level, _) = kind {
            return headings[headingIndex(for: level)].boldFont
        }
        return bodyBoldFont
    }

    func italicFont(for kind: MarkdownSyntax.LineKind) -> NSFont {
        if case let .heading(level, _) = kind {
            return headings[headingIndex(for: level)].italicFont
        }
        return bodyItalicFont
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
