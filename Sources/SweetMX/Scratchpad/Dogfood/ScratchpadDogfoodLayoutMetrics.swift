// Quantitative placeholder, chrome-fit, checkbox, hanging-indent, blockquote, and link metrics.
//
// Extends `ScratchpadDogfoodMetrics` with layout and typography assertions executed across Groups A,
// B, C, E, and F so visual regressions in alignment, spacing, and link collapse fail deterministically.

#if DEBUG
    import AppKit
    import Foundation

    extension ScratchpadDogfoodMetrics {
        // MARK: - Placeholder & Chrome Metrics

        /// Verifies the empty placeholder sits flush with the live TextKit first line and full-height caret.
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

        /// Verifies header and footer chrome items stay visible without overflow, overlap, or keycap wrap.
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

        /// Checks a horizontal chrome bar; callers must list `itemIDs` strictly left-to-right for overlap math.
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

        /// Measures overflow outside `bar` and adjacent horizontal overlap assuming left-to-right order.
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

        /// Verifies visible checkboxes sit optically centered on cap-height with consistent body spacing.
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

        /// Aggregates optical offset, vertical spread, and checkbox-to-body gap; empty sets fail via sentinel.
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

        /// Verifies wrapped continuation lines of tasks, bullets, and ordered lists align under line-1 body text.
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

        /// Extracts indentation range and body start offset for list kinds supporting hanging indents.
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

        // MARK: - Blockquote & Link Metrics

        /// Verifies contiguous blockquote groups draw one unbroken accent bar with balanced text clearance.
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

        /// Verifies collapsed long Markdown link URLs introduce negligible extra horizontal space after the label.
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
    }
#endif
