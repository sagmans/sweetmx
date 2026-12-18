// TextKit 1 viewport-scoped geometry calculation for Quick Scratchpad overlays and backgrounds.
//
// Reads only standard `NSTextView` layout properties and an immutable `ScratchpadViewportDocument`
// snapshot so geometry math stays acyclic and decoupled from editor subclasses and drawing state.
// Resolves visible lines, optically baseline-centered checkboxes, fenced code cards with non-overlapping
// top-right language badges, continuous blockquote bars, and rounded inline code pills in O(log B + K).

import AppKit

/// Pure immutable TextKit 1 viewport geometry calculator producing cached rects for rendering.
struct ScratchpadViewportLayout {
    /// Pre-measured top-right language badge rendered inside an inactive fenced code card.
    struct CodeLanguageBadge {
        let label: NSString
        let rect: NSRect
        let textOrigin: NSPoint
    }

    /// Cached visible code card rect, block line bounds, and optional precomputed top-right badge.
    struct CodeBlockCard {
        let rect: NSRect
        let openLine: Int
        let endLine: Int
        let visibleSpan: ScratchpadVisibleCodeSpan
        let badge: CodeLanguageBadge?
    }

    /// Complete set of Retina-snapped rects computed for one visible viewport slice.
    struct Geometry {
        let visibleLineRange: ClosedRange<Int>?
        let checkboxTargets: [ScratchpadCheckboxTarget]
        let codeBlockCards: [CodeBlockCard]
        let blockquoteBarRects: [NSRect]
        let inlineCodePillRects: [NSRect]

        static let empty = Geometry(
            visibleLineRange: nil,
            checkboxTargets: [],
            codeBlockCards: [],
            blockquoteBarRects: [],
            inlineCodePillRects: []
        )
    }

    let document: ScratchpadViewportDocument
    let textView: NSTextView
    let viewport: NSRect

    /// Recomputes all visible overlay and background rects intersecting `viewport`.
    func compute() -> Geometry {
        guard let lineRange = visibleLineRange() else {
            return .empty
        }
        return Geometry(
            visibleLineRange: lineRange,
            checkboxTargets: buildCheckboxTargets(lineRange: lineRange),
            codeBlockCards: buildCodeBlockCards(lineRange: lineRange),
            blockquoteBarRects: buildBlockquoteBarRects(lineRange: lineRange),
            inlineCodePillRects: buildInlineCodePillRects(lineRange: lineRange)
        )
    }

    // MARK: - Visible Line Range & Checkbox Geometry

    /// Resolves the line slice intersecting `viewport`, returning `nil` when empty or overscrolled.
    private func visibleLineRange() -> ClosedRange<Int>? {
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
            // Zero-length trailing EOF lines (such as an unclosed empty code line) exist only in `extraLineFragmentRect`.
            let extraRect = layoutManager.extraLineFragmentRect
            if !extraRect.isNull, !extraRect.isEmpty, extraRect.intersects(containerRect) {
                return range.lowerBound ... lastIndex
            }
        }
        return range
    }

    private func buildCheckboxTargets(lineRange: ClosedRange<Int>) -> [ScratchpadCheckboxTarget] {
        guard document.hasTasks, let layoutManager = textView.layoutManager else {
            return []
        }
        let origin = textView.textContainerOrigin
        let bodyFont = ScratchpadStylePalette.shared.bodyFont
        let side = ScratchpadTokens.Editor.checkboxSide
        let pad = ScratchpadTokens.Editor.checkboxHitPadding
        let half = ScratchpadTokens.Editor.halfFactor
        let textLength = (textView.string as NSString).length
        var targets: [ScratchpadCheckboxTarget] = []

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
            targets.append(ScratchpadCheckboxTarget(lineIndex: index, boxRect: boxRect, hitRect: hitRect, checked: task.checked))
        }
        return targets
    }

    // MARK: - Fenced Code Cards & Language Badges

    /// Binary-searches sorted disjoint `codeBlocks` so scrolling stays O(log B + K_visible).
    private func buildCodeBlockCards(lineRange: ClosedRange<Int>) -> [CodeBlockCard] {
        let blocks = document.codeBlocks
        guard !blocks.isEmpty else { return [] }
        let firstIdx = ScratchpadFencedCodeBlock.firstIndex(atOrAfter: lineRange.lowerBound, in: blocks)
        var cards: [CodeBlockCard] = []
        for idx in firstIdx ..< blocks.count {
            let block = blocks[idx]
            if block.openLine > lineRange.upperBound {
                break
            }
            if let card = makeCodeBlockCard(for: block, lineRange: lineRange) {
                cards.append(card)
            }
        }
        return cards
    }

    private func makeCodeBlockCard(for block: ScratchpadFencedCodeBlock, lineRange: ClosedRange<Int>) -> CodeBlockCard? {
        let insetX = ScratchpadTokens.Editor.codeBlockHorizontalInset
        let pair = ScratchpadTokens.Editor.pairFactor
        let span = block.visibleSpan(activeLines: document.activeLines)
        let continuesAbove = span.startLine < lineRange.lowerBound
        guard let vertical = resolveCodeCardVerticalBounds(span: span, lineRange: lineRange) else {
            return nil
        }

        let fullWidth = max(0, textView.bounds.width - textView.textContainerInset.width * pair + insetX * pair)
        let cardRect = NSRect(
            x: textView.textContainerInset.width - insetX,
            y: vertical.topY,
            width: fullWidth,
            height: vertical.bottomY - vertical.topY
        )
        let badge = resolveLanguageBadge(for: block, span: span, continuesAbove: continuesAbove, cardRect: cardRect)
        return CodeBlockCard(
            rect: cardRect,
            openLine: block.openLine,
            endLine: block.endLine,
            visibleSpan: span,
            badge: badge
        )
    }

    private func resolveLanguageBadge(
        for block: ScratchpadFencedCodeBlock,
        span: ScratchpadVisibleCodeSpan,
        continuesAbove: Bool,
        cardRect: NSRect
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
        let insetY = ScratchpadTokens.Editor.codeLanguageBadgeInsetY
        let pair = ScratchpadTokens.Editor.pairFactor
        let badgeW = ceil(textSize.width + padX * pair)
        let badgeH = ceil(textSize.height + padY * pair)
        let badgeX = Self.snapToRetinaHalfPoint(cardRect.maxX - insetX - badgeW)
        let badgeY = Self.snapToRetinaHalfPoint(cardRect.minY + insetY)
        let firstMaxX = firstLineUsedMaxX(at: span.startLine) ?? 0
        // Skip the top-right badge if it would crowd line-1 glyphs, the left edge, or the bottom border.
        guard badgeX >= cardRect.minX + insetX,
              badgeY + badgeH <= cardRect.maxY - insetY,
              firstMaxX + ScratchpadTokens.Editor.codeLanguageBadgeMinClearance < badgeX
        else { return nil }
        let rect = NSRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)
        return CodeLanguageBadge(label: label, rect: rect, textOrigin: NSPoint(x: rect.minX + padX, y: rect.minY + padY))
    }

    private func resolveCodeCardVerticalBounds(
        span: ScratchpadVisibleCodeSpan,
        lineRange: ClosedRange<Int>
    ) -> (topY: CGFloat, bottomY: CGFloat)? {
        let continuesAbove = span.startLine < lineRange.lowerBound
        let continuesBelow = span.endLine > lineRange.upperBound
        let innerPadY = ScratchpadTokens.Editor.codeBlockInnerVerticalPadding
        let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
        let topY: CGFloat
        if continuesAbove {
            // Extend past viewport edge by `radius + innerPadY` so scrolled cards never display fake rounded caps.
            topY = viewport.minY - radius - innerPadY
        } else if let bounds = codeLineVisualBounds(at: span.startLine) {
            topY = Self.snapToRetinaHalfPoint(bounds.top - innerPadY)
        } else {
            return nil
        }
        let bottomY: CGFloat
        if continuesBelow {
            bottomY = viewport.maxY + radius + innerPadY
        } else if let bounds = codeLineVisualBounds(at: span.endLine) {
            bottomY = Self.snapToRetinaHalfPoint(bounds.bottom + innerPadY)
        } else {
            return nil
        }
        guard bottomY > topY else { return nil }
        return (topY, bottomY)
    }

    private func codeLineVisualBounds(at lineIndex: Int) -> (top: CGFloat, bottom: CGFloat)? {
        guard document.parsedLines.indices.contains(lineIndex), let layoutManager = textView.layoutManager else { return nil }
        let line = document.parsedLines[lineIndex]
        let origin = textView.textContainerOrigin
        let codeFont = ScratchpadStylePalette.shared.codeFont
        let queryRange = line.range.length > 0 ? line.range : line.fullRange

        if queryRange.length > 0 {
            guard let glyphs = laidOutGlyphRange(for: queryRange, layoutManager: layoutManager) else { return nil }
            let firstGlyph = glyphs.location
            let lastGlyph = NSMaxRange(glyphs) - 1
            let firstFrag = layoutManager.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: nil)
            let lastFrag = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
            let firstLoc = layoutManager.location(forGlyphAt: firstGlyph)
            let lastLoc = layoutManager.location(forGlyphAt: lastGlyph)
            return (
                top: origin.y + firstFrag.minY + firstLoc.y - codeFont.ascender,
                // `NSFont.descender` is negative, so subtracting moves downward in flipped Y coordinates.
                bottom: origin.y + lastFrag.minY + lastLoc.y - codeFont.descender
            )
        }

        let extra = layoutManager.extraLineFragmentRect
        guard !extra.isNull, !extra.isEmpty else { return nil }
        let top = origin.y + extra.minY + max(0, extra.height - (codeFont.ascender - codeFont.descender))
        return (top, origin.y + extra.maxY)
    }

    private func firstLineUsedMaxX(at lineIndex: Int) -> CGFloat? {
        guard document.parsedLines.indices.contains(lineIndex), let layoutManager = textView.layoutManager else { return nil }
        let line = document.parsedLines[lineIndex]
        guard line.range.length > 0, let glyphs = laidOutGlyphRange(for: line.range, layoutManager: layoutManager) else { return 0 }
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        return textView.textContainerOrigin.x + used.maxX
    }

    // MARK: - Blockquote Bars & Inline Code Pills

    private func buildBlockquoteBarRects(lineRange: ClosedRange<Int>) -> [NSRect] {
        guard document.hasBlockquotes else { return [] }
        var rects: [NSRect] = []
        var runStart: Int?
        for index in lineRange {
            let isQuote = document.parsedLines[index].kind.isBlockquote
            if isQuote, runStart == nil {
                runStart = index
            } else if !isQuote, let start = runStart {
                if let bar = makeBlockquoteBarRect(start: start, end: index - 1, lineRange: lineRange) {
                    rects.append(bar)
                }
                runStart = nil
            }
        }
        if let start = runStart,
           let bar = makeBlockquoteBarRect(start: start, end: lineRange.upperBound, lineRange: lineRange)
        {
            rects.append(bar)
        }
        return rects
    }

    private func makeBlockquoteBarRect(start: Int, end: Int, lineRange: ClosedRange<Int>) -> NSRect? {
        let lines = document.parsedLines
        let barWidth = ScratchpadTokens.Editor.blockquoteBarWidth
        let insetY = ScratchpadTokens.Editor.blockquoteBarVerticalInset
        let quoteStyle = ScratchpadStylePalette.shared.blockquoteParagraph
        let continuesAbove = start == lineRange.lowerBound && start > 0 && lines[start - 1].kind.isBlockquote
        let continuesBelow = end == lineRange.upperBound && end + 1 < lines.count && lines[end + 1].kind.isBlockquote

        let topY: CGFloat
        if continuesAbove {
            // Extend off-viewport by `barWidth` so rounded bar ends stay clipped during scrolling.
            topY = viewport.minY - barWidth
        } else if let firstRect = lineFragmentSpanRect(at: start) {
            topY = firstRect.minY + insetY
        } else {
            return nil
        }

        let bottomY: CGFloat
        if continuesBelow {
            bottomY = viewport.maxY + barWidth
        } else if let lastRect = lineFragmentSpanRect(at: end) {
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

    private func buildInlineCodePillRects(lineRange: ClosedRange<Int>) -> [NSRect] {
        guard document.hasInlineCode,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else { return [] }
        let origin = textView.textContainerOrigin
        let codeFont = ScratchpadStylePalette.shared.codeFont
        let padX = ScratchpadTokens.Editor.inlineCodePillPaddingX
        let padY = ScratchpadTokens.Editor.inlineCodePillPaddingY
        var pills: [NSRect] = []

        for index in lineRange {
            for span in document.parsedLines[index].inlineSpans where span.kind == .inlineCode && span.contentRange.length > 0 {
                guard let glyphRange = laidOutGlyphRange(for: span.contentRange, layoutManager: layoutManager) else {
                    continue
                }
                layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, fragGlyphRange, _ in
                    let subRange = NSIntersectionRange(glyphRange, fragGlyphRange)
                    guard subRange.length > 0 else { return }
                    let raw = layoutManager.boundingRect(forGlyphRange: subRange, in: textContainer)
                    let loc = layoutManager.location(forGlyphAt: subRange.location)
                    let baselineY = origin.y + lineRect.minY + loc.y
                    let pillTop = Self.snapToRetinaHalfPoint(baselineY - codeFont.ascender - padY)
                    // `descender` is negative in AppKit, so subtraction extends below the baseline.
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
        return pills
    }

    // MARK: - Line Fragment Helpers

    private func laidOutGlyphRange(for characterRange: NSRange, layoutManager: NSLayoutManager) -> NSRange? {
        let safeRange = characterRange.clamped(toUTF16Length: (textView.string as NSString).length)
        guard safeRange.length > 0 else { return nil }
        layoutManager.ensureLayout(forCharacterRange: safeRange)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
        return glyphRange.length > 0 ? glyphRange : nil
    }

    /// Excludes trailing inter-line/paragraph gap from the bottom of a blockquote bar when newline-terminated.
    private func trailingParagraphSpacing(for line: MarkdownSyntax.LineInfo, style: NSParagraphStyle) -> CGFloat {
        line.fullRange.length > line.range.length ? (style.lineSpacing + style.paragraphSpacing) : 0
    }

    private func lineFragmentSpanRect(at lineIndex: Int) -> NSRect? {
        guard document.parsedLines.indices.contains(lineIndex), let layoutManager = textView.layoutManager else { return nil }
        let line = document.parsedLines[lineIndex]
        let queryRange = line.range.length > 0 ? line.range : line.fullRange
        guard let glyphRange = laidOutGlyphRange(for: queryRange, layoutManager: layoutManager) else { return nil }
        var unionRect = NSRect.null
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
            unionRect = unionRect.union(lineRect)
        }
        guard !unionRect.isNull, !unionRect.isEmpty else { return nil }
        let origin = textView.textContainerOrigin
        return unionRect.offsetBy(dx: origin.x, dy: origin.y)
    }

    /// Snaps coordinates to half-point (`1 px` on `@2x` Retina) boundaries to prevent blurry hairlines.
    private static func snapToRetinaHalfPoint(_ value: CGFloat) -> CGFloat {
        let scale = ScratchpadTokens.Editor.retinaSnapScale
        return (value * scale).rounded() / scale
    }
}
