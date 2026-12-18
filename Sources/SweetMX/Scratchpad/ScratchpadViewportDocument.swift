// Immutable viewport document snapshot and fenced-code block contract for Quick Scratchpad.
//
// Shared one-way value contract between `ScratchpadStyler`, `ScratchpadAttributeApplier`,
// `ScratchpadViewportLayout`, and `ScratchpadViewportRenderer`. Keeping these value types and
// pure code-block extraction separate from AppKit drawing breaks cycles and gives styling and
// rendering a single source of truth for active-line code-fence visibility and card roles.

import Foundation

/// Cached geometry for one rendered task checkbox in editor text-view coordinates.
struct ScratchpadCheckboxTarget {
    /// Document line index passed to `MarkdownSyntax.toggleTaskAtLine` on click.
    let lineIndex: Int
    /// Visual rounded-square rect snapped to half-point Retina boundaries.
    let boxRect: NSRect
    /// Expanded pointer target around `boxRect` for forgiving clicks and hover cursors.
    let hitRect: NSRect
    let checked: Bool
}

/// Visible line span of a fenced code block after accounting for active-line fence expansion.
struct ScratchpadVisibleCodeSpan {
    let startLine: Int
    let endLine: Int
    /// True when the caret sits on the opening fence, suppressing the top-right language badge.
    let openActive: Bool
}

/// Derived styling role for a single line inside a fenced code block.
enum ScratchpadCodeLineRole {
    /// Inactive fence delimiter line shrunk to sub-millipoint height.
    case collapsed
    /// Visible fence or body line paired with its positional card spacing role.
    case visible(ScratchpadStylePalette.CodeBodyRole)
}

/// Distinct fenced code block span tracked per parse so adjacent blocks never merge cards.
struct ScratchpadFencedCodeBlock {
    let openLine: Int
    /// Closing fence line index, or `nil` for an unclosed fence extending to EOF.
    let closeLine: Int?
    let endLine: Int
    /// Trimmed info-string language label shown in the top-right badge when collapsed.
    let language: String
    /// True only when at least one body line has backed UTF-16 storage (`fullRange.length > 0`),
    /// preventing an unclosed opening fence followed only by a trailing newline from collapsing.
    let hasBodyLines: Bool

    /// Single source of truth for which lines of this fenced block are currently expanded on screen.
    func visibleSpan(activeLines: ClosedRange<Int>?) -> ScratchpadVisibleCodeSpan {
        let openActive = activeLines?.contains(openLine) ?? false
        let closeActive = closeLine.map { activeLines?.contains($0) ?? false } ?? false
        let visibleStart = (openActive || !hasBodyLines) ? openLine : openLine + 1
        let visibleEnd: Int = if let close = closeLine {
            (closeActive || !hasBodyLines) ? close : max(visibleStart, close - 1)
        } else {
            endLine
        }
        return ScratchpadVisibleCodeSpan(startLine: visibleStart, endLine: visibleEnd, openActive: openActive)
    }

    /// Single source of truth mapping any line inside `[openLine, endLine]` to its collapsed or positional role.
    func lineRole(at lineIndex: Int, activeLines: ClosedRange<Int>?) -> ScratchpadCodeLineRole {
        let span = visibleSpan(activeLines: activeLines)
        guard lineIndex >= span.startLine, lineIndex <= span.endLine else {
            return .collapsed
        }
        switch (lineIndex == span.startLine, lineIndex == span.endLine) {
        case (true, true): return .visible(.single)
        case (true, false): return .visible(.first)
        case (false, true): return .visible(.last)
        case (false, false): return .visible(.middle)
        }
    }

    /// Binary-searches sorted disjoint fenced blocks for the first block with `endLine >= lineIndex`.
    static func firstIndex(atOrAfter lineIndex: Int, in blocks: [ScratchpadFencedCodeBlock]) -> Int {
        var lo = 0
        var hi = blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if blocks[mid].endLine < lineIndex {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// Returns the fenced block containing `lineIndex` in O(log B), or `nil` if outside all blocks.
    static func containing(lineIndex: Int, in blocks: [ScratchpadFencedCodeBlock]) -> ScratchpadFencedCodeBlock? {
        let idx = firstIndex(atOrAfter: lineIndex, in: blocks)
        guard idx < blocks.count else { return nil }
        let block = blocks[idx]
        return lineIndex >= block.openLine && lineIndex <= block.endLine ? block : nil
    }

    /// Extracts sorted disjoint fenced code blocks from parsed Markdown lines in one linear pass.
    static func extractCodeBlocks(from lines: [MarkdownSyntax.LineInfo], units: [UInt16]) -> [ScratchpadFencedCodeBlock] {
        var blocks: [ScratchpadFencedCodeBlock] = []
        var openLine: Int?
        var openLanguage = ""
        var openHasBackedBody = false

        for (index, line) in lines.enumerated() {
            switch line.kind {
            case let .codeFence(fence):
                switch fence {
                case let .opening(_, languageRange):
                    openLine = index
                    let start = languageRange.location
                    let end = NSMaxRange(languageRange)
                    openLanguage = end > start ? String(decoding: units[start ..< end], as: UTF16.self) : ""
                    openHasBackedBody = false
                case .closing:
                    if let start = openLine {
                        blocks.append(ScratchpadFencedCodeBlock(
                            openLine: start,
                            closeLine: index,
                            endLine: index,
                            language: openLanguage,
                            hasBodyLines: openHasBackedBody
                        ))
                        openLine = nil
                        openLanguage = ""
                        openHasBackedBody = false
                    }
                }
            case .codeBlockLine:
                if openLine != nil, line.fullRange.length > 0 {
                    openHasBackedBody = true
                }
            case .paragraph, .heading, .task, .bullet, .ordered, .blockquote:
                break
            }
        }
        if let start = openLine, !lines.isEmpty {
            blocks.append(ScratchpadFencedCodeBlock(
                openLine: start,
                closeLine: nil,
                endLine: lines.count - 1,
                language: openLanguage,
                hasBodyLines: openHasBackedBody
            ))
        }
        return blocks
    }
}

/// Immutable document snapshot passed from `ScratchpadStyler` to `ScratchpadViewportRenderer`.
struct ScratchpadViewportDocument {
    let parsedLines: [MarkdownSyntax.LineInfo]
    let codeBlocks: [ScratchpadFencedCodeBlock]
    let activeLines: ClosedRange<Int>?
    /// Fast-path gates letting plain notes skip viewport layout work for absent constructs.
    let hasTasks: Bool
    let hasBlockquotes: Bool
    let hasInlineCode: Bool

    static let empty = ScratchpadViewportDocument(
        parsedLines: [],
        codeBlocks: [],
        activeLines: nil,
        hasTasks: false,
        hasBlockquotes: false,
        hasInlineCode: false
    )
}
