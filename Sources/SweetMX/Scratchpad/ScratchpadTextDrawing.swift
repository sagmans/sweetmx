// Viewport geometry cache coordinator and Retina vector drawing for Quick Scratchpad.
//
// Owns cached viewport geometry privately inside `ScratchpadViewportRenderer`, delegates TextKit 1
// rect computation to `ScratchpadViewportLayout`, and draws fenced code cards, top-right language
// badges, inline code pills, blockquote accent bars, and optically centered checkboxes against any
// standard `NSTextView` with zero work on cursor blinks.

import AppKit

/// Viewport geometry cache and Retina vector drawing collaborator owned by the editor text view.
final class ScratchpadViewportRenderer {
    private var document = ScratchpadViewportDocument.empty
    private var geometry = ScratchpadViewportLayout.Geometry.empty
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
    func checkboxTarget(in textView: NSTextView, at point: NSPoint) -> ScratchpadCheckboxTarget? {
        guard document.hasTasks else { return nil }
        ensureGeometry(in: textView)
        return geometry.checkboxTargets.first { $0.hitRect.contains(point) }
    }

    /// Draws cached visible code block cards, language badges, inline code pills, and blockquote bars.
    func drawBackground(in textView: NSTextView, dirtyRect: NSRect) {
        guard !document.codeBlocks.isEmpty || document.hasBlockquotes || document.hasInlineCode else { return }
        ensureGeometry(in: textView)
        let styles = ScratchpadStylePalette.shared

        drawCodeBlockCards(dirtyRect: dirtyRect, styles: styles)
        drawInlineCodePills(dirtyRect: dirtyRect, styles: styles)
        drawBlockquoteBars(dirtyRect: dirtyRect, styles: styles)
    }

    /// Draws cached visible vector checkboxes intersecting `dirtyRect` with zero work on cursor blinks.
    func drawOverlay(in textView: NSTextView, dirtyRect: NSRect) {
        guard document.hasTasks else { return }
        ensureGeometry(in: textView)
        guard !geometry.checkboxTargets.isEmpty else { return }

        let styles = ScratchpadStylePalette.shared
        let radius = ScratchpadTokens.Editor.checkboxCornerRadius
        for target in geometry.checkboxTargets where target.boxRect.intersects(dirtyRect) {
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
        /// Read-only code card geometry with exact parsed line spans for dogfood spacing assertions.
        struct DebugCodeCard {
            let rect: NSRect
            let openLine: Int
            let endLine: Int
            let visibleSpan: ScratchpadVisibleCodeSpan
        }

        /// Read-only snapshot of cached styling geometry exposed strictly to isolated debug dogfood runs.
        struct DebugGeometrySnapshot {
            let parsedLines: [MarkdownSyntax.LineInfo]
            let visibleLineRange: ClosedRange<Int>?
            let checkboxTargets: [ScratchpadCheckboxTarget]
            let codeBlockCards: [DebugCodeCard]
            let blockquoteBarRects: [NSRect]
            let activeLines: ClosedRange<Int>?
        }

        /// Rebuilds visible geometry if dirty and returns the live rects used by `drawBackground` / `drawOverlay`.
        func debugGeometrySnapshot(in textView: NSTextView) -> DebugGeometrySnapshot {
            ensureGeometry(in: textView)
            return DebugGeometrySnapshot(
                parsedLines: document.parsedLines,
                visibleLineRange: geometry.visibleLineRange,
                checkboxTargets: geometry.checkboxTargets,
                codeBlockCards: geometry.codeBlockCards.map {
                    DebugCodeCard(rect: $0.rect, openLine: $0.openLine, endLine: $0.endLine, visibleSpan: $0.visibleSpan)
                },
                blockquoteBarRects: geometry.blockquoteBarRects,
                activeLines: document.activeLines
            )
        }
    #endif

    // MARK: - Viewport Cache Coordination

    /// Recomputes viewport rects only when invalidated, resized horizontally, or scrolled (idle on cursor blinks).
    private func ensureGeometry(in textView: NSTextView) {
        let viewport = textView.visibleRect
        guard geometryDirty || textView.bounds.width != lastLayoutWidth || viewport != lastViewportRect else {
            return
        }
        geometryDirty = false
        lastLayoutWidth = textView.bounds.width
        lastViewportRect = viewport
        geometry = ScratchpadViewportLayout(document: document, textView: textView, viewport: viewport).compute()
    }

    // MARK: - Drawing Primitives

    private func drawCodeBlockCards(dirtyRect: NSRect, styles: ScratchpadStylePalette) {
        guard !geometry.codeBlockCards.isEmpty else { return }
        let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
        let badgeRadius = ScratchpadTokens.Editor.codeLanguageBadgeCornerRadius
        for card in geometry.codeBlockCards where card.rect.intersects(dirtyRect) {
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
        guard !geometry.inlineCodePillRects.isEmpty else { return }
        let radius = ScratchpadTokens.Editor.inlineCodePillCornerRadius
        let borderWidth = ScratchpadTokens.Editor.inlineCodePillBorderWidth
        for pill in geometry.inlineCodePillRects where pill.intersects(dirtyRect) {
            let path = NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius)
            styles.inlineCodeBackground.setFill()
            path.fill()
            styles.inlineCodeBorder.setStroke()
            path.lineWidth = borderWidth
            path.stroke()
        }
    }

    private func drawBlockquoteBars(dirtyRect: NSRect, styles: ScratchpadStylePalette) {
        guard !geometry.blockquoteBarRects.isEmpty else { return }
        let radius = ScratchpadTokens.Editor.blockquoteBarWidth * ScratchpadTokens.Editor.halfFactor
        styles.blockquoteBar.setFill()
        for barRect in geometry.blockquoteBarRects where barRect.intersects(dirtyRect) {
            NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius).fill()
        }
    }

    /// Draws a rounded checkmark polyline in flipped (top-down Y) coordinates descending to `mid` then rising.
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
}
