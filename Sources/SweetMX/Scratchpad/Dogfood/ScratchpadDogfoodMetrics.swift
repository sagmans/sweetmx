// Quantitative AppKit / TextKit 1 geometry, typography, alignment, and chrome measurement engine.
//
// Reads live layout rects directly from `ScratchpadTextView`'s `NSLayoutManager`, `NSTextStorage`,
// and `ScratchpadDogfoodFrameRegistry` so every metric reflects real rendered geometry.

#if DEBUG
    import AppKit
    import Foundation

    /// Pure geometry queries producing pass/fail `DogfoodMetricJSON` entries from live Scratchpad views.
    enum ScratchpadDogfoodMetrics {
        // MARK: - Coordinate & Layout Helpers

        static func panelTopLeftRect(
            fromTextViewRect rect: NSRect,
            in textView: ScratchpadTextView,
            panel: NSWindow
        ) -> CGRect {
            let inWindow = textView.convert(rect, to: nil)
            let contentHeight = panel.contentView?.bounds.height ?? panel.frame.height
            return CGRect(
                x: inWindow.minX,
                y: contentHeight - inWindow.maxY,
                width: inWindow.width,
                height: inWindow.height
            )
        }

        static func firstLineVisualTextRect(in textView: ScratchpadTextView, atUTF16 location: Int) -> NSRect? {
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return nil
            }
            layoutManager.ensureLayout(for: textContainer)
            let origin = textView.textContainerOrigin
            let nsText = textView.string as NSString
            if nsText.length == 0 {
                let extra = layoutManager.extraLineFragmentRect
                guard !extra.isNull, !extra.isEmpty else { return nil }
                return NSRect(
                    x: origin.x + extra.minX + textContainer.lineFragmentPadding,
                    y: origin.y + extra.minY,
                    width: max(1, extra.width - textContainer.lineFragmentPadding * ScratchpadTokens.Editor.pairFactor),
                    height: extra.height
                )
            }
            let safeLoc = min(max(0, location), max(0, nsText.length - 1))
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: safeLoc)
            let frag = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let loc = layoutManager.location(forGlyphAt: glyphIndex)
            let font = (textView.textStorage?.attribute(.font, at: safeLoc, effectiveRange: nil) as? NSFont)
                ?? ScratchpadStylePalette.shared.bodyFont
            let baselineY = origin.y + frag.minY + loc.y
            return NSRect(
                x: origin.x + loc.x,
                y: baselineY - font.ascender,
                width: max(1, frag.width - loc.x),
                height: font.ascender - font.descender
            )
        }

        static func caretRect(in textView: ScratchpadTextView, atUTF16 location: Int) -> NSRect? {
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return nil
            }
            layoutManager.ensureLayout(for: textContainer)
            let origin = textView.textContainerOrigin
            let nsText = textView.string as NSString
            let clamped = min(max(0, location), nsText.length)
            let caretW = ScratchpadDogfoodThreshold.caretWidth
            let isAtTrailingNewline = nsText.length == 0
                || (clamped == nsText.length && nsText.character(at: nsText.length - 1) == MarkdownSyntax.CodeUnit.newline)
            if isAtTrailingNewline {
                let extra = layoutManager.extraLineFragmentRect
                guard !extra.isNull, !extra.isEmpty else { return nil }
                return NSRect(
                    x: origin.x + extra.minX + textContainer.lineFragmentPadding,
                    y: origin.y + extra.minY,
                    width: caretW,
                    height: extra.height
                )
            }
            let probeLoc = clamped < nsText.length ? clamped : clamped - 1
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: probeLoc)
            let frag = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let loc = layoutManager.location(forGlyphAt: glyphIndex)
            let caretX = clamped < nsText.length ? (origin.x + loc.x) : (origin.x + used.maxX)
            let font = (textView.textStorage?.attribute(.font, at: probeLoc, effectiveRange: nil) as? NSFont)
                ?? ScratchpadStylePalette.shared.bodyFont
            let height = min(frag.height, max(used.height, font.ascender - font.descender))
            return NSRect(x: caretX, y: origin.y + frag.minY, width: caretW, height: height)
        }

        // MARK: - Placeholder & Chrome Metrics

        static func measurePlaceholderVsFirstLine(
            placeholderFrame: CGRect?,
            firstTypedGlyphPanelRect: CGRect?,
            emptyCaretPanelRect: CGRect?
        ) -> [DogfoodMetricJSON] {
            guard let placeholder = placeholderFrame,
                  let glyph = firstTypedGlyphPanelRect,
                  let caret = emptyCaretPanelRect
            else {
                return [.flag("placeholder.available", passed: false, detail: "Missing placeholder or caret frame")]
            }
            let dx = abs(placeholder.minX - glyph.minX)
            let dy = abs(placeholder.midY - glyph.midY)
            return [
                .atMost(
                    "placeholder.dx",
                    value: dx,
                    limit: ScratchpadDogfoodThreshold.placeholderMaxDX,
                    detail: String(format: "placeholder.x=%.2f glyph.x=%.2f", placeholder.minX, glyph.minX)
                ),
                .atMost(
                    "placeholder.dy",
                    value: dy,
                    limit: ScratchpadDogfoodThreshold.placeholderMaxDY,
                    detail: String(format: "placeholder.midY=%.2f glyph.midY=%.2f", placeholder.midY, glyph.midY)
                ),
                .atLeast(
                    "caret.empty_height",
                    value: caret.height,
                    minimum: ScratchpadDogfoodThreshold.minCaretHeight,
                    detail: String(format: "caret.h=%.2f", caret.height)
                ),
            ]
        }

        static func measureChromeFit(
            expectBadge: Bool,
            expectClearDone: Bool
        ) -> [DogfoodMetricJSON] {
            let reg = ScratchpadDogfoodFrameRegistry.shared
            let ids = ScratchpadTokens.Identifier.self
            var metrics = checkBarRow(
                barName: "header",
                barFrame: reg.frame(for: ids.header),
                itemIDs: expectBadge ? [ids.headerTitle, ids.headerBadge, ids.headerClose] : [ids.headerTitle, ids.headerClose],
                registry: reg
            )
            let footerIDs = expectClearDone
                ? [ids.footerTaskHint, ids.footerBoldHint, ids.footerCloseHint, ids.clearDone]
                : [ids.footerTaskHint, ids.footerBoldHint, ids.footerCloseHint]
            metrics.append(contentsOf: checkBarRow(
                barName: "footer",
                barFrame: reg.frame(for: ids.footer),
                itemIDs: footerIDs,
                maxItemHeight: ScratchpadDogfoodThreshold.maxFooterItemHeight,
                registry: reg
            ))
            if !expectClearDone {
                metrics.append(.flag("footer.clear_done_hidden", passed: reg.frame(for: ids.clearDone) == nil))
            }
            return metrics
        }

        private static func checkBarRow(
            barName: String,
            barFrame: CGRect?,
            itemIDs: [String],
            maxItemHeight: CGFloat? = nil,
            registry: ScratchpadDogfoodFrameRegistry
        ) -> [DogfoodMetricJSON] {
            guard let bar = barFrame, bar.width > 0 else {
                return [.flag("\(barName).frame_present", passed: false, detail: "Missing \(barName) frame")]
            }
            let frames = itemIDs.compactMap { registry.frame(for: $0) }
            let missingCount = itemIDs.count - frames.count
            let stats = measureRowBounds(frames: frames, inside: bar)
            var checks: [DogfoodMetricJSON] = [
                .equal("\(barName).items_visible", value: frames.count, expected: itemIDs.count, detail: "missing=\(missingCount)"),
                .atMost(
                    "\(barName).overflow",
                    value: stats.maxOverflow,
                    limit: ScratchpadDogfoodThreshold.chromeOverlapTolerance,
                    detail: String(format: "barW=%.1f minItemW=%.1f", bar.width, stats.minWidth)
                ),
                .atMost(
                    "\(barName).overlap",
                    value: stats.maxOverlap,
                    limit: ScratchpadDogfoodThreshold.chromeOverlapTolerance,
                    detail: String(format: "maxOverlap=%.2f", stats.maxOverlap)
                ),
                .atLeast("\(barName).min_item_width", value: stats.minWidth, minimum: ScratchpadDogfoodThreshold.minChromeMinWidth),
            ]
            if let maxAllowedHeight = maxItemHeight {
                checks.append(.atMost(
                    "\(barName).max_item_height",
                    value: stats.maxHeight,
                    limit: maxAllowedHeight,
                    passed: stats.maxHeight > 0 && stats.maxHeight <= maxAllowedHeight,
                    detail: String(format: "maxH=%.2f", stats.maxHeight)
                ))
            }
            return checks
        }

        private static func measureRowBounds(
            frames: [CGRect],
            inside bar: CGRect
        ) -> (maxOverflow: CGFloat, maxOverlap: CGFloat, minWidth: CGFloat, maxHeight: CGFloat) {
            var maxOverflow: CGFloat = 0
            var maxOverlap: CGFloat = 0
            var minWidth: CGFloat = .greatestFiniteMagnitude
            var maxHeight: CGFloat = 0
            for index in frames.indices {
                let frame = frames[index]
                minWidth = min(minWidth, frame.width)
                maxHeight = max(maxHeight, frame.height)
                maxOverflow = max(
                    maxOverflow,
                    max(0, bar.minX - frame.minX),
                    max(0, frame.maxX - bar.maxX),
                    max(0, bar.minY - frame.minY),
                    max(0, frame.maxY - bar.maxY)
                )
                if index + 1 < frames.count {
                    maxOverlap = max(maxOverlap, max(0, frame.maxX - frames[index + 1].minX))
                }
            }
            return (maxOverflow, maxOverlap, frames.isEmpty ? 0 : minWidth, maxHeight)
        }

        // MARK: - Task Checkbox & List Hanging-Indent Metrics

        static func measureTaskCheckboxes(in textView: ScratchpadTextView) -> [DogfoodMetricJSON] {
            withLaidOutSnapshot(in: textView) { layoutManager, snapshot in
                guard let visibleRange = snapshot.visibleLineRange else {
                    return [.flag("checkbox.visible_range_present", passed: false, detail: "Missing visibleLineRange")]
                }
                let origin = textView.textContainerOrigin
                let bodyFont = ScratchpadStylePalette.shared.bodyFont
                let half = ScratchpadTokens.Editor.halfFactor
                let targetsByLine = Dictionary(uniqueKeysWithValues: snapshot.checkboxTargets.map { ($0.lineIndex, $0) })
                var offsets: [CGFloat] = []
                var gaps: [CGFloat] = []
                var missingTargets = 0

                for index in visibleRange where snapshot.parsedLines.indices.contains(index) {
                    let line = snapshot.parsedLines[index]
                    guard case let .task(task) = line.kind else { continue }
                    guard let target = targetsByLine[index] else {
                        missingTargets += 1
                        continue
                    }
                    let probeChar = task.bodyRange.length > 0 ? task.bodyRange.location : max(task.markerRange.location, NSMaxRange(task.markerRange) - 1)
                    let glyphIdx = layoutManager.glyphIndexForCharacter(at: probeChar)
                    let frag = layoutManager.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
                    let loc = layoutManager.location(forGlyphAt: glyphIdx)
                    let baselineY = origin.y + frag.minY + loc.y
                    offsets.append(target.boxRect.midY - (baselineY - bodyFont.capHeight * half))
                    if task.bodyRange.length > 0 {
                        gaps.append((origin.x + loc.x) - target.boxRect.maxX)
                    }
                }
                return summarizeCheckboxMetrics(offsets: offsets, gaps: gaps, missingTargets: missingTargets)
            }
        }

        private static func summarizeCheckboxMetrics(
            offsets: [CGFloat],
            gaps: [CGFloat],
            missingTargets: Int
        ) -> [DogfoodMetricJSON] {
            let maxAbsOffset = offsets.map { abs($0) }.max() ?? ScratchpadDogfoodThreshold.sentinelFailureValue
            let spread = (offsets.max() ?? 0) - (offsets.min() ?? 0)
            let minGap = gaps.min() ?? 0
            let maxGap = gaps.max() ?? 0
            let gapOK = gaps.isEmpty || (minGap >= ScratchpadDogfoodThreshold.checkboxGapMin && maxGap <= ScratchpadDogfoodThreshold.checkboxGapMax)
            let offsetSummary = offsets.map { String(format: "%.2f", $0) }.joined(separator: ",")
            return [
                DogfoodMetricJSON(
                    name: "checkbox.targets_present",
                    passed: missingTargets == 0 && !offsets.isEmpty,
                    value: Double(offsets.count),
                    threshold: "missing == 0",
                    unit: "count",
                    detail: "missing=\(missingTargets)"
                ),
                .atMost("checkbox.max_vertical_offset", value: maxAbsOffset, limit: ScratchpadDogfoodThreshold.checkboxMaxVerticalOffset, detail: "offsets=[\(offsetSummary)]"),
                .atMost("checkbox.vertical_spread", value: spread, limit: ScratchpadDogfoodThreshold.checkboxMaxVerticalSpread, detail: "offsets=[\(offsetSummary)]"),
                .inRange("checkbox.body_gap", value: minGap, min: ScratchpadDogfoodThreshold.checkboxGapMin, max: ScratchpadDogfoodThreshold.checkboxGapMax, passed: gapOK, detail: String(format: "min=%.2f max=%.2f", minGap, maxGap)),
            ]
        }

        static func measureListHangingIndents(in textView: ScratchpadTextView, maxIndentSpaces: Int = ScratchpadTokens.Editor.maxHangingIndentSpaces) -> [DogfoodMetricJSON] {
            withLaidOutSnapshot(in: textView) { layoutManager, snapshot in
                let origin = textView.textContainerOrigin
                let nsText = textView.string as NSString
                var maxDrift: CGFloat = 0
                var wrappedChecked = 0
                var details: [String] = []

                for (index, line) in snapshot.parsedLines.enumerated() {
                    guard let (indentRange, bodyStart) = listBodyStart(for: line.kind) else { continue }
                    let visualIndent = MarkdownSyntax.visualIndentWidth(in: nsText, range: indentRange)
                    guard visualIndent <= maxIndentSpaces,
                          bodyStart < NSMaxRange(line.range)
                    else { continue }
                    let lineGlyphRange = layoutManager.glyphRange(forCharacterRange: line.range, actualCharacterRange: nil)
                    let bodyGlyphIdx = layoutManager.glyphIndexForCharacter(at: bodyStart)
                    let firstBodyX = origin.x + layoutManager.location(forGlyphAt: bodyGlyphIdx).x
                    var fragIndex = 0
                    layoutManager.enumerateLineFragments(forGlyphRange: lineGlyphRange) { _, _, _, fragGlyphRange, _ in
                        if fragIndex >= 1, fragGlyphRange.length > 0 {
                            let wrappedX = origin.x + layoutManager.location(forGlyphAt: fragGlyphRange.location).x
                            let drift = abs(wrappedX - firstBodyX)
                            wrappedChecked += 1
                            maxDrift = max(maxDrift, drift)
                            if drift > ScratchpadDogfoodThreshold.hangingIndentMaxDrift {
                                details.append(String(format: "L%d(ind=%d):%.2f", index, visualIndent, drift))
                            }
                        }
                        fragIndex += 1
                    }
                }
                return [
                    DogfoodMetricJSON(name: "list.wrapped_lines_measured", passed: wrappedChecked > 0, value: Double(wrappedChecked), threshold: "> 0", unit: "count"),
                    .atMost(
                        "list.hanging_indent_max_drift",
                        value: maxDrift,
                        limit: ScratchpadDogfoodThreshold.hangingIndentMaxDrift,
                        passed: wrappedChecked > 0 && maxDrift <= ScratchpadDogfoodThreshold.hangingIndentMaxDrift,
                        detail: details.isEmpty ? "all within threshold" : details.prefix(6).joined(separator: " ")
                    ),
                ]
            }
        }

        private static func withLaidOutSnapshot(
            in textView: ScratchpadTextView,
            _ body: (NSLayoutManager, ScratchpadViewportRenderer.DebugGeometrySnapshot) -> [DogfoodMetricJSON]
        ) -> [DogfoodMetricJSON] {
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return []
            }
            layoutManager.ensureLayout(for: textContainer)
            return body(layoutManager, textView.debugGeometrySnapshot())
        }

        private static func listBodyStart(for kind: MarkdownSyntax.LineKind) -> (indentRange: NSRange, bodyStart: Int)? {
            switch kind {
            case let .task(task):
                (task.indentRange, task.bodyRange.location)
            case let .bullet(indentRange, markerRange, _):
                (indentRange, NSMaxRange(markerRange))
            case let .ordered(indentRange, markerRange, _):
                (indentRange, NSMaxRange(markerRange))
            case .paragraph, .heading, .blockquote, .codeFence, .codeBlockLine:
                nil
            }
        }

        // MARK: - Fenced Code Block Metrics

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

        private static func glyphVisualBounds(
            for range: NSRange,
            font: NSFont,
            layoutManager: NSLayoutManager,
            origin: NSPoint
        ) -> (top: CGFloat, bottom: CGFloat, leftX: CGFloat)? {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return nil }
            let firstGlyph = glyphRange.location
            let lastGlyph = NSMaxRange(glyphRange) - 1
            let firstFrag = layoutManager.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: nil)
            let lastFrag = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
            let firstLoc = layoutManager.location(forGlyphAt: firstGlyph)
            let lastLoc = layoutManager.location(forGlyphAt: lastGlyph)
            return (
                origin.y + firstFrag.minY + firstLoc.y - font.ascender,
                origin.y + lastFrag.minY + lastLoc.y - font.descender,
                origin.x + firstLoc.x
            )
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

        // MARK: - Blockquote, Heading, Link & Incremental Parity Metrics

        static func measureBlockquotes(in textView: ScratchpadTextView, expectedGroups: Int) -> [DogfoodMetricJSON] {
            withLaidOutSnapshot(in: textView) { layoutManager, snapshot in
                let origin = textView.textContainerOrigin
                let bars = snapshot.blockquoteBarRects
                var minGap: CGFloat = .greatestFiniteMagnitude
                var maxGap: CGFloat = -.greatestFiniteMagnitude
                var maxLineHeightDiff: CGFloat = 0
                let expectedLineHeight = ScratchpadStylePalette.shared.bodyParagraph.minimumLineHeight

                for line in snapshot.parsedLines {
                    guard case let .blockquote(markerRange) = line.kind else { continue }
                    let bodyStart = NSMaxRange(markerRange)
                    guard bodyStart < NSMaxRange(line.range) else { continue }
                    let glyphIdx = layoutManager.glyphIndexForCharacter(at: bodyStart)
                    let loc = layoutManager.location(forGlyphAt: glyphIdx)
                    let frag = layoutManager.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
                    let bodyX = origin.x + loc.x
                    if let bar = bars.first(where: { $0.minY <= origin.y + frag.midY && $0.maxY >= origin.y + frag.minY }) {
                        let gap = bodyX - bar.maxX
                        minGap = min(minGap, gap)
                        maxGap = max(maxGap, gap)
                    }
                    let style = textView.textStorage?.attribute(.paragraphStyle, at: line.range.location, effectiveRange: nil) as? NSParagraphStyle
                    maxLineHeightDiff = max(maxLineHeightDiff, abs((style?.minimumLineHeight ?? 0) - expectedLineHeight))
                }
                let hasGap = minGap < .greatestFiniteMagnitude
                let gapOK = hasGap && minGap >= ScratchpadDogfoodThreshold.blockquoteGapMin && maxGap <= ScratchpadDogfoodThreshold.blockquoteGapMax
                return [
                    .equal("blockquote.continuous_bar_count", value: bars.count, expected: expectedGroups, detail: "bars=\(bars.count) expectedGroups=\(expectedGroups)"),
                    .inRange("blockquote.bar_to_text_gap", value: hasGap ? minGap : 0, min: ScratchpadDogfoodThreshold.blockquoteGapMin, max: ScratchpadDogfoodThreshold.blockquoteGapMax, passed: gapOK, detail: String(format: "min=%.2f max=%.2f", minGap, maxGap)),
                    .atMost("blockquote.min_line_height_diff", value: maxLineHeightDiff, limit: ScratchpadDogfoodThreshold.blockquoteLineHeightMaxDiff),
                ]
            }
        }

        static func measureLinkPhantomGap(
            in textView: ScratchpadTextView,
            labelText: String,
            followingWord: String
        ) -> DogfoodMetricJSON {
            let limit = ScratchpadDogfoodThreshold.linkPhantomMaxExtraWidth
            let sentinel = ScratchpadDogfoodThreshold.sentinelFailureValue
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return .atMost("link.phantom_gap", value: sentinel, limit: limit, passed: false)
            }
            layoutManager.ensureLayout(for: textContainer)
            let nsText = textView.string as NSString
            let labelRange = nsText.range(of: labelText)
            let nextRange = nsText.range(of: followingWord)
            guard labelRange.location != NSNotFound, nextRange.location != NSNotFound else {
                return .atMost("link.phantom_gap", value: sentinel, limit: limit, passed: false, detail: "tokens not found")
            }
            let labelGlyphs = layoutManager.glyphRange(forCharacterRange: labelRange, actualCharacterRange: nil)
            let nextGlyphs = layoutManager.glyphRange(forCharacterRange: nextRange, actualCharacterRange: nil)
            let labelRect = layoutManager.boundingRect(forGlyphRange: labelGlyphs, in: textContainer)
            let nextRect = layoutManager.boundingRect(forGlyphRange: nextGlyphs, in: textContainer)
            let spaceWidth = (" " as NSString).size(withAttributes: [.font: ScratchpadStylePalette.shared.bodyFont]).width
            let actualGap = nextRect.minX - labelRect.maxX
            let extraPhantom = actualGap - spaceWidth
            return .atMost(
                "link.phantom_extra_width",
                value: extraPhantom,
                limit: limit,
                passed: abs(extraPhantom) <= limit,
                detail: String(format: "actualGap=%.2f normalSpace=%.2f", actualGap, spaceWidth)
            )
        }

        static func attributeFingerprint(of textView: ScratchpadTextView) -> String {
            guard let storage = textView.textStorage else { return "" }
            var parts: [String] = []
            textView.effectiveAppearance.performAsCurrentDrawingAppearance {
                storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, range, _ in
                    let font = attrs[.font] as? NSFont
                    let fontDesc = font.map { String(format: "%@:%.2f", $0.fontName, $0.pointSize) } ?? "nil"
                    let colorDesc = resolvedSRGBDescription(attrs[.foregroundColor] as? NSColor)
                    let link = (attrs[.link] as? URL)?.absoluteString ?? ""
                    let strike = (attrs[.strikethroughStyle] as? Int) ?? 0
                    let pDesc = paragraphStyleDescription(attrs[.paragraphStyle] as? NSParagraphStyle)
                    parts.append("\(range.location)+\(range.length)|\(fontDesc)|\(colorDesc)|\(link)|\(strike)|\(pDesc)")
                }
            }
            return parts.joined(separator: "\n")
        }

        private static func resolvedSRGBDescription(_ color: NSColor?) -> String {
            guard let rgb = color?.usingColorSpace(.sRGB) else { return "nil" }
            return String(format: "%.2f,%.2f,%.2f,%.2f", rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent)
        }

        private static func paragraphStyleDescription(_ style: NSParagraphStyle?) -> String {
            guard let style else { return "nil" }
            return String(
                format: "%.2f/%.2f/%.2f/%.2f/%.2f/%.2f",
                style.firstLineHeadIndent,
                style.headIndent,
                style.paragraphSpacingBefore,
                style.paragraphSpacing,
                style.minimumLineHeight,
                style.maximumLineHeight
            )
        }
    }
#endif
