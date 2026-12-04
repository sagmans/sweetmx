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
                    width: max(1, extra.width - textContainer.lineFragmentPadding * 2),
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
            let topY = baselineY - font.ascender
            let visualH = font.ascender - font.descender
            return NSRect(x: origin.x + loc.x, y: topY, width: max(1, frag.width - loc.x), height: visualH)
        }

        static func caretRect(in textView: ScratchpadTextView, atUTF16 location: Int) -> NSRect? {
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return nil
            }
            layoutManager.ensureLayout(for: textContainer)
            let origin = textView.textContainerOrigin
            let nsText = textView.string as NSString
            let clamped = min(max(0, location), nsText.length)
            let isAtTrailingNewline = nsText.length == 0 || (clamped == nsText.length && nsText.character(at: nsText.length - 1) == MarkdownSyntax.CodeUnit.newline)
            if isAtTrailingNewline {
                let extra = layoutManager.extraLineFragmentRect
                guard !extra.isNull, !extra.isEmpty else { return nil }
                return NSRect(
                    x: origin.x + extra.minX + textContainer.lineFragmentPadding,
                    y: origin.y + extra.minY,
                    width: 2,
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
            let lineH = max(used.height, font.ascender - font.descender)
            let height = min(frag.height, lineH)
            return NSRect(x: caretX, y: origin.y + frag.minY, width: 2, height: height)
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
                return [DogfoodMetricJSON(
                    name: "placeholder.available",
                    passed: false,
                    value: 0,
                    threshold: "== 1",
                    unit: "bool",
                    detail: "Missing placeholder or caret frame"
                )]
            }
            let dx = abs(placeholder.minX - glyph.minX)
            let dy = abs(placeholder.midY - glyph.midY)
            return [
                DogfoodMetricJSON(
                    name: "placeholder.dx",
                    passed: dx <= ScratchpadDogfoodThreshold.placeholderMaxDX,
                    value: Double(dx),
                    threshold: "<= \(ScratchpadDogfoodThreshold.placeholderMaxDX)",
                    unit: "pt",
                    detail: String(format: "placeholder.x=%.2f glyph.x=%.2f", placeholder.minX, glyph.minX)
                ),
                DogfoodMetricJSON(
                    name: "placeholder.dy",
                    passed: dy <= ScratchpadDogfoodThreshold.placeholderMaxDY,
                    value: Double(dy),
                    threshold: "<= \(ScratchpadDogfoodThreshold.placeholderMaxDY)",
                    unit: "pt",
                    detail: String(format: "placeholder.midY=%.2f glyph.midY=%.2f", placeholder.midY, glyph.midY)
                ),
                DogfoodMetricJSON(
                    name: "caret.empty_height",
                    passed: caret.height >= ScratchpadDogfoodThreshold.minCaretHeight,
                    value: Double(caret.height),
                    threshold: ">= \(ScratchpadDogfoodThreshold.minCaretHeight)",
                    unit: "pt",
                    detail: String(format: "caret.h=%.2f", caret.height)
                ),
            ]
        }

        static func measureChromeFit(
            expectBadge: Bool,
            expectClearDone: Bool
        ) -> [DogfoodMetricJSON] {
            let reg = ScratchpadDogfoodFrameRegistry.shared
            var metrics: [DogfoodMetricJSON] = []
            metrics.append(contentsOf: checkBarRow(
                barName: "header",
                barFrame: reg.frame(for: .header),
                itemKeys: expectBadge ? [.headerTitle, .headerBadge, .headerClose] : [.headerTitle, .headerClose],
                registry: reg
            ))
            let footerKeys: [ScratchpadDogfoodFrameKey] = expectClearDone
                ? [.footerTaskHint, .footerBoldHint, .footerCloseHint, .footerClearDone]
                : [.footerTaskHint, .footerBoldHint, .footerCloseHint]
            metrics.append(contentsOf: checkBarRow(
                barName: "footer",
                barFrame: reg.frame(for: .footer),
                itemKeys: footerKeys,
                registry: reg
            ))
            if !expectClearDone {
                let clearHidden = reg.frame(for: .footerClearDone) == nil
                metrics.append(DogfoodMetricJSON(
                    name: "footer.clear_done_hidden",
                    passed: clearHidden,
                    value: clearHidden ? 1 : 0,
                    threshold: "== 1",
                    unit: "bool"
                ))
            }
            return metrics
        }

        private static func checkBarRow(
            barName: String,
            barFrame: CGRect?,
            itemKeys: [ScratchpadDogfoodFrameKey],
            registry: ScratchpadDogfoodFrameRegistry
        ) -> [DogfoodMetricJSON] {
            guard let bar = barFrame, bar.width > 0 else {
                return [DogfoodMetricJSON(
                    name: "\(barName).frame_present",
                    passed: false,
                    value: 0,
                    threshold: "== 1",
                    unit: "bool",
                    detail: "Missing \(barName) frame"
                )]
            }
            var frames: [CGRect] = []
            var missingCount = 0
            for key in itemKeys {
                if let frame = registry.frame(for: key) {
                    frames.append(frame)
                } else {
                    missingCount += 1
                }
            }
            var maxOverflow: CGFloat = 0
            var maxOverlap: CGFloat = 0
            var minWidth: CGFloat = .greatestFiniteMagnitude
            var maxHeight: CGFloat = 0
            for index in frames.indices {
                let frame = frames[index]
                minWidth = min(minWidth, frame.width)
                maxHeight = max(maxHeight, frame.height)
                let leftOverflow = max(0, bar.minX - frame.minX)
                let rightOverflow = max(0, frame.maxX - bar.maxX)
                let topOverflow = max(0, bar.minY - frame.minY)
                let bottomOverflow = max(0, frame.maxY - bar.maxY)
                maxOverflow = max(maxOverflow, leftOverflow, rightOverflow, topOverflow, bottomOverflow)
                if index + 1 < frames.count {
                    let overlap = max(0, frame.maxX - frames[index + 1].minX)
                    maxOverlap = max(maxOverlap, overlap)
                }
            }
            let resolvedMinW = frames.isEmpty ? 0 : minWidth
            var checks = [
                DogfoodMetricJSON(
                    name: "\(barName).items_visible",
                    passed: missingCount == 0,
                    value: Double(frames.count),
                    threshold: "== \(itemKeys.count)",
                    unit: "count",
                    detail: "missing=\(missingCount)"
                ),
                DogfoodMetricJSON(
                    name: "\(barName).overflow",
                    passed: maxOverflow <= ScratchpadDogfoodThreshold.chromeOverlapTolerance,
                    value: Double(maxOverflow),
                    threshold: "<= \(ScratchpadDogfoodThreshold.chromeOverlapTolerance)",
                    unit: "pt",
                    detail: String(format: "barW=%.1f minItemW=%.1f", bar.width, resolvedMinW)
                ),
                DogfoodMetricJSON(
                    name: "\(barName).overlap",
                    passed: maxOverlap <= ScratchpadDogfoodThreshold.chromeOverlapTolerance,
                    value: Double(maxOverlap),
                    threshold: "<= \(ScratchpadDogfoodThreshold.chromeOverlapTolerance)",
                    unit: "pt",
                    detail: String(format: "maxOverlap=%.2f", maxOverlap)
                ),
                DogfoodMetricJSON(
                    name: "\(barName).min_item_width",
                    passed: resolvedMinW >= ScratchpadDogfoodThreshold.minChromeMinWidth,
                    value: Double(resolvedMinW),
                    threshold: ">= \(ScratchpadDogfoodThreshold.minChromeMinWidth)",
                    unit: "pt"
                ),
            ]
            if barName == "footer" {
                checks.append(DogfoodMetricJSON(
                    name: "footer.max_item_height",
                    passed: maxHeight > 0 && maxHeight <= ScratchpadDogfoodThreshold.maxFooterItemHeight,
                    value: Double(maxHeight),
                    threshold: "<= \(ScratchpadDogfoodThreshold.maxFooterItemHeight)",
                    unit: "pt",
                    detail: String(format: "maxH=%.2f", maxHeight)
                ))
            }
            return checks
        }

        // MARK: - Task Checkbox & List Hanging-Indent Metrics

        static func measureTaskCheckboxes(in textView: ScratchpadTextView) -> [DogfoodMetricJSON] {
            withLaidOutSnapshot(in: textView) { layoutManager, snapshot in
                let origin = textView.textContainerOrigin
                let bodyFont = ScratchpadStylePalette.shared.bodyFont
                let targetsByLine = Dictionary(uniqueKeysWithValues: snapshot.checkboxTargets.map { ($0.lineIndex, $0) })
                var offsets: [CGFloat] = []
                var gaps: [CGFloat] = []
                var missingTargets = 0

                for (index, line) in snapshot.parsedLines.enumerated() {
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
                    let opticalCenterY = baselineY - bodyFont.capHeight * 0.5
                    offsets.append(target.boxRect.midY - opticalCenterY)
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
            let maxAbsOffset = offsets.map { abs($0) }.max() ?? 99
            let spread = (offsets.max() ?? 0) - (offsets.min() ?? 0)
            let minGap = gaps.min() ?? 0
            let maxGap = gaps.max() ?? 0
            let gapOK = gaps.isEmpty || (minGap >= ScratchpadDogfoodThreshold.checkboxGapMin && maxGap <= ScratchpadDogfoodThreshold.checkboxGapMax)
            let offsetSummary = offsets.map { String(format: "%.2f", $0) }.joined(separator: ",")
            return [
                DogfoodMetricJSON(name: "checkbox.targets_present", passed: missingTargets == 0 && !offsets.isEmpty, value: Double(offsets.count), threshold: "missing == 0", unit: "count", detail: "missing=\(missingTargets)"),
                DogfoodMetricJSON(name: "checkbox.max_vertical_offset", passed: maxAbsOffset <= ScratchpadDogfoodThreshold.checkboxMaxVerticalOffset, value: Double(maxAbsOffset), threshold: "<= \(ScratchpadDogfoodThreshold.checkboxMaxVerticalOffset)", unit: "pt", detail: "offsets=[\(offsetSummary)]"),
                DogfoodMetricJSON(name: "checkbox.vertical_spread", passed: spread <= ScratchpadDogfoodThreshold.checkboxMaxVerticalSpread, value: Double(spread), threshold: "<= \(ScratchpadDogfoodThreshold.checkboxMaxVerticalSpread)", unit: "pt", detail: "offsets=[\(offsetSummary)]"),
                DogfoodMetricJSON(name: "checkbox.body_gap", passed: gapOK, value: Double(minGap), threshold: "[\(ScratchpadDogfoodThreshold.checkboxGapMin), \(ScratchpadDogfoodThreshold.checkboxGapMax)]", unit: "pt", detail: String(format: "min=%.2f max=%.2f", minGap, maxGap)),
            ]
        }

        static func measureListHangingIndents(in textView: ScratchpadTextView, maxIndentSpaces: Int = ScratchpadTokens.Editor.maxHangingIndentSpaces) -> [DogfoodMetricJSON] {
            withLaidOutSnapshot(in: textView) { layoutManager, snapshot in
                let origin = textView.textContainerOrigin
                var maxDrift: CGFloat = 0
                var wrappedChecked = 0
                var details: [String] = []

                for (index, line) in snapshot.parsedLines.enumerated() {
                    guard let (indentLen, bodyStart) = listBodyStart(for: line.kind),
                          indentLen <= maxIndentSpaces,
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
                                details.append(String(format: "L%d(ind=%d):%.2f", index, indentLen, drift))
                            }
                        }
                        fragIndex += 1
                    }
                }
                return [
                    DogfoodMetricJSON(name: "list.wrapped_lines_measured", passed: wrappedChecked > 0, value: Double(wrappedChecked), threshold: "> 0", unit: "count"),
                    DogfoodMetricJSON(name: "list.hanging_indent_max_drift", passed: wrappedChecked > 0 && maxDrift <= ScratchpadDogfoodThreshold.hangingIndentMaxDrift, value: Double(maxDrift), threshold: "<= \(ScratchpadDogfoodThreshold.hangingIndentMaxDrift)", unit: "pt", detail: details.isEmpty ? "all within threshold" : details.prefix(6).joined(separator: " ")),
                ]
            }
        }

        private static func withLaidOutSnapshot(
            in textView: ScratchpadTextView,
            _ body: (NSLayoutManager, ScratchpadStyler.DebugGeometrySnapshot) -> [DogfoodMetricJSON]
        ) -> [DogfoodMetricJSON] {
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return []
            }
            layoutManager.ensureLayout(for: textContainer)
            return body(layoutManager, textView.debugGeometrySnapshot())
        }

        private static func listBodyStart(for kind: MarkdownSyntax.LineKind) -> (indent: Int, bodyStart: Int)? {
            switch kind {
            case let .task(task):
                (task.indentRange.length, task.bodyRange.location)
            case let .bullet(indentRange, markerRange):
                (indentRange.length, NSMaxRange(markerRange))
            case let .ordered(indentRange, markerRange, _):
                (indentRange.length, NSMaxRange(markerRange))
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
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer,
                  let storage = textView.textStorage
            else { return [] }
            layoutManager.ensureLayout(for: textContainer)
            let snapshot = textView.debugGeometrySnapshot()
            let cards = snapshot.codeBlockRects

            var metrics: [DogfoodMetricJSON] = [
                DogfoodMetricJSON(
                    name: "code.card_count",
                    passed: cards.count == expectedCardCount,
                    value: Double(cards.count),
                    threshold: "== \(expectedCardCount)",
                    unit: "count",
                    detail: "cards=\(cards.count)"
                ),
            ]

            if expectInactiveFencesCollapsed {
                metrics.append(contentsOf: measureInactiveFenceCollapse(
                    snapshot: snapshot,
                    textView: textView,
                    layoutManager: layoutManager,
                    storage: storage
                ))
            }

            if checkOuterClearance, !cards.isEmpty {
                metrics.append(contentsOf: measureCodeCardSpacing(
                    cards: cards,
                    snapshot: snapshot,
                    textView: textView,
                    layoutManager: layoutManager
                ))
            }
            return metrics
        }

        private static func measureInactiveFenceCollapse(
            snapshot: ScratchpadStyler.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager,
            storage: NSTextStorage
        ) -> [DogfoodMetricJSON] {
            let nsText = textView.string as NSString
            var visibleBacktickCount = 0
            var maxPlainFenceHeight: CGFloat = 0

            for (index, line) in snapshot.parsedLines.enumerated() {
                guard case .codeFence = line.kind else { continue }
                if snapshot.activeLines?.contains(index) == true {
                    continue
                }
                let rawLine = nsText.substring(with: line.range).trimmingCharacters(in: .whitespaces)
                let backtickPrefixLen = rawLine.prefix { $0 == "`" }.count
                if backtickPrefixLen > 0, line.range.length > 0 {
                    let tickCharLoc = line.range.location
                    let font = storage.attribute(.font, at: tickCharLoc, effectiveRange: nil) as? NSFont
                    let color = storage.attribute(.foregroundColor, at: tickCharLoc, effectiveRange: nil) as? NSColor
                    let fontSize = font?.pointSize ?? 0
                    let alpha = color?.usingColorSpace(.sRGB)?.alphaComponent ?? 1
                    if fontSize > ScratchpadDogfoodThreshold.inactiveFenceMaxFontSize, alpha > 0.05 {
                        visibleBacktickCount += 1
                    }
                }
                let hasLanguageTag = rawLine.count > backtickPrefixLen
                if !hasLanguageTag, line.fullRange.length > 0 {
                    let glyphRange = layoutManager.glyphRange(forCharacterRange: line.fullRange, actualCharacterRange: nil)
                    if glyphRange.length > 0 {
                        let frag = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
                        maxPlainFenceHeight = max(maxPlainFenceHeight, frag.height)
                    }
                }
            }

            return [
                DogfoodMetricJSON(
                    name: "code.inactive_raw_fences_visible",
                    passed: visibleBacktickCount == 0,
                    value: Double(visibleBacktickCount),
                    threshold: "== 0",
                    unit: "count",
                    detail: "visibleRawFenceLines=\(visibleBacktickCount)"
                ),
                DogfoodMetricJSON(
                    name: "code.inactive_plain_fence_height",
                    passed: maxPlainFenceHeight <= ScratchpadDogfoodThreshold.inactiveFenceMaxHeight,
                    value: Double(maxPlainFenceHeight),
                    threshold: "<= \(ScratchpadDogfoodThreshold.inactiveFenceMaxHeight)",
                    unit: "pt",
                    detail: String(format: "maxPlainFenceH=%.2f", maxPlainFenceHeight)
                ),
            ]
        }

        private static func measureCodeCardSpacing(
            cards: [NSRect],
            snapshot: ScratchpadStyler.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager
        ) -> [DogfoodMetricJSON] {
            var result: [DogfoodMetricJSON] = []
            if let outerGap = minCodeCardOuterGap(cards: cards, snapshot: snapshot, textView: textView, layoutManager: layoutManager) {
                result.append(DogfoodMetricJSON(
                    name: "code.card_outer_gap",
                    passed: outerGap >= ScratchpadDogfoodThreshold.codeCardMinOuterGap,
                    value: Double(outerGap),
                    threshold: ">= \(ScratchpadDogfoodThreshold.codeCardMinOuterGap)",
                    unit: "pt",
                    detail: String(format: "minOuterGap=%.2f", outerGap)
                ))
            }
            let inner = measureCodeCardInnerPadding(cards: cards, snapshot: snapshot, textView: textView, layoutManager: layoutManager)
            result.append(contentsOf: inner)
            return result
        }

        private static func minCodeCardOuterGap(
            cards: [NSRect],
            snapshot: ScratchpadStyler.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager
        ) -> CGFloat? {
            let origin = textView.textContainerOrigin
            var minGap: CGFloat = .greatestFiniteMagnitude
            for index in 0 ..< max(0, cards.count - 1) {
                minGap = min(minGap, cards[index + 1].minY - cards[index].maxY)
            }
            for (index, line) in snapshot.parsedLines.enumerated() where !isCodeKind(line.kind) && line.range.length > 0 {
                guard let bounds = lineVisualVerticalBounds(line, textView: textView, layoutManager: layoutManager, origin: origin) else {
                    continue
                }
                let nextIsCode = index + 1 < snapshot.parsedLines.count && isCodeKind(snapshot.parsedLines[index + 1].kind)
                let prevIsCode = index > 0 && isCodeKind(snapshot.parsedLines[index - 1].kind)
                if nextIsCode, let below = cards.first(where: { $0.minY >= bounds.top }) {
                    minGap = min(minGap, below.minY - bounds.bottom)
                }
                if prevIsCode, let above = cards.last(where: { $0.maxY <= bounds.bottom }) {
                    minGap = min(minGap, bounds.top - above.maxY)
                }
            }
            return minGap < .greatestFiniteMagnitude ? minGap : nil
        }

        private static func lineVisualVerticalBounds(
            _ line: MarkdownSyntax.LineInfo,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager,
            origin: NSPoint
        ) -> (top: CGFloat, bottom: CGFloat)? {
            let font = (textView.textStorage?.attribute(.font, at: line.range.location, effectiveRange: nil) as? NSFont)
                ?? ScratchpadStylePalette.shared.bodyFont
            guard let bounds = glyphVisualBounds(for: line.range, font: font, layoutManager: layoutManager, origin: origin) else {
                return nil
            }
            return (bounds.top, bounds.bottom)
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
            let top = origin.y + firstFrag.minY + firstLoc.y - font.ascender
            let bottom = origin.y + lastFrag.minY + lastLoc.y - font.descender
            return (top, bottom, origin.x + firstLoc.x)
        }

        private static func measureCodeCardInnerPadding(
            cards: [NSRect],
            snapshot: ScratchpadStyler.DebugGeometrySnapshot,
            textView: ScratchpadTextView,
            layoutManager: NSLayoutManager
        ) -> [DogfoodMetricJSON] {
            let origin = textView.textContainerOrigin
            let codeFont = ScratchpadStylePalette.shared.codeFont
            var minPadX: CGFloat = .greatestFiniteMagnitude
            var minPadY: CGFloat = .greatestFiniteMagnitude
            var maxAsymmetry: CGFloat = 0

            for card in cards {
                var topY: CGFloat = .greatestFiniteMagnitude
                var bottomY: CGFloat = -.greatestFiniteMagnitude
                var leftX: CGFloat = .greatestFiniteMagnitude
                for line in snapshot.parsedLines where isCodeBodyKind(line.kind) {
                    guard let bounds = codeBodyLineBounds(line, layoutManager: layoutManager, origin: origin, codeFont: codeFont) else {
                        continue
                    }
                    let midY = (bounds.top + bounds.bottom) * 0.5
                    guard midY >= card.minY, midY <= card.maxY else { continue }
                    topY = min(topY, bounds.top)
                    bottomY = max(bottomY, bounds.bottom)
                    if let x = bounds.leftX {
                        leftX = min(leftX, x)
                    }
                }
                guard topY < .greatestFiniteMagnitude else { continue }
                let topPad = topY - card.minY
                let bottomPad = card.maxY - bottomY
                minPadX = min(minPadX, leftX - card.minX)
                minPadY = min(minPadY, min(topPad, bottomPad))
                maxAsymmetry = max(maxAsymmetry, abs(topPad - bottomPad))
            }
            var result: [DogfoodMetricJSON] = []
            if minPadX < .greatestFiniteMagnitude {
                result.append(DogfoodMetricJSON(name: "code.card_inner_pad_x", passed: minPadX >= ScratchpadDogfoodThreshold.codeCardMinInnerPadX, value: Double(minPadX), threshold: ">= \(ScratchpadDogfoodThreshold.codeCardMinInnerPadX)", unit: "pt"))
            }
            if minPadY < .greatestFiniteMagnitude {
                result.append(DogfoodMetricJSON(name: "code.card_inner_pad_y", passed: minPadY >= ScratchpadDogfoodThreshold.codeCardMinInnerPadY, value: Double(minPadY), threshold: ">= \(ScratchpadDogfoodThreshold.codeCardMinInnerPadY)", unit: "pt", detail: String(format: "asymmetry=%.2f", maxAsymmetry)))
                result.append(DogfoodMetricJSON(name: "code.card_pad_y_asymmetry", passed: maxAsymmetry <= ScratchpadDogfoodThreshold.codeCardMaxPadYAsymmetry, value: Double(maxAsymmetry), threshold: "<= \(ScratchpadDogfoodThreshold.codeCardMaxPadYAsymmetry)", unit: "pt"))
            }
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

        private static func isCodeKind(_ kind: MarkdownSyntax.LineKind) -> Bool {
            switch kind {
            case .codeFence, .codeBlockLine: true
            default: false
            }
        }

        private static func isCodeBodyKind(_ kind: MarkdownSyntax.LineKind) -> Bool {
            if case .codeBlockLine = kind {
                return true
            }
            return false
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
                let gapOK = minGap >= ScratchpadDogfoodThreshold.blockquoteGapMin && maxGap <= ScratchpadDogfoodThreshold.blockquoteGapMax
                return [
                    DogfoodMetricJSON(name: "blockquote.continuous_bar_count", passed: bars.count == expectedGroups, value: Double(bars.count), threshold: "== \(expectedGroups)", unit: "count", detail: "bars=\(bars.count) expectedGroups=\(expectedGroups)"),
                    DogfoodMetricJSON(name: "blockquote.bar_to_text_gap", passed: minGap < .greatestFiniteMagnitude && gapOK, value: Double(minGap < .greatestFiniteMagnitude ? minGap : 0), threshold: "[\(ScratchpadDogfoodThreshold.blockquoteGapMin), \(ScratchpadDogfoodThreshold.blockquoteGapMax)]", unit: "pt", detail: String(format: "min=%.2f max=%.2f", minGap, maxGap)),
                    DogfoodMetricJSON(name: "blockquote.min_line_height_diff", passed: maxLineHeightDiff <= ScratchpadDogfoodThreshold.blockquoteLineHeightMaxDiff, value: Double(maxLineHeightDiff), threshold: "<= \(ScratchpadDogfoodThreshold.blockquoteLineHeightMaxDiff)", unit: "pt"),
                ]
            }
        }

        static func measureLinkPhantomGap(
            in textView: ScratchpadTextView,
            labelText: String,
            followingWord: String
        ) -> DogfoodMetricJSON {
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return DogfoodMetricJSON(name: "link.phantom_gap", passed: false, value: 99, threshold: "<= 0.5", unit: "pt")
            }
            layoutManager.ensureLayout(for: textContainer)
            let nsText = textView.string as NSString
            let labelRange = nsText.range(of: labelText)
            let nextRange = nsText.range(of: followingWord)
            guard labelRange.location != NSNotFound, nextRange.location != NSNotFound else {
                return DogfoodMetricJSON(name: "link.phantom_gap", passed: false, value: 99, threshold: "<= 0.5", unit: "pt", detail: "tokens not found")
            }
            let labelGlyphs = layoutManager.glyphRange(forCharacterRange: labelRange, actualCharacterRange: nil)
            let nextGlyphs = layoutManager.glyphRange(forCharacterRange: nextRange, actualCharacterRange: nil)
            let labelRect = layoutManager.boundingRect(forGlyphRange: labelGlyphs, in: textContainer)
            let nextRect = layoutManager.boundingRect(forGlyphRange: nextGlyphs, in: textContainer)
            let spaceWidth = (" " as NSString).size(withAttributes: [.font: ScratchpadStylePalette.shared.bodyFont]).width
            let actualGap = nextRect.minX - labelRect.maxX
            let extraPhantom = actualGap - spaceWidth
            return DogfoodMetricJSON(
                name: "link.phantom_extra_width",
                passed: abs(extraPhantom) <= ScratchpadDogfoodThreshold.linkPhantomMaxExtraWidth,
                value: Double(extraPhantom),
                threshold: "<= \(ScratchpadDogfoodThreshold.linkPhantomMaxExtraWidth)",
                unit: "pt",
                detail: String(format: "actualGap=%.2f normalSpace=%.2f", actualGap, spaceWidth)
            )
        }

        static func attributeFingerprint(of textView: ScratchpadTextView) -> String {
            guard let storage = textView.textStorage else { return "" }
            var parts: [String] = []
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, range, _ in
                let font = attrs[.font] as? NSFont
                let fontDesc = font.map { String(format: "%@:%.2f", $0.fontName, $0.pointSize) } ?? "nil"
                let link = (attrs[.link] as? URL)?.absoluteString ?? ""
                let strike = (attrs[.strikethroughStyle] as? Int) ?? 0
                let pStyle = attrs[.paragraphStyle] as? NSParagraphStyle
                let headIndent = pStyle.map { String(format: "%.2f", $0.headIndent) } ?? "0"
                let spaceBefore = pStyle.map { String(format: "%.2f", $0.paragraphSpacingBefore) } ?? "0"
                parts.append("\(range.location)+\(range.length)|\(fontDesc)|\(link)|\(strike)|\(headIndent)|\(spaceBefore)")
            }
            return parts.joined(separator: "\n")
        }
    }
#endif
