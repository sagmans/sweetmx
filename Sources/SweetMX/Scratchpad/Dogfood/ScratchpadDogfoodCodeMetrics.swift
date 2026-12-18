// Quantitative fenced code block card, fence collapse, and inner/outer padding metrics.
//
// Extends `ScratchpadDogfoodMetrics` with Group D assertions verifying distinct adjacent cards,
// collapsed inactive fences, card-to-neighbor clearance, and symmetric inner card padding.

#if DEBUG
    import AppKit
    import Foundation

    extension ScratchpadDogfoodMetrics {
        /// Evaluates card count, inactive fence collapse, outer clearance, and inner padding for fenced code blocks.
        static func measureCodeBlocks(
            in textView: ScratchpadTextView,
            expectedCardCount: Int,
            expectInactiveFencesCollapsed: Bool,
            checkOuterClearance: Bool = true
        ) -> [DogfoodMetricJSON] {
            withLaidOutSnapshot(in: textView) { layoutManager, snapshot in
                guard let storage = textView.textStorage else { return [] }
                let cards = snapshot.codeBlockCards
                var metrics: [DogfoodMetricJSON] = [
                    .equal("code.card_count", value: cards.count, expected: expectedCardCount, detail: "cards=\(cards.count)"),
                ]
                if expectInactiveFencesCollapsed {
                    metrics.append(contentsOf: measureInactiveFenceCollapse(snapshot: snapshot, layoutManager: layoutManager, storage: storage))
                }
                if checkOuterClearance, !cards.isEmpty {
                    metrics.append(contentsOf: measureCodeCardSpacing(cards: cards, snapshot: snapshot, textView: textView, layoutManager: layoutManager))
                }
                return metrics
            }
        }

        /// Flags any inactive fence delimiter that stays visibly sized/opaque or leaves a tall ghost row.
        private static func measureInactiveFenceCollapse(
            snapshot: ScratchpadViewportRenderer.DebugGeometrySnapshot,
            layoutManager: NSLayoutManager,
            storage: NSTextStorage
        ) -> [DogfoodMetricJSON] {
            var visibleFenceCount = 0
            var maxCollapsedFenceHeight: CGFloat = 0

            for (index, line) in snapshot.parsedLines.enumerated() {
                guard case .codeFence = line.kind, snapshot.activeLines?.contains(index) != true else { continue }
                if line.range.length > 0 {
                    let loc = line.range.location
                    let fontSize = (storage.attribute(.font, at: loc, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
                    let alpha = (storage.attribute(.foregroundColor, at: loc, effectiveRange: nil) as? NSColor)?
                        .usingColorSpace(.sRGB)?.alphaComponent ?? 1
                    if fontSize > ScratchpadDogfoodThreshold.inactiveFenceMaxFontSize, alpha > ScratchpadDogfoodThreshold.visibleAlphaFloor {
                        visibleFenceCount += 1
                    }
                }
                if line.fullRange.length > 0 {
                    let glyphRange = layoutManager.glyphRange(forCharacterRange: line.fullRange, actualCharacterRange: nil)
                    if glyphRange.length > 0 {
                        let frag = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
                        maxCollapsedFenceHeight = max(maxCollapsedFenceHeight, frag.height)
                    }
                }
            }

            return [
                .equal("code.inactive_raw_fences_visible", value: visibleFenceCount, expected: 0, detail: "visibleRawFenceLines=\(visibleFenceCount)"),
                .atMost("code.inactive_plain_fence_height", value: maxCollapsedFenceHeight, limit: ScratchpadDogfoodThreshold.inactiveFenceMaxHeight, detail: String(format: "maxFenceH=%.2f", maxCollapsedFenceHeight)),
            ]
        }

        private static func measureCodeCardSpacing(
            cards: [ScratchpadViewportRenderer.DebugCodeCard],
            snapshot: ScratchpadViewportRenderer.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager
        ) -> [DogfoodMetricJSON] {
            var result: [DogfoodMetricJSON] = []
            if let outerGap = minCodeCardOuterGap(cards: cards, snapshot: snapshot, textView: textView, layoutManager: layoutManager) {
                result.append(.atLeast(
                    "code.card_outer_gap",
                    value: outerGap,
                    minimum: ScratchpadDogfoodThreshold.codeCardMinOuterGap,
                    detail: String(format: "minOuterGap=%.2f", outerGap)
                ))
            }
            result.append(contentsOf: measureCodeCardInnerPadding(cards: cards, snapshot: snapshot, textView: textView, layoutManager: layoutManager))
            return result
        }

        /// Computes exact card-to-card and card-to-neighbor-line vertical clearances directly from card line spans
        /// so any card overlapping adjacent prose produces a negative gap and fails immediately.
        private static func minCodeCardOuterGap(
            cards: [ScratchpadViewportRenderer.DebugCodeCard],
            snapshot: ScratchpadViewportRenderer.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager
        ) -> CGFloat? {
            var minGap: CGFloat = .greatestFiniteMagnitude
            for index in 0 ..< max(0, cards.count - 1) {
                minGap = min(minGap, cards[index + 1].rect.minY - cards[index].rect.maxY)
            }
            for card in cards {
                if let prevBounds = neighboringNonCodeLineBounds(
                    startingAt: card.openLine - 1,
                    step: -1,
                    snapshot: snapshot,
                    textView: textView,
                    layoutManager: layoutManager
                ) {
                    minGap = min(minGap, card.rect.minY - prevBounds.bottom)
                }
                if let nextBounds = neighboringNonCodeLineBounds(
                    startingAt: card.endLine + 1,
                    step: 1,
                    snapshot: snapshot,
                    textView: textView,
                    layoutManager: layoutManager
                ) {
                    minGap = min(minGap, nextBounds.top - card.rect.maxY)
                }
            }
            return minGap < .greatestFiniteMagnitude ? minGap : nil
        }

        /// Walks past blank lines to find the nearest prose line, stopping immediately at adjacent code blocks.
        private static func neighboringNonCodeLineBounds(
            startingAt startIndex: Int,
            step: Int,
            snapshot: ScratchpadViewportRenderer.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager
        ) -> (top: CGFloat, bottom: CGFloat, leftX: CGFloat)? {
            var idx = startIndex
            while snapshot.parsedLines.indices.contains(idx) {
                let line = snapshot.parsedLines[idx]
                switch line.kind {
                case .codeFence, .codeBlockLine:
                    return nil
                case .paragraph, .heading, .task, .bullet, .ordered, .blockquote:
                    if line.range.length > 0 {
                        let font = (textView.textStorage?.attribute(.font, at: line.range.location, effectiveRange: nil) as? NSFont)
                            ?? ScratchpadStylePalette.shared.bodyFont
                        return glyphVisualBounds(
                            for: line.range,
                            font: font,
                            layoutManager: layoutManager,
                            origin: textView.textContainerOrigin
                        )
                    }
                }
                idx += step
            }
            return nil
        }

        /// Measures inner padding directly over each card's `visibleSpan`, failing explicitly when a card yields no bounds.
        private static func measureCodeCardInnerPadding(
            cards: [ScratchpadViewportRenderer.DebugCodeCard],
            snapshot: ScratchpadViewportRenderer.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager
        ) -> [DogfoodMetricJSON] {
            let origin = textView.textContainerOrigin
            let codeFont = ScratchpadStylePalette.shared.codeFont
            var minPadX: CGFloat = .greatestFiniteMagnitude
            var minPadY: CGFloat = .greatestFiniteMagnitude
            var maxAsymmetry: CGFloat = 0
            var unmeasuredCards = 0
            var expectedHorizontalMeasure = false

            for card in cards {
                var topY: CGFloat = .greatestFiniteMagnitude
                var bottomY: CGFloat = -.greatestFiniteMagnitude
                var leftX: CGFloat = .greatestFiniteMagnitude
                let spanStart = max(0, card.visibleSpan.startLine)
                let spanEnd = min(snapshot.parsedLines.count - 1, card.visibleSpan.endLine)
                if spanStart <= spanEnd {
                    for lineIndex in spanStart ... spanEnd {
                        let line = snapshot.parsedLines[lineIndex]
                        if line.range.length > 0 {
                            expectedHorizontalMeasure = true
                        }
                        guard let bounds = codeBodyLineBounds(line, layoutManager: layoutManager, origin: origin, codeFont: codeFont) else {
                            continue
                        }
                        topY = min(topY, bounds.top)
                        bottomY = max(bottomY, bounds.bottom)
                        if let x = bounds.leftX {
                            leftX = min(leftX, x)
                        }
                    }
                }
                guard topY < .greatestFiniteMagnitude else {
                    unmeasuredCards += 1
                    continue
                }
                let topPad = topY - card.rect.minY
                let bottomPad = card.rect.maxY - bottomY
                if leftX < .greatestFiniteMagnitude {
                    minPadX = min(minPadX, leftX - card.rect.minX)
                }
                minPadY = min(minPadY, min(topPad, bottomPad))
                maxAsymmetry = max(maxAsymmetry, abs(topPad - bottomPad))
            }
            guard unmeasuredCards == 0, minPadY < .greatestFiniteMagnitude else {
                return [.flag("code.card_inner_bounds_measured", passed: false, detail: "unmeasuredCards=\(unmeasuredCards)")]
            }
            var result: [DogfoodMetricJSON] = []
            if expectedHorizontalMeasure {
                if minPadX < .greatestFiniteMagnitude {
                    result.append(.atLeast("code.card_inner_pad_x", value: minPadX, minimum: ScratchpadDogfoodThreshold.codeCardMinInnerPadX))
                } else {
                    result.append(.flag("code.card_inner_pad_x", passed: false, detail: "Missing horizontal bounds for non-empty code card"))
                }
            }
            result.append(.atLeast("code.card_inner_pad_y", value: minPadY, minimum: ScratchpadDogfoodThreshold.codeCardMinInnerPadY, detail: String(format: "asymmetry=%.2f", maxAsymmetry)))
            result.append(.atMost("code.card_pad_y_asymmetry", value: maxAsymmetry, limit: ScratchpadDogfoodThreshold.codeCardMaxPadYAsymmetry))
            return result
        }

        /// Resolves visual bounds for a code card line, falling back to `extraLineFragmentRect` at EOF.
        private static func codeBodyLineBounds(
            _ line: MarkdownSyntax.LineInfo,
            layoutManager: NSLayoutManager,
            origin: NSPoint,
            codeFont: NSFont
        ) -> (top: CGFloat, bottom: CGFloat, leftX: CGFloat?)? {
            let query = line.range.length > 0 ? line.range : line.fullRange
            if query.length > 0 {
                guard let bounds = glyphVisualBounds(for: query, font: codeFont, layoutManager: layoutManager, origin: origin) else {
                    return nil
                }
                return (bounds.top, bounds.bottom, line.range.length > 0 ? bounds.leftX : nil)
            }
            let extra = layoutManager.extraLineFragmentRect
            guard !extra.isNull, !extra.isEmpty else { return nil }
            let top = origin.y + extra.minY + max(0, extra.height - (codeFont.ascender - codeFont.descender))
            return (top, origin.y + extra.maxY, nil)
        }
    }
#endif
