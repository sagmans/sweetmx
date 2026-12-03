// Live Markdown attribute styling, custom Retina drawing, and cached TextKit geometry for Quick Scratchpad.
//
// Encapsulates all styling and geometry state inside `ScratchpadStyler` (held privately by
// `ScratchpadTextView`) so parsing runs once per edit, caret moves never re-parse or wipe the
// full buffer, cached style palettes avoid per-keystroke allocations, and 2 Hz cursor blinks
// redraw from cached rects without triggering TextKit layout or TextKit 2 downgrades.

import AppKit

/// Private styling, active-line reveal, and cached drawing collaborator for `ScratchpadTextView`.
final class ScratchpadStyler {
    /// Cached geometry for one rendered task checkbox in view coordinates.
    struct CheckboxTarget {
        let lineIndex: Int
        let boxRect: NSRect
        let hitRect: NSRect
        let checked: Bool
    }

    private var parsedLines: [MarkdownSyntax.LineInfo] = []
    private var lastTaskSummary = MarkdownSyntax.TaskSummary(completed: 0, total: 0, clearable: 0)
    private var checkboxTargets: [CheckboxTarget] = []
    private var codeBlockRects: [NSRect] = []
    private var blockquoteBarRects: [NSRect] = []
    private var hasCodeBlocks = false
    private var hasBlockquotes = false
    private var lastActiveLines: ClosedRange<Int>?
    private var isApplyingStyles = false
    private var geometryDirty = true
    private var lastLayoutWidth: CGFloat = 0

    var baseTypingAttributes: [NSAttributedString.Key: Any] {
        ScratchpadStylePalette.shared.bodyAttributes
    }

    /// Marks cached checkbox, code-block, and blockquote rects dirty after layout-width changes.
    func invalidateGeometry() {
        geometryDirty = true
    }

    /// Parses the document once, applies live Markdown styles without polluting Undo, and returns
    /// the freshly computed `TaskSummary` so `ScratchpadModel` never parses a second time.
    func restyleAfterTextChange(in textView: ScratchpadTextView) -> MarkdownSyntax.TaskSummary {
        guard !isApplyingStyles, !textView.hasMarkedText(), let storage = textView.textStorage else {
            return lastTaskSummary
        }

        isApplyingStyles = true
        defer { isApplyingStyles = false }

        let units = Array(textView.string.utf16)
        let lines = MarkdownSyntax.parse(units: units)
        let summary = MarkdownSyntax.taskSummary(units: units, lines: lines)
        let activeLines = MarkdownSyntax.lineRange(in: lines, forUTF16Selection: textView.selectedRange())

        parsedLines = lines
        lastTaskSummary = summary
        lastActiveLines = activeLines
        hasCodeBlocks = lines.contains { $0.kind == .codeFence || $0.kind == .codeBlockLine }
        hasBlockquotes = lines.contains {
            if case .blockquote = $0.kind {
                return true
            }
            return false
        }

        let styles = ScratchpadStylePalette.shared
        let fullRange = NSRange(location: 0, length: storage.length)
        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        if fullRange.length > 0 {
            storage.setAttributes(styles.bodyAttributes, range: fullRange)
            for (index, line) in lines.enumerated() {
                applyLineStyle(line, isActive: activeLines.contains(index), to: storage, styles: styles)
            }
        }
        storage.endEditing()
        textView.undoManager?.enableUndoRegistration()

        updateTypingAttributes(in: textView, activeLines: activeLines, styles: styles)
        geometryDirty = true
        textView.needsDisplay = true
        return summary
    }

    /// Updates active-line syntax reveal on selection changes without re-parsing the document.
    ///
    /// Horizontal moves within the same line skip all `NSTextStorage` mutations; vertical moves
    /// restyle only the lines leaving and entering the active range.
    func restyleAfterSelectionChange(in textView: ScratchpadTextView) {
        guard !isApplyingStyles, !textView.hasMarkedText(), let storage = textView.textStorage else { return }
        let expectedLength = parsedLines.last.map { NSMaxRange($0.fullRange) } ?? 0
        guard !parsedLines.isEmpty, expectedLength == storage.length else {
            _ = restyleAfterTextChange(in: textView)
            return
        }

        let activeLines = MarkdownSyntax.lineRange(in: parsedLines, forUTF16Selection: textView.selectedRange())
        let styles = ScratchpadStylePalette.shared
        updateTypingAttributes(in: textView, activeLines: activeLines, styles: styles)
        guard activeLines != lastActiveLines else { return }

        isApplyingStyles = true
        defer { isApplyingStyles = false }

        let previousLines = lastActiveLines
        lastActiveLines = activeLines

        var indicesToRestyle = Set<Int>()
        if let previousLines {
            for index in previousLines where parsedLines.indices.contains(index) {
                indicesToRestyle.insert(index)
            }
        }
        for index in activeLines where parsedLines.indices.contains(index) {
            indicesToRestyle.insert(index)
        }

        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        for index in indicesToRestyle.sorted() {
            let line = parsedLines[index]
            let resetRange = line.fullRange.clamped(toUTF16Length: storage.length)
            if resetRange.length > 0 {
                storage.setAttributes(styles.bodyAttributes, range: resetRange)
            }
            applyLineStyle(line, isActive: activeLines.contains(index), to: storage, styles: styles)
        }
        storage.endEditing()
        textView.undoManager?.enableUndoRegistration()

        geometryDirty = true
        textView.needsDisplay = true
    }

    /// Returns the checkbox target whose hit rect contains `point`, rebuilding cached geometry only if dirty.
    func checkboxTarget(in textView: ScratchpadTextView, at point: NSPoint) -> CheckboxTarget? {
        ensureGeometry(in: textView)
        return checkboxTargets.first { $0.hitRect.contains(point) }
    }

    /// Draws cached code block cards and blockquote accent bars intersecting `dirtyRect`.
    func drawBackground(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        guard hasCodeBlocks || hasBlockquotes else { return }
        ensureGeometry(in: textView)

        if !codeBlockRects.isEmpty {
            let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
            for cardRect in codeBlockRects where cardRect.intersects(dirtyRect) {
                let path = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)
                ScratchpadTokens.Palette.codeBlockBackground.setFill()
                path.fill()
                ScratchpadTokens.Palette.codeBlockBorder.setStroke()
                path.lineWidth = DesignTokens.Metrics.hairline
                path.stroke()
            }
        }

        if !blockquoteBarRects.isEmpty {
            let radius = ScratchpadTokens.Editor.blockquoteBarWidth * ScratchpadTokens.Editor.halfFactor
            ScratchpadTokens.Palette.blockquoteBar.setFill()
            for barRect in blockquoteBarRects where barRect.intersects(dirtyRect) {
                NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius).fill()
            }
        }
    }

    /// Draws cached vector checkboxes intersecting `dirtyRect` with zero layout work on cursor blinks.
    func drawOverlay(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        ensureGeometry(in: textView)
        guard !checkboxTargets.isEmpty else { return }

        let radius = ScratchpadTokens.Editor.checkboxCornerRadius
        let accent = ScratchpadTokens.Palette.editorAccent
        let strokeColor = ScratchpadTokens.Palette.checkboxStroke
        let checkmarkColor = ScratchpadTokens.Palette.checkboxCheckmark

        for target in checkboxTargets where target.boxRect.intersects(dirtyRect) {
            let box = target.boxRect
            let path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
            if target.checked {
                accent.setFill()
                path.fill()
                drawCheckmark(in: box, color: checkmarkColor)
            } else {
                strokeColor.setStroke()
                path.lineWidth = ScratchpadTokens.Editor.checkboxLineWidth
                path.stroke()
            }
        }
    }

    // MARK: - Line & Inline Styling Helpers

    private struct InlineStyleContext {
        let isActive: Bool
        let lineKind: MarkdownSyntax.LineKind
        let isCompletedTask: Bool
        let styles: ScratchpadStylePalette
    }

    private func applyLineStyle(
        _ line: MarkdownSyntax.LineInfo,
        isActive: Bool,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        guard line.range.length > 0 else { return }
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
        switch line.kind {
        case .paragraph:
            storage.addAttribute(.paragraphStyle, value: styles.bodyParagraph, range: fullRange)
        case let .heading(level, markerRange):
            storage.addAttributes(styles.headingAttributes(level: level), range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.headingParagraph(level: level), range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case let .task(task):
            let hanging = styles.hangingIndent(kind: .task, indentLength: task.indentRange.length)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            styleTaskMarker(task.markerRange, to: storage, styles: styles)
            if task.checked, task.bodyRange.length > 0 {
                storage.addAttributes(styles.completedTaskAttributes, range: task.bodyRange)
            }
        case let .bullet(indentRange, markerRange):
            let hanging = styles.hangingIndent(kind: .bullet, indentLength: indentRange.length)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .ordered(indentRange, markerRange, _):
            let hanging = styles.hangingIndent(kind: .ordered, indentLength: indentRange.length)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .blockquote(markerRange):
            storage.addAttributes(styles.blockquoteAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.blockquoteParagraph, range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case .codeFence:
            storage.addAttributes(styles.codeFenceAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.codeParagraph, range: fullRange)
        case .codeBlockLine:
            storage.addAttributes(styles.codeBlockAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.codeParagraph, range: fullRange)
        }

        let context = InlineStyleContext(
            isActive: isActive,
            lineKind: line.kind,
            isCompletedTask: isTaskChecked(line.kind),
            styles: styles
        )
        for span in line.inlineSpans {
            applyInlineSpan(span, context: context, to: storage)
        }
    }

    private func styleTaskMarker(_ markerRange: NSRange, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        // Hide the raw `- [ ] ` / `- [x] ` glyphs behind our vector checkbox with a fixed-pitch font so
        // toggling never shifts the body text horizontally. Keep the final space at body font height so
        // empty task lines preserve full line height.
        storage.addAttributes(styles.hiddenTaskMarkerAttributes, range: markerRange)
        if markerRange.length > 1 {
            let trailingSpace = NSRange(location: NSMaxRange(markerRange) - 1, length: 1)
            storage.addAttribute(.font, value: styles.bodyFont, range: trailingSpace)
        }
    }

    private func applyInlineSpan(
        _ span: MarkdownSyntax.InlineSpan,
        context: InlineStyleContext,
        to storage: NSTextStorage
    ) {
        let styles = context.styles
        switch span.kind {
        case .bold:
            storage.addAttribute(.font, value: styles.boldFont(for: context.lineKind), range: span.contentRange)
        case .italic:
            storage.addAttribute(.font, value: styles.italicFont(for: context.lineKind), range: span.contentRange)
        case .strikethrough:
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.contentRange)
            storage.addAttribute(.foregroundColor, value: styles.completedColor, range: span.contentRange)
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

    private func styleSyntaxRange(_ range: NSRange, isActive: Bool, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        guard range.length > 0 else { return }
        if isActive {
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: range)
        } else {
            storage.addAttributes(styles.collapsedSyntaxAttributes, range: range)
        }
    }

    private func isTaskChecked(_ kind: MarkdownSyntax.LineKind) -> Bool {
        if case let .task(task) = kind {
            return task.checked
        }
        return false
    }

    /// Resets `typingAttributes` to visible ink with matching paragraph metrics so typing next to
    /// hidden syntax markers never produces clear text or mismatched line height.
    private func updateTypingAttributes(
        in textView: ScratchpadTextView,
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
        case .codeFence, .codeBlockLine:
            textView.typingAttributes = styles.codeBlockAttributes
        case .blockquote:
            textView.typingAttributes = styles.blockquoteAttributes
        case .paragraph, .task, .bullet, .ordered:
            textView.typingAttributes = styles.bodyAttributes
        }
    }

    // MARK: - Cached Geometry & TextKit Queries

    private func ensureGeometry(in textView: ScratchpadTextView) {
        guard geometryDirty || textView.bounds.width != lastLayoutWidth else { return }
        geometryDirty = false
        lastLayoutWidth = textView.bounds.width

        rebuildCheckboxTargets(in: textView)
        rebuildCodeBlockRects(in: textView)
        rebuildBlockquoteBarRects(in: textView)
    }

    private func rebuildCheckboxTargets(in textView: ScratchpadTextView) {
        var targets: [CheckboxTarget] = []
        let side = ScratchpadTokens.Editor.checkboxSide
        let pad = ScratchpadTokens.Editor.checkboxHitPadding
        let half = ScratchpadTokens.Editor.halfFactor

        for (index, line) in parsedLines.enumerated() {
            guard case let .task(task) = line.kind,
                  let markerRect = boundingRect(in: textView, forUTF16Range: task.markerRange)
            else { continue }
            let boxX = floor(markerRect.minX + ScratchpadTokens.Editor.checkboxOffsetX)
            let boxY = floor(markerRect.minY + (markerRect.height - side) * half - ScratchpadTokens.Editor.checkboxOpticalShiftY)
            let boxRect = NSRect(x: boxX, y: boxY, width: side, height: side)
            let hitRect = boxRect.union(markerRect).insetBy(dx: -pad, dy: -pad)
            targets.append(CheckboxTarget(lineIndex: index, boxRect: boxRect, hitRect: hitRect, checked: task.checked))
        }
        checkboxTargets = targets
    }

    private func rebuildCodeBlockRects(in textView: ScratchpadTextView) {
        guard hasCodeBlocks else {
            codeBlockRects = []
            return
        }
        var rects: [NSRect] = []
        var blockStart: Int?
        for (index, line) in parsedLines.enumerated() {
            let isCode = line.kind == .codeFence || line.kind == .codeBlockLine
            if isCode, blockStart == nil {
                blockStart = index
            } else if !isCode, let start = blockStart {
                if let rect = makeCodeBlockCardRect(in: textView, startIndex: start, endIndex: index - 1) {
                    rects.append(rect)
                }
                blockStart = nil
            }
        }
        if let start = blockStart, let rect = makeCodeBlockCardRect(in: textView, startIndex: start, endIndex: parsedLines.count - 1) {
            rects.append(rect)
        }
        codeBlockRects = rects
    }

    private func makeCodeBlockCardRect(in textView: ScratchpadTextView, startIndex: Int, endIndex: Int) -> NSRect? {
        let startLoc = parsedLines[startIndex].range.location
        let endLoc = NSMaxRange(parsedLines[endIndex].range)
        let spanRange = NSRange(location: startLoc, length: max(1, endLoc - startLoc))
        guard let blockRect = lineFragmentSpanRect(in: textView, forUTF16Range: spanRange) else { return nil }

        let insetX = ScratchpadTokens.Editor.codeBlockHorizontalInset
        let insetY = ScratchpadTokens.Editor.codeBlockVerticalInset
        let pair = ScratchpadTokens.Editor.pairFactor
        let fullWidth = max(0, textView.bounds.width - textView.textContainerInset.width * pair + insetX * pair)
        return NSRect(
            x: textView.textContainerInset.width - insetX,
            y: blockRect.minY - insetY,
            width: fullWidth,
            height: blockRect.height + insetY * pair
        )
    }

    private func rebuildBlockquoteBarRects(in textView: ScratchpadTextView) {
        guard hasBlockquotes else {
            blockquoteBarRects = []
            return
        }
        let barWidth = ScratchpadTokens.Editor.blockquoteBarWidth
        let leadingOffset = ScratchpadTokens.Editor.blockquoteBarLeadingOffset
        let insetY = ScratchpadTokens.Editor.blockquoteBarVerticalInset
        let pair = ScratchpadTokens.Editor.pairFactor
        var rects: [NSRect] = []

        for line in parsedLines {
            guard case .blockquote = line.kind,
                  let lineRect = lineFragmentSpanRect(in: textView, forUTF16Range: line.range)
            else { continue }
            rects.append(NSRect(
                x: textView.textContainerOrigin.x + leadingOffset,
                y: lineRect.minY + insetY,
                width: barWidth,
                height: max(barWidth, lineRect.height - insetY * pair)
            ))
        }
        blockquoteBarRects = rects
    }

    private func drawCheckmark(in box: NSRect, color: NSColor) {
        let check = NSBezierPath()
        check.move(to: NSPoint(
            x: box.minX + box.width * ScratchpadTokens.Editor.checkmarkStartXFraction,
            y: box.minY + box.height * ScratchpadTokens.Editor.checkmarkStartYFraction
        ))
        check.line(to: NSPoint(
            x: box.minX + box.width * ScratchpadTokens.Editor.checkmarkMidXFraction,
            y: box.minY + box.height * ScratchpadTokens.Editor.checkmarkMidYFraction
        ))
        check.line(to: NSPoint(
            x: box.minX + box.width * ScratchpadTokens.Editor.checkmarkEndXFraction,
            y: box.minY + box.height * ScratchpadTokens.Editor.checkmarkEndYFraction
        ))
        check.lineWidth = ScratchpadTokens.Editor.checkmarkStrokeWidth
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        color.setStroke()
        check.stroke()
    }

    /// Queries TextKit 2 when active and NEVER touches `textView.layoutManager` unless TextKit 2 is
    /// absent, preventing accidental permanent downgrades to TextKit 1 compatibility mode.
    private func boundingRect(in textView: ScratchpadTextView, forUTF16Range range: NSRange) -> NSRect? {
        if let textLayoutManager = textView.textLayoutManager {
            guard let textRange = textKitRange(in: textView, forUTF16Range: range) else { return nil }
            textLayoutManager.ensureLayout(for: textRange)
            var unionRect = NSRect.null
            textLayoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
                unionRect = unionRect.union(frame)
                return true
            }
            guard !unionRect.isNull, !unionRect.isEmpty else { return nil }
            let origin = textView.textContainerOrigin
            return unionRect.offsetBy(dx: origin.x, dy: origin.y)
        }
        return textKit1Rect(in: textView, forUTF16Range: range, useLineFragments: false)
    }

    private func lineFragmentSpanRect(in textView: ScratchpadTextView, forUTF16Range range: NSRange) -> NSRect? {
        if let textLayoutManager = textView.textLayoutManager {
            guard let textRange = textKitRange(in: textView, forUTF16Range: range) else { return nil }
            textLayoutManager.ensureLayout(for: textRange)
            var unionRect = NSRect.null
            textLayoutManager.enumerateTextLayoutFragments(from: textRange.location, options: [.ensuresLayout]) { fragment in
                if fragment.rangeInElement.location.compare(textRange.endLocation) != .orderedAscending, !unionRect.isNull {
                    return false
                }
                unionRect = unionRect.union(fragment.layoutFragmentFrame)
                return fragment.rangeInElement.endLocation.compare(textRange.endLocation) == .orderedAscending
            }
            guard !unionRect.isNull, !unionRect.isEmpty else { return nil }
            let origin = textView.textContainerOrigin
            return unionRect.offsetBy(dx: origin.x, dy: origin.y)
        }
        return textKit1Rect(in: textView, forUTF16Range: range, useLineFragments: true)
    }

    /// Geometry lookup used strictly when `NSTextView.scrollableTextView()` runs on TextKit 1 (`NSLayoutManager`).
    private func textKit1Rect(in textView: ScratchpadTextView, forUTF16Range range: NSRange, useLineFragments: Bool) -> NSRect? {
        guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return nil }
        let safeRange = range.clamped(toUTF16Length: (textView.string as NSString).length)
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }

        let rect: NSRect
        if useLineFragments {
            var unionRect = NSRect.null
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
                unionRect = unionRect.union(lineRect)
            }
            rect = unionRect
        } else {
            rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        }
        guard !rect.isNull, !rect.isEmpty else { return nil }
        let origin = textView.textContainerOrigin
        return rect.offsetBy(dx: origin.x, dy: origin.y)
    }

    private func textKitRange(in textView: ScratchpadTextView, forUTF16Range range: NSRange) -> NSTextRange? {
        guard let storage = textView.textContentStorage,
              let docStart = storage.documentRange.location as NSTextLocation?
        else { return nil }
        let safeRange = range.clamped(toUTF16Length: (textView.string as NSString).length)
        guard let start = storage.location(docStart, offsetBy: safeRange.location),
              let end = storage.location(start, offsetBy: safeRange.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }
}

/// Process-wide cached AppKit font, color, and paragraph attribute bundles for live Markdown styling.
///
/// Colors are dynamic appearance-aware `NSColor` instances, so one shared palette safely serves
/// both light and dark appearances without per-keystroke font/paragraph allocations.
private final class ScratchpadStylePalette {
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

    private struct HangingIndentKey: Hashable {
        let kind: ListKind
        let indentLength: Int
    }

    static let shared = ScratchpadStylePalette()

    let bodyFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
    let bodyBoldFont: NSFont
    let bodyItalicFont: NSFont
    let codeFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeFontSize, weight: .regular)
    let codeBoldFont: NSFont
    let codeItalicFont: NSFont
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

    private let headingFonts: [NSFont]
    private let headingBoldFonts: [NSFont]
    private let headingItalicFonts: [NSFont]
    private let headingParagraphs: [NSParagraphStyle]
    private let headingAttributesByLevel: [[NSAttributedString.Key: Any]]
    private var hangingIndentCache: [HangingIndentKey: NSParagraphStyle] = [:]

    private init() {
        let fontManager = NSFontManager.shared
        bodyBoldFont = fontManager.convert(bodyFont, toHaveTrait: .boldFontMask)
        bodyItalicFont = fontManager.convert(bodyFont, toHaveTrait: .italicFontMask)
        codeBoldFont = fontManager.convert(codeFont, toHaveTrait: .boldFontMask)
        codeItalicFont = fontManager.convert(codeFont, toHaveTrait: .italicFontMask)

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
        let builtHeadingFonts = headingSpecs.map { NSFont.systemFont(ofSize: $0.size, weight: .semibold) }
        headingFonts = builtHeadingFonts
        headingBoldFonts = builtHeadingFonts.map { fontManager.convert($0, toHaveTrait: .boldFontMask) }
        headingItalicFonts = builtHeadingFonts.map { fontManager.convert($0, toHaveTrait: .italicFontMask) }
        let builtHeadingParagraphs = headingSpecs.map { spec -> NSParagraphStyle in
            let style = NSMutableParagraphStyle()
            style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
            style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
            style.paragraphSpacingBefore = spec.spacingBefore
            return style
        }
        headingParagraphs = builtHeadingParagraphs
        headingAttributesByLevel = zip(builtHeadingFonts, builtHeadingParagraphs).map { font, paragraph in
            [
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        }
    }

    func headingAttributes(level: Int) -> [NSAttributedString.Key: Any] {
        headingAttributesByLevel[headingIndex(for: level)]
    }

    func headingParagraph(level: Int) -> NSParagraphStyle {
        headingParagraphs[headingIndex(for: level)]
    }

    func boldFont(for kind: MarkdownSyntax.LineKind) -> NSFont {
        switch kind {
        case let .heading(level, _): headingBoldFonts[headingIndex(for: level)]
        case .codeFence, .codeBlockLine: codeBoldFont
        case .paragraph, .task, .bullet, .ordered, .blockquote: bodyBoldFont
        }
    }

    func italicFont(for kind: MarkdownSyntax.LineKind) -> NSFont {
        switch kind {
        case let .heading(level, _): headingItalicFonts[headingIndex(for: level)]
        case .codeFence, .codeBlockLine: codeItalicFont
        case .paragraph, .task, .bullet, .ordered, .blockquote: bodyItalicFont
        }
    }

    func hangingIndent(kind: ListKind, indentLength: Int) -> NSParagraphStyle {
        let key = HangingIndentKey(kind: kind, indentLength: indentLength)
        if let cached = hangingIndentCache[key] {
            return cached
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        style.headIndent = kind.baseIndent + CGFloat(indentLength) * ScratchpadTokens.Editor.indentPerSpace
        hangingIndentCache[key] = style
        return style
    }

    private func headingIndex(for level: Int) -> Int {
        min(max(0, level - 1), headingFonts.count - 1)
    }
}
