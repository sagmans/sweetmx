// Core TextKit 1 coordinate, glyph, contrast-zone, and attribute-parity probes for Scratchpad dogfooding.
//
// Reads live layout rects directly from `ScratchpadTextView`'s `NSLayoutManager` and `NSTextStorage`
// so layout metrics (`ScratchpadDogfoodLayoutMetrics.swift`), code-card metrics
// (`ScratchpadDogfoodCodeMetrics.swift`), and contrast sampling share one coordinate source of truth.

#if DEBUG
    import AppKit
    import Foundation

    /// Pure geometry and parity queries producing pass/fail metrics from live Scratchpad views.
    enum ScratchpadDogfoodMetrics {
        // MARK: - Coordinate & Layout Probes

        /// Converts a rect in `textView` coordinates into top-left `panel` coordinates for Retina captures.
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

        /// Measures the visual glyph rect on the line containing UTF-16 `location` (or the empty extra line).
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

        /// Computes the expected TextKit insertion-point rect at UTF-16 `location`, including trailing EOF lines.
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

        /// Ensures TextKit layout is current before evaluating metrics against a fresh geometry snapshot.
        static func withLaidOutSnapshot(
            in textView: ScratchpadTextView,
            _ body: (NSLayoutManager, ScratchpadViewportRenderer.DebugGeometrySnapshot) -> [DogfoodMetricJSON]
        ) -> [DogfoodMetricJSON] {
            guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else {
                return []
            }
            layoutManager.ensureLayout(for: textContainer)
            return body(layoutManager, textView.debugGeometrySnapshot())
        }

        /// Returns visual top, bottom, and leading X bounds for `range` using true glyph baseline metrics.
        static func glyphVisualBounds(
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

        /// Builds a WCAG 2.1 text-vs-background sampling region for `lineIndex` in panel coordinates.
        static func makeContrastZone(
            name: String,
            forUTF16Line lineIndex: Int,
            in textView: ScratchpadTextView,
            isDark: Bool,
            minRatio: Double = ScratchpadDogfoodThreshold.minTextContrastRatio
        ) -> DogfoodContrastZone? {
            let snapshot = textView.debugGeometrySnapshot()
            guard snapshot.parsedLines.indices.contains(lineIndex) else { return nil }
            let line = snapshot.parsedLines[lineIndex]
            guard line.range.length > 0,
                  let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer,
                  let panel = textView.window
            else { return nil }
            layoutManager.ensureLayout(for: textContainer)
            let glyphs = layoutManager.glyphRange(forCharacterRange: line.range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let origin = textView.textContainerOrigin
            let t = ScratchpadDogfoodThreshold.self
            let textRectTV = NSRect(
                x: origin.x + used.minX,
                y: origin.y + used.minY,
                width: min(used.width, t.contrastSampleMaxWidth),
                height: used.height
            )
            let bgRectTV = NSRect(
                x: max(origin.x + used.maxX + t.contrastBackgroundGapX, textView.bounds.width - t.contrastBackgroundRightMargin),
                y: origin.y + used.minY + t.contrastBackgroundInsetY,
                width: t.contrastBackgroundWidth,
                height: max(t.contrastBackgroundMinHeight, used.height - t.contrastBackgroundInsetY * ScratchpadTokens.Editor.pairFactor)
            )
            return DogfoodContrastZone(
                name: name,
                textRect: panelTopLeftRect(fromTextViewRect: textRectTV, in: textView, panel: panel),
                backgroundRect: panelTopLeftRect(fromTextViewRect: bgRectTV, in: textView, panel: panel),
                isDarkAppearance: isDark,
                minRatio: minRatio
            )
        }

        // MARK: - Incremental Styling Parity Fingerprint

        /// Serializes every styled attribute run under the active appearance to prove incremental restyle parity.
        static func attributeFingerprint(of textView: ScratchpadTextView) -> String {
            guard let storage = textView.textStorage else { return "" }
            var parts: [String] = []
            // Bind the effective appearance so dynamic NSColors resolve identically to rendered frames.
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

        /// Formats an `NSColor` as fixed-precision sRGB components for appearance-stable diffs.
        private static func resolvedSRGBDescription(_ color: NSColor?) -> String {
            guard let rgb = color?.usingColorSpace(.sRGB) else { return "nil" }
            return String(format: "%.2f,%.2f,%.2f,%.2f", rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent)
        }

        /// Serializes the paragraph metrics affecting line height, indentation, and card spacing.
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
