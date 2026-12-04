// Viewport-scoped TextKit 1 geometry caching and Retina vector drawing for `ScratchpadStyler`.
//
// Owns all viewport-local layout caches privately inside `ScratchpadViewportRenderer`, consuming
// immutable `ScratchpadViewportDocument` snapshots. Draws distinct fenced code cards with pre-laid-out
// non-overlapping language badges, continuous multi-line blockquote accent bars, rounded padded
// inline code pills, and optically baseline-centered Retina task checkboxes in O(log B + K_visible).

import AppKit

/// Private viewport geometry cache and Retina drawing collaborator owned by `ScratchpadStyler`.
final class ScratchpadViewportRenderer {
    /// Pre-measured top-right language badge rendered inside an inactive fenced code card.
    private struct CodeLanguageBadge {
        let label: NSString
        let rect: NSRect
        let textOrigin: NSPoint
    }

    /// Cached visible code card rect and optional precomputed top-right language badge.
    private struct CodeBlockCard {
        let rect: NSRect
        let badge: CodeLanguageBadge?
    }

    private var document = ScratchpadViewportDocument.empty
    private var checkboxTargets: [ScratchpadStyler.CheckboxTarget] = []
    private var codeBlockCards: [CodeBlockCard] = []
    private var blockquoteBarRects: [NSRect] = []
    private var inlineCodePillRects: [NSRect] = []
    private var geometryDirty = true
    private var lastLayoutWidth: CGFloat = 0
    private var lastViewportRect: NSRect = .null

    /// Replaces the current document snapshot and invalidates cached viewport geometry.
    func updateDocument(_ snapshot: ScratchpadViewportDocument) {
        document = snapshot
        geometryDirty = true
    }

    /// Marks cached viewport drawing geometry dirty after container-width changes.
    func invalidateGeometry() {
        geometryDirty = true
    }

    /// Returns the checkbox target whose hit rect contains `point`, rebuilding visible geometry only if dirty.
    func checkboxTarget(in textView: ScratchpadTextView, at point: NSPoint) -> ScratchpadStyler.CheckboxTarget? {
        guard document.hasTasks else { return nil }
        ensureGeometry(in: textView)
        return checkboxTargets.first { $0.hitRect.contains(point) }
    }

    /// Draws cached visible code block cards, language badges, inline code pills, and blockquote bars.
    func drawBackground(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        guard !document.codeBlocks.isEmpty || document.hasBlockquotes || document.hasInlineCode else { return }
        ensureGeometry(in: textView)
        let styles = ScratchpadStylePalette.shared

        drawCodeBlockCards(dirtyRect: dirtyRect, styles: styles)
        drawInlineCodePills(dirtyRect: dirtyRect, styles: styles)
        drawBlockquoteBars(dirtyRect: dirtyRect, styles: styles)
    }

    /// Draws cached visible vector checkboxes intersecting `dirtyRect` with zero work on cursor blinks.
    func drawOverlay(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        guard document.hasTasks else { return }
        ensureGeometry(in: textView)
        guard !checkboxTargets.isEmpty else { return }

        let styles = ScratchpadStylePalette.shared
        let radius = ScratchpadTokens.Editor.checkboxCornerRadius
        for target in checkboxTargets where target.boxRect.intersects(dirtyRect) {
            let box = target.boxRect
            let path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
            if target.checked {
                styles.editorAccent.setFill()
                path.fill()
                drawCheckmark(in: box, color: styles.checkboxCheckmark)
            } else {
                styles.checkboxStroke.setStroke()
                path.lineWidth = ScratchpadTokens.Editor.checkboxLineWidth
                path.stroke()
            }
        }
    }

    #if DEBUG
        /// Read-only snapshot of cached styling geometry exposed strictly to isolated debug dogfood runs.
        struct DebugGeometrySnapshot {
            let parsedLines: [MarkdownSyntax.LineInfo]
            let checkboxTargets: [ScratchpadStyler.CheckboxTarget]
            let codeBlockRects: [NSRect]
            let blockquoteBarRects: [NSRect]
            let activeLines: ClosedRange<Int>?
        }

        /// Rebuilds visible geometry if dirty and returns the live rects used by `drawBackground` / `drawOverlay`.
        func debugGeometrySnapshot(in textView: ScratchpadTextView) -> DebugGeometrySnapshot {
            ensureGeometry(in: textView)
            return DebugGeometrySnapshot(
                parsedLines: document.parsedLines,
                checkboxTargets: checkboxTargets,
                codeBlockRects: codeBlockCards.map(\.rect),
                blockquoteBarRects: blockquoteBarRects,
                activeLines: document.activeLines
            )
        }
    #endif

    // MARK: - Viewport Geometry Rebuild

    private func ensureGeometry(in textView: ScratchpadTextView) {
        let viewport = textView.visibleRect
        guard geometryDirty || textView.bounds.width != lastLayoutWidth || viewport != lastViewportRect else {
            return
        }
        geometryDirty = false
        lastLayoutWidth = textView.bounds.width
        lastViewportRect = viewport

        guard let lineRange = visibleLineRange(in: textView, viewport: viewport) else {
            checkboxTargets = []
            codeBlockCards = []
            blockquoteBarRects = []
            inlineCodePillRects = []
            return
        }
        rebuildCheckboxTargets(in: textView, lineRange: lineRange)
        rebuildCodeBlockCards(in: textView, lineRange: lineRange, viewport: viewport)
        rebuildBlockquoteBarRects(in: textView, lineRange: lineRange, viewport: viewport)
        rebuildInlineCodePillRects(in: textView, lineRange: lineRange)
    }

    /// Resolves the line slice intersecting `viewport`, returning `nil` when empty or overscrolled.
    private func visibleLineRange(in textView: ScratchpadTextView, viewport: NSRect) -> ClosedRange<Int>? {
        let lines = document.parsedLines
        guard !lines.isEmpty,
              !viewport.isEmpty,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else { return nil }
        let origin = textView.textContainerOrigin
        let containerRect = viewport.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        guard glyphRange.length > 0 else { return nil }
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let range = MarkdownSyntax.lineRange(in: lines, forUTF16Selection: charRange)
        let textLength = (textView.string as NSString).length
        let lastIndex = lines.count - 1
        if NSMaxRange(charRange) == textLength,
           range.upperBound + 1 == lastIndex,
           lines[lastIndex].fullRange.length == 0
        {
            let extraRect = layoutManager.extraLineFragmentRect
            if !extraRect.isNull, !extraRect.isEmpty, extraRect.intersects(containerRect) {
                return range.lowerBound ... lastIndex
            }
        }
        return range
    }

    private func rebuildCheckboxTargets(in textView: ScratchpadTextView, lineRange: ClosedRange<Int>) {
        guard document.hasTasks, let layoutManager = textView.layoutManager else {
            checkboxTargets = []
            return
        }
        let origin = textView.textContainerOrigin
        let bodyFont = ScratchpadStylePalette.shared.bodyFont
        let side = ScratchpadTokens.Editor.checkboxSide
        let pad = ScratchpadTokens.Editor.checkboxHitPadding
        let half = ScratchpadTokens.Editor.halfFactor
        let textLength = (textView.string as NSString).length
        var targets: [ScratchpadStyler.CheckboxTarget] = []

        for index in lineRange {
            guard case let .task(task) = document.parsedLines[index].kind, textLength > 0 else { continue }
            let safeMarker = task.markerRange.clamped(toUTF16Length: textLength)
            guard safeMarker.length > 0 else { continue }
            layoutManager.ensureLayout(forCharacterRange: safeMarker)

            let markerGlyph = layoutManager.glyphIndexForCharacter(at: safeMarker.location)
            let markerX = origin.x + layoutManager.location(forGlyphAt: markerGlyph).x
            let probeChar = task.bodyRange.length > 0 ? task.bodyRange.location : max(safeMarker.location, NSMaxRange(safeMarker) - 1)
            let safeProbe = min(max(0, probeChar), textLength - 1)
            let probeGlyph = layoutManager.glyphIndexForCharacter(at: safeProbe)
            let lineFrag = layoutManager.lineFragmentRect(forGlyphAt: probeGlyph, effectiveRange: nil)
            let probeLoc = layoutManager.location(forGlyphAt: probeGlyph)

            // Center optically on cap-height from the true glyph baseline so trailing line/paragraph
            // spacing differences between mid-document and EOF tasks never shift checkboxes vertically.
            let baselineY = origin.y + lineFrag.minY + probeLoc.y
            let opticalCenterY = baselineY - bodyFont.capHeight * half
            let boxX = Self.snapToRetinaHalfPoint(markerX + ScratchpadTokens.Editor.checkboxOffsetX)
            let boxY = Self.snapToRetinaHalfPoint(opticalCenterY - side * half)
            let boxRect = NSRect(x: boxX, y: boxY, width: side, height: side)
            let hitRect = boxRect.insetBy(dx: -pad, dy: -pad)
            targets.append(ScratchpadStyler.CheckboxTarget(lineIndex: index, boxRect: boxRect, hitRect: hitRect, checked: task.checked))
        }
        checkboxTargets = targets
    }

    /// Binary-searches sorted disjoint `codeBlocks` so scrolling stays O(log B + K_visible).
    private func rebuildCodeBlockCards(
        in textView: ScratchpadTextView,
        lineRange: ClosedRange<Int>,
        viewport: NSRect
    ) {
        let blocks = document.codeBlocks
        guard !blocks.isEmpty else {
            codeBlockCards = []
            return
        }
        var lo = 0
        var hi = blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if blocks[mid].endLine < lineRange.lowerBound {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var cards: [CodeBlockCard] = []
        for idx in lo ..< blocks.count {
            let block = blocks[idx]
            if block.openLine > lineRange.upperBound {
                break
            }
            if let card = makeCodeBlockCard(for: block, lineRange: lineRange, viewport: viewport, in: textView) {
                cards.append(card)
            }
        }
        codeBlockCards = cards
    }

    private func makeCodeBlockCard(
        for block: ScratchpadStyler.FencedCodeBlock,
        lineRange: ClosedRange<Int>,
        viewport: NSRect,
        in textView: ScratchpadTextView
    ) -> CodeBlockCard? {
        let insetX = ScratchpadTokens.Editor.codeBlockHorizontalInset
        let pair = ScratchpadTokens.Editor.pairFactor
        let span = block.visibleSpan(activeLines: document.activeLines)
        let continuesAbove = span.startLine < lineRange.lowerBound
        guard let vertical = resolveCodeCardVerticalBounds(
            span: span,
            lineRange: lineRange,
            viewport: viewport,
            in: textView
        ) else { return nil }

        let fullWidth = max(0, textView.bounds.width - textView.textContainerInset.width * pair + insetX * pair)
        let cardRect = NSRect(
            x: textView.textContainerInset.width - insetX,
            y: vertical.topY,
            width: fullWidth,
            height: vertical.bottomY - vertical.topY
        )
        let badge = resolveLanguageBadge(
            for: block,
            span: span,
            continuesAbove: continuesAbove,
            cardRect: cardRect,
            in: textView
        )
        return CodeBlockCard(rect: cardRect, badge: badge)
    }

    private func resolveLanguageBadge(
        for block: ScratchpadStyler.FencedCodeBlock,
        span: ScratchpadStyler.VisibleCodeSpan,
        continuesAbove: Bool,
        cardRect: NSRect,
        in textView: ScratchpadTextView
    ) -> CodeLanguageBadge? {
        // Inactive empty blocks keep their raw opening ```lang line visible, so skip the badge there.
        guard !span.openActive, !continuesAbove, block.hasBodyLines, !block.language.isEmpty else {
            return nil
        }
        let styles = ScratchpadStylePalette.shared
        let label = block.language as NSString
        let textSize = label.size(withAttributes: styles.codeLanguageTagAttributes)
        let padX = ScratchpadTokens.Editor.codeLanguageBadgePaddingX
        let padY = ScratchpadTokens.Editor.codeLanguageBadgePaddingY
        let insetX = ScratchpadTokens.Editor.codeLanguageBadgeInsetX
        let pair = ScratchpadTokens.Editor.pairFactor
        let badgeW = ceil(textSize.width + padX * pair)
        let badgeH = ceil(textSize.height + padY * pair)
        let badgeX = Self.snapToRetinaHalfPoint(cardRect.maxX - insetX - badgeW)
        let badgeY = Self.snapToRetinaHalfPoint(cardRect.minY + ScratchpadTokens.Editor.codeLanguageBadgeInsetY)
        let firstMaxX = firstLineUsedMaxX(in: textView, at: span.startLine) ?? 0
        // Skip the top-right badge whenever line-1 glyphs approach it or a very long tag would crowd the left border.
        guard badgeX >= cardRect.minX + insetX,
              firstMaxX + ScratchpadTokens.Editor.codeLanguageBadgeMinClearance < badgeX
        else { return nil }
        let rect = NSRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)
        return CodeLanguageBadge(label: label, rect: rect, textOrigin: NSPoint(x: rect.minX + padX, y: rect.minY + padY))
    }

    private func resolveCodeCardVerticalBounds(
        span: ScratchpadStyler.VisibleCodeSpan,
        lineRange: ClosedRange<Int>,
        viewport: NSRect,
        in textView: ScratchpadTextView
    ) -> (topY: CGFloat, bottomY: CGFloat)? {
        let continuesAbove = span.startLine < lineRange.lowerBound
        let continuesBelow = span.endLine > lineRange.upperBound
        let innerPadY = ScratchpadTokens.Editor.codeBlockInnerVerticalPadding
        let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
        let topY: CGFloat
        if continuesAbove {
            topY = viewport.minY - radius - innerPadY
        } else if let bounds = codeLineVisualBounds(in: textView, at: span.startLine) {
            topY = Self.snapToRetinaHalfPoint(bounds.top - innerPadY)
        } else {
            return nil
        }
        let bottomY: CGFloat
        if continuesBelow {
            bottomY = viewport.maxY + radius + innerPadY
        } else if let bounds = codeLineVisualBounds(in: textView, at: span.endLine) {
            bottomY = Self.snapToRetinaHalfPoint(bounds.bottom + innerPadY)
        } else {
            return nil
        }
        guard bottomY > topY else { return nil }
        return (topY, bottomY)
    }

    private func codeLineVisualBounds(in textView: ScratchpadTextView, at lineIndex: Int) -> (top: CGFloat, bottom: CGFloat)? {
        guard document.parsedLines.indices.contains(lineIndex), let layoutManager = textView.layoutManager else { return nil }
        let line = document.parsedLines[lineIndex]
        let origin = textView.textContainerOrigin
        let codeFont = ScratchpadStylePalette.shared.codeFont
        let textLength = (textView.string as NSString).length
        let queryRange = line.range.length > 0 ? line.range : line.fullRange

        if queryRange.length > 0 {
            let safeRange = queryRange.clamped(toUTF16Length: textLength)
            layoutManager.ensureLayout(forCharacterRange: safeRange)
            let glyphs = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let firstGlyph = glyphs.location
            let lastGlyph = NSMaxRange(glyphs) - 1
            let firstFrag = layoutManager.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: nil)
            let lastFrag = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
            let firstLoc = layoutManager.location(forGlyphAt: firstGlyph)
            let lastLoc = layoutManager.location(forGlyphAt: lastGlyph)
            return (
                top: origin.y + firstFrag.minY + firstLoc.y - codeFont.ascender,
                bottom: origin.y + lastFrag.minY + lastLoc.y - codeFont.descender
            )
        }

        let extra = layoutManager.extraLineFragmentRect
        guard !extra.isNull, !extra.isEmpty else { return nil }
        let top = origin.y + extra.minY + max(0, extra.height - (codeFont.ascender - codeFont.descender))
        return (top, origin.y + extra.maxY)
    }

    private func firstLineUsedMaxX(in textView: ScratchpadTextView, at lineIndex: Int) -> CGFloat? {
        guard document.parsedLines.indices.contains(lineIndex), let layoutManager = textView.layoutManager else { return nil }
        let line = document.parsedLines[lineIndex]
        guard line.range.length > 0 else { return 0 }
        let safeRange = line.range.clamped(toUTF16Length: (textView.string as NSString).length)
        layoutManager.ensureLayout(forCharacterRange: safeRange)
        let glyphs = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return 0 }
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        return textView.textContainerOrigin.x + used.maxX
    }

    private func rebuildBlockquoteBarRects(
        in textView: ScratchpadTextView,
        lineRange: ClosedRange<Int>,
        viewport: NSRect
    ) {
        guard document.hasBlockquotes else {
            blockquoteBarRects = []
            return
        }
        var rects: [NSRect] = []
        var runStart: Int?
        for index in lineRange {
            let isQuote = ScratchpadStyler.isBlockquote(document.parsedLines[index].kind)
            if isQuote, runStart == nil {
                runStart = index
            } else if !isQuote, let start = runStart {
                if let bar = makeBlockquoteBarRect(start: start, end: index - 1, lineRange: lineRange, viewport: viewport, in: textView) {
                    rects.append(bar)
                }
                runStart = nil
            }
        }
        if let start = runStart,
           let bar = makeBlockquoteBarRect(start: start, end: lineRange.upperBound, lineRange: lineRange, viewport: viewport, in: textView)
        {
            rects.append(bar)
        }
        blockquoteBarRects = rects
    }

    private func makeBlockquoteBarRect(
        start: Int,
        end: Int,
        lineRange: ClosedRange<Int>,
        viewport: NSRect,
        in textView: ScratchpadTextView
    ) -> NSRect? {
        let lines = document.parsedLines
        let barWidth = ScratchpadTokens.Editor.blockquoteBarWidth
        let insetY = ScratchpadTokens.Editor.blockquoteBarVerticalInset
        let quoteStyle = ScratchpadStylePalette.shared.blockquoteParagraph
        let continuesAbove = start == lineRange.lowerBound && start > 0 && ScratchpadStyler.isBlockquote(lines[start - 1].kind)
        let continuesBelow = end == lineRange.upperBound && end + 1 < lines.count && ScratchpadStyler.isBlockquote(lines[end + 1].kind)

        let topY: CGFloat
        if continuesAbove {
            topY = viewport.minY - barWidth
        } else if let firstRect = lineFragmentSpanRect(in: textView, at: start) {
            topY = firstRect.minY + insetY
        } else {
            return nil
        }

        let bottomY: CGFloat
        if continuesBelow {
            bottomY = viewport.maxY + barWidth
        } else if let lastRect = lineFragmentSpanRect(in: textView, at: end) {
            let trailing = trailingParagraphSpacing(for: lines[end], style: quoteStyle)
            bottomY = lastRect.maxY - trailing - insetY
        } else {
            return nil
        }

        let barX = textView.textContainerOrigin.x
            + ScratchpadTokens.Editor.lineFragmentPadding
            + ScratchpadTokens.Editor.blockquoteBarLeadingOffset
        return NSRect(x: Self.snapToRetinaHalfPoint(barX), y: Self.snapToRetinaHalfPoint(topY), width: barWidth, height: max(barWidth, bottomY - topY))
    }

    private func rebuildInlineCodePillRects(in textView: ScratchpadTextView, lineRange: ClosedRange<Int>) {
        guard document.hasInlineCode,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else {
            inlineCodePillRects = []
            return
        }
        let origin = textView.textContainerOrigin
        let codeFont = ScratchpadStylePalette.shared.codeFont
        let padX = ScratchpadTokens.Editor.inlineCodePillPaddingX
        let padY = ScratchpadTokens.Editor.inlineCodePillPaddingY
        let textLength = (textView.string as NSString).length
        var pills: [NSRect] = []

        for index in lineRange {
            for span in document.parsedLines[index].inlineSpans where span.kind == .inlineCode && span.contentRange.length > 0 {
                let safeRange = span.contentRange.clamped(toUTF16Length: textLength)
                layoutManager.ensureLayout(forCharacterRange: safeRange)
                let glyphRange = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
                guard glyphRange.length > 0 else { continue }
                layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, fragGlyphRange, _ in
                    let subRange = NSIntersectionRange(glyphRange, fragGlyphRange)
                    guard subRange.length > 0 else { return }
                    let raw = layoutManager.boundingRect(forGlyphRange: subRange, in: textContainer)
                    let loc = layoutManager.location(forGlyphAt: subRange.location)
                    let baselineY = origin.y + lineRect.minY + loc.y
                    let pillTop = Self.snapToRetinaHalfPoint(baselineY - codeFont.ascender - padY)
                    let pillBottom = Self.snapToRetinaHalfPoint(baselineY - codeFont.descender + padY)
                    let pillRect = NSRect(
                        x: Self.snapToRetinaHalfPoint(origin.x + raw.minX - padX),
                        y: pillTop,
                        width: max(0, raw.width + padX * ScratchpadTokens.Editor.pairFactor),
                        height: max(0, pillBottom - pillTop)
                    )
                    pills.append(pillRect)
                }
            }
        }
        inlineCodePillRects = pills
    }

    // MARK: - Drawing Primitives

    private func drawCodeBlockCards(dirtyRect: NSRect, styles: ScratchpadStylePalette) {
        guard !codeBlockCards.isEmpty else { return }
        let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
        let badgeRadius = ScratchpadTokens.Editor.codeLanguageBadgeCornerRadius
        for card in codeBlockCards where card.rect.intersects(dirtyRect) {
            let path = NSBezierPath(roundedRect: card.rect, xRadius: radius, yRadius: radius)
            styles.codeBlockBackground.setFill()
            path.fill()
            styles.codeBlockBorder.setStroke()
            path.lineWidth = DesignTokens.Metrics.hairline
            path.stroke()
            if let badge = card.badge {
                styles.codeLanguageBadgeFill.setFill()
                NSBezierPath(roundedRect: badge.rect, xRadius: badgeRadius, yRadius: badgeRadius).fill()
                badge.label.draw(at: badge.textOrigin, withAttributes: styles.codeLanguageTagAttributes)
            }
        }
    }

    private func drawInlineCodePills(dirtyRect: NSRect, styles: ScratchpadStylePalette) {
        guard !inlineCodePillRects.isEmpty else { return }
        let radius = ScratchpadTokens.Editor.inlineCodePillCornerRadius
        let borderWidth = ScratchpadTokens.Editor.inlineCodePillBorderWidth
        for pill in inlineCodePillRects where pill.intersects(dirtyRect) {
            let path = NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius)
            styles.inlineCodeBackground.setFill()
            path.fill()
            styles.inlineCodeBorder.setStroke()
            path.lineWidth = borderWidth
            path.stroke()
        }
    }

    private func drawBlockquoteBars(dirtyRect: NSRect, styles: ScratchpadStylePalette) {
        guard !blockquoteBarRects.isEmpty else { return }
        let radius = ScratchpadTokens.Editor.blockquoteBarWidth * ScratchpadTokens.Editor.halfFactor
        styles.blockquoteBar.setFill()
        for barRect in blockquoteBarRects where barRect.intersects(dirtyRect) {
            NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius).fill()
        }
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

    // MARK: - Line Fragment Helpers

    private func trailingParagraphSpacing(for line: MarkdownSyntax.LineInfo, style: NSParagraphStyle) -> CGFloat {
        line.fullRange.length > line.range.length ? (style.lineSpacing + style.paragraphSpacing) : 0
    }

    private func lineFragmentSpanRect(in textView: ScratchpadTextView, at lineIndex: Int) -> NSRect? {
        guard document.parsedLines.indices.contains(lineIndex), let layoutManager = textView.layoutManager else { return nil }
        let line = document.parsedLines[lineIndex]
        let queryRange = line.range.length > 0 ? line.range : line.fullRange
        guard queryRange.length > 0 else { return nil }
        let safeRange = queryRange.clamped(toUTF16Length: (textView.string as NSString).length)
        layoutManager.ensureLayout(forCharacterRange: safeRange)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }
        var unionRect = NSRect.null
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
            unionRect = unionRect.union(lineRect)
        }
        guard !unionRect.isNull, !unionRect.isEmpty else { return nil }
        let origin = textView.textContainerOrigin
        return unionRect.offsetBy(dx: origin.x, dy: origin.y)
    }

    private static func snapToRetinaHalfPoint(_ value: CGFloat) -> CGFloat {
        let scale = ScratchpadTokens.Editor.retinaSnapScale
        return (value * scale).rounded() / scale
    }
}
