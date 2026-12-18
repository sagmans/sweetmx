// Stateless `NSTextStorage` attribute and `typingAttributes` applier for Quick Scratchpad.
//
// Translates parsed `MarkdownSyntax.LineInfo` blocks, inline spans, and fenced code line roles
// into cached `ScratchpadStylePalette` attributes against standard `NSTextStorage` and `NSTextView`
// interfaces, isolating attribute mutation from incremental diff state and editor subclasses.

import AppKit

/// Applies cached live-Markdown text attributes and typing attributes without owning diff state.
enum ScratchpadAttributeApplier {
    /// Immutable styling inputs shared across per-line attribute updates in one transaction.
    struct DocumentContext {
        let parsedLines: [MarkdownSyntax.LineInfo]
        let codeBlocks: [ScratchpadFencedCodeBlock]
        let activeLines: ClosedRange<Int>
        let styles: ScratchpadStylePalette
    }

    private struct InlineStyleContext {
        let isActive: Bool
        let lineKind: MarkdownSyntax.LineKind
        let isCompletedTask: Bool
        let styles: ScratchpadStylePalette
    }

    /// Resets one line to base body attributes and reapplies its block and inline Markdown styling.
    static func restyleLine(at index: Int, context: DocumentContext, in storage: NSTextStorage) {
        guard context.parsedLines.indices.contains(index) else { return }
        let line = context.parsedLines[index]
        let resetRange = line.fullRange.clamped(toUTF16Length: storage.length)
        if resetRange.length > 0 {
            storage.setAttributes(context.styles.bodyAttributes, range: resetRange)
        }
        applyLineStyle(at: index, context: context, to: storage)
    }

    /// Applies block, hanging-indent, fenced-code, and inline Markdown attributes to one line.
    static func applyLineStyle(at index: Int, context: DocumentContext, to storage: NSTextStorage) {
        let line = context.parsedLines[index]
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
        let isActive = context.activeLines.contains(index)
        let styles = context.styles

        guard line.range.length > 0 else {
            // Empty lines inside fenced code still carry newline-backed card spacing.
            if fullRange.length > 0, case .codeBlockLine = line.kind {
                applyFencedCodeLineStyle(at: index, context: context, isFence: false, to: storage)
            }
            return
        }

        switch line.kind {
        case .paragraph:
            break
        case let .heading(level, markerRange):
            storage.addAttributes(styles.headingAttributes(level: level), range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case let .task(task):
            applyListHangingIndent(kind: .task, indentRange: task.indentRange, fullRange: fullRange, to: storage, styles: styles)
            styleTaskMarker(task.markerRange, to: storage, styles: styles)
            if task.checked, task.bodyRange.length > 0 {
                storage.addAttributes(styles.completedTaskAttributes, range: task.bodyRange)
            }
        case let .bullet(indentRange, markerRange, marker):
            applyListHangingIndent(kind: .bullet(marker), indentRange: indentRange, fullRange: fullRange, to: storage, styles: styles)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .ordered(indentRange, markerRange, _):
            // Subtract `". "` (`doubleMarkerLength`) to bucket indent cache by digit count only.
            let digits = max(1, markerRange.length - MarkdownSyntax.Token.doubleMarkerLength)
            applyListHangingIndent(kind: .ordered(digitCount: digits), indentRange: indentRange, fullRange: fullRange, to: storage, styles: styles)
            storage.addAttributes(styles.orderedMarkerAttributes, range: markerRange)
        case let .blockquote(markerRange):
            storage.addAttributes(styles.blockquoteAttributes, range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case .codeFence:
            applyFencedCodeLineStyle(at: index, context: context, isFence: true, to: storage)
        case .codeBlockLine:
            applyFencedCodeLineStyle(at: index, context: context, isFence: false, to: storage)
        }

        let inlineContext = InlineStyleContext(
            isActive: isActive,
            lineKind: line.kind,
            isCompletedTask: isTaskChecked(line.kind),
            styles: styles
        )
        for span in line.inlineSpans {
            applyInlineSpan(span, context: inlineContext, to: storage)
        }
    }

    /// Resets `typingAttributes` to visible ink with matching paragraph metrics so typing next to
    /// hidden syntax markers never produces clear text or mismatched line height.
    static func updateTypingAttributes(
        in textView: NSTextView,
        parsedLines: [MarkdownSyntax.LineInfo],
        activeLines: ClosedRange<Int>,
        styles: ScratchpadStylePalette
    ) {
        guard parsedLines.indices.contains(activeLines.lowerBound) else {
            textView.typingAttributes = styles.bodyAttributes
            return
        }
        switch parsedLines[activeLines.lowerBound].kind {
        case let .heading(level, _):
            textView.typingAttributes = styles.headingAttributes(level: level)
        case .codeFence:
            textView.typingAttributes = styles.codeFenceAttributes
        case .codeBlockLine:
            textView.typingAttributes = styles.codeBlockAttributes
        case .blockquote:
            textView.typingAttributes = styles.blockquoteAttributes
        case .paragraph, .task, .bullet, .ordered:
            textView.typingAttributes = styles.bodyAttributes
        }
    }

    // MARK: - Block & Inline Helpers

    /// Applies fixed-pitch indent-space font (capped to `maxHangingIndentSpaces`) and cached hanging indent.
    private static func applyListHangingIndent(
        kind: ScratchpadStylePalette.ListKind,
        indentRange: NSRange,
        fullRange: NSRange,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        let clampedLen = min(indentRange.length, ScratchpadTokens.Editor.maxHangingIndentSpaces)
        if clampedLen > 0 {
            storage.addAttribute(.font, value: styles.indentSpaceFont, range: NSRange(location: indentRange.location, length: clampedLen))
        }
        let visualWidth = MarkdownSyntax.visualIndentWidth(in: storage.string as NSString, range: indentRange)
        let hanging = styles.hangingIndent(kind: kind, indentWidth: visualWidth)
        storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
    }

    /// Styles code fences and body lines via `ScratchpadFencedCodeBlock.lineRole` so collapse and
    /// positional card clearance share one single source of truth with viewport layout.
    private static func applyFencedCodeLineStyle(
        at index: Int,
        context: DocumentContext,
        isFence: Bool,
        to storage: NSTextStorage
    ) {
        let line = context.parsedLines[index]
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
        let role = ScratchpadFencedCodeBlock.containing(lineIndex: index, in: context.codeBlocks)?
            .lineRole(at: index, activeLines: context.activeLines) ?? .visible(.middle)

        switch role {
        case .collapsed:
            storage.addAttributes(context.styles.collapsedSyntaxAttributes, range: fullRange)
            storage.addAttribute(.paragraphStyle, value: context.styles.collapsedFenceParagraph, range: fullRange)
        case let .visible(bodyRole):
            let textRange = line.range.length > 0 ? line.range : fullRange
            let baseAttrs = isFence ? context.styles.codeFenceAttributes : context.styles.codeBlockAttributes
            storage.addAttributes(baseAttrs, range: textRange)
            storage.addAttribute(.paragraphStyle, value: context.styles.codeBodyParagraph(for: bodyRole), range: fullRange)
        }
    }

    private static func styleTaskMarker(_ markerRange: NSRange, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        storage.addAttributes(styles.hiddenTaskMarkerAttributes, range: markerRange)
        // Keep the trailing space of `- [ ] ` in `bodyFont` so empty task lines preserve full body
        // caret height and advance width matches `ListPrefixMetrics.taskMarkerAdvance` with zero drift.
        if markerRange.length > 1 {
            let trailingSpace = NSRange(location: NSMaxRange(markerRange) - 1, length: 1)
            storage.addAttribute(.font, value: styles.bodyFont, range: trailingSpace)
        }
    }

    /// Applies inline emphasis, pill styling, or allowlisted link attributes; completed tasks keep dimmed ink.
    private static func applyInlineSpan(
        _ span: MarkdownSyntax.InlineSpan,
        context: InlineStyleContext,
        to storage: NSTextStorage
    ) {
        let styles = context.styles
        switch span.kind {
        case .bold, .italic:
            storage.addAttributes(styles.emphasisAttributes(bold: span.kind == .bold, for: context.lineKind), range: span.contentRange)
        case .strikethrough:
            storage.addAttributes(styles.completedTaskAttributes, range: span.contentRange)
        case .inlineCode:
            storage.addAttributes(styles.inlineCodeAttributes, range: span.contentRange)
            if context.isCompletedTask {
                storage.addAttributes(styles.completedTaskAttributes, range: span.contentRange)
            }
        case let .link(url):
            if let url {
                storage.addAttribute(.link, value: url, range: span.contentRange)
                storage.addAttribute(.foregroundColor, value: context.isCompletedTask ? styles.completedColor : styles.linkColor, range: span.contentRange)
                storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: span.contentRange)
            }
        }
        for syntaxRange in span.syntaxRanges {
            styleSyntaxRange(syntaxRange, isActive: context.isActive, to: storage, styles: styles)
        }
    }

    /// Shows raw delimiters in muted ink on active lines or collapses them on inactive lines.
    private static func styleSyntaxRange(_ range: NSRange, isActive: Bool, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        guard range.length > 0 else { return }
        if isActive {
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: range)
        } else {
            storage.addAttributes(styles.collapsedSyntaxAttributes, range: range)
        }
    }

    private static func isTaskChecked(_ kind: MarkdownSyntax.LineKind) -> Bool {
        if case let .task(task) = kind {
            return task.checked
        }
        return false
    }
}
