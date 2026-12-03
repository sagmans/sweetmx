// Native AppKit live-Markdown NSTextView with active-line syntax reveal and clickable checkboxes.
//
// Subclasses `ClipboardSourceTextView` so copies and cuts tag SweetMX as clipboard source,
// styles Markdown headings/inline spans/code blocks/links via `MarkdownSyntax`, draws crisp Retina
// vector checkboxes aligned to fixed-width hidden markers, enforces a strict `http`/`https` link
// click allowlist, and preserves native macOS Undo (`⌘Z`) and IME composition.

import AppKit
import SwiftUI

/// Formatting and task shortcuts claimed by Quick Scratchpad's editor.
enum ScratchpadShortcut: Equatable {
    case bold
    case italic
    case inlineCode
    case strikethrough
    case toggleTask

    private enum Key {
        static let bold = "b"
        static let italic = "i"
        static let inlineCode = "e"
        static let strikethrough = "x"
        static let boldMarker = "**"
        static let italicMarker = "*"
        static let inlineCodeMarker = "`"
        static let strikethroughMarker = "~~"
    }

    var inlineMarker: String? {
        switch self {
        case .bold: Key.boldMarker
        case .italic: Key.italicMarker
        case .inlineCode: Key.inlineCodeMarker
        case .strikethrough: Key.strikethroughMarker
        case .toggleTask: nil
        }
    }

    /// Matches exact modifier flags so unrelated Command chords fall through untouched.
    static func match(_ event: NSEvent) -> ScratchpadShortcut? {
        guard event.type == .keyDown else { return nil }
        let held = event.modifierFlags.intersection(CopyClipShortcut.relevantModifiers)
        if held == .command,
           event.keyCode == LauncherKeyCode.returnKey || event.keyCode == LauncherKeyCode.keypadEnter
        {
            return .toggleTask
        }
        guard let character = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        switch (held, character) {
        case (.command, Key.bold): return .bold
        case (.command, Key.italic): return .italic
        case (.command, Key.inlineCode): return .inlineCode
        case ([.command, .shift], Key.strikethrough): return .strikethrough
        default: return nil
        }
    }
}

/// Live-Markdown AppKit editor hosting clickable checkboxes, active-line reveal, and safe links.
final class ScratchpadTextView: ClipboardSourceTextView {
    private static let allowedLinkSchemes: Set<String> = ["http", "https"]
    private static let checkboxOffsetX: CGFloat = 1
    private static let checkboxOpticalShiftY: CGFloat = 0.5
    private static let minimumLineHeight: CGFloat = 19

    /// Parsed line metadata synchronized with `string`, used for styling and checkbox hit-testing.
    private(set) var parsedLines: [MarkdownSyntax.LineInfo] = []
    /// Cached checkbox hit targets in view coordinates for mouse click and hover cursor updates.
    private var checkboxTargets: [(lineIndex: Int, boxRect: NSRect, hitRect: NSRect, checked: Bool)] = []
    /// Most recently styled active line index range so horizontal caret moves skip redundant work.
    private var lastActiveLines: ClosedRange<Int>?
    private var isApplyingStyles = false
    private var hoverTrackingArea: NSTrackingArea?

    /// Injectable URL opener so automated dogfood harnesses can verify link gating without launching Safari.
    var linkOpener: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Lets a single click toggle a checkbox even when the non-activating floating panel is not yet key.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    /// Forces plain-text paste so HTML/RTF styling from external apps never corrupts Markdown.
    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isEditable, checkboxTarget(at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isEditable, let target = checkboxTarget(at: point) {
            toggleCheckbox(atLineIndex: target.lineIndex)
            return
        }
        super.mouseDown(with: event)
    }

    /// Strict fail-closed link opener: allows only `http` and `https` URLs with a non-empty host.
    override func clicked(onLink link: Any, at _: Int) {
        let candidate: URL? = if let url = link as? URL {
            url
        } else if let raw = link as? String {
            URL(string: raw)
        } else {
            nil
        }
        guard let url = candidate,
              let scheme = url.scheme?.lowercased(),
              Self.allowedLinkSchemes.contains(scheme),
              let host = url.host,
              !host.isEmpty
        else { return }
        linkOpener(url)
    }

    /// Smart list continuation on Return; skipped while IME composition has marked text.
    override func insertNewline(_ sender: Any?) {
        guard isEditable, !hasMarkedText(),
              let edit = MarkdownSyntax.continueListOnReturn(in: string, selection: selectedRange())
        else {
            super.insertNewline(sender)
            return
        }
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoNewListItem)
    }

    /// Indents touched lines by two spaces; skipped while IME composition has marked text.
    override func insertTab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertTab(sender)
            return
        }
        let edit = MarkdownSyntax.indentLines(in: string, selection: selectedRange(), outdent: false)
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoIndent)
    }

    /// Outdents touched lines by up to two spaces; skipped while IME composition has marked text.
    override func insertBacktab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertBacktab(sender)
            return
        }
        let edit = MarkdownSyntax.indentLines(in: string, selection: selectedRange(), outdent: true)
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoOutdent)
    }

    /// Executes a scratchpad Markdown formatting or checkbox shortcut on the current selection.
    @discardableResult
    func handleShortcut(_ shortcut: ScratchpadShortcut) -> Bool {
        guard isEditable, !hasMarkedText() else { return false }
        if let marker = shortcut.inlineMarker {
            let edit = MarkdownSyntax.wrapInline(in: string, selection: selectedRange(), marker: marker)
            applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoFormat)
            return true
        }
        guard let edit = MarkdownSyntax.toggleCheckbox(in: string, atUTF16Location: selectedRange().location) else {
            return false
        }
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoToggleCheckbox)
        return true
    }

    /// Inserts plain text from Clipboard History at the current selection as one undoable edit.
    @discardableResult
    func insertPastedText(_ text: String) -> Bool {
        guard isEditable else { return false }
        let targetRange = selectedRange()
        guard shouldChangeText(in: targetRange, replacementString: text) else { return false }
        textStorage?.replaceCharacters(in: targetRange, with: text)
        didChangeText()
        let nextCaret = min((string as NSString).length, targetRange.location + text.utf16.count)
        setSelectedRange(NSRange(location: nextCaret, length: 0))
        undoManager?.setActionName(ScratchpadTokens.Copy.undoPasteClip)
        return true
    }

    /// Replaces the full buffer through `NSTextView`'s undoable editing path (e.g., `Clear Done`).
    func applyExternalReplacement(_ newText: String, selection: NSRange?, undoActionName: String?) {
        guard isEditable else { return }
        let fullRange = NSRange(location: 0, length: (string as NSString).length)
        guard shouldChangeText(in: fullRange, replacementString: newText) else { return }
        textStorage?.replaceCharacters(in: fullRange, with: newText)
        didChangeText()
        let maxLen = (string as NSString).length
        let clampedSelection = if let selection {
            NSRange(
                location: min(max(0, selection.location), maxLen),
                length: min(max(0, selection.length), maxLen - min(max(0, selection.location), maxLen))
            )
        } else {
            NSRange(location: min(selectedRange().location, maxLen), length: 0)
        }
        setSelectedRange(clampedSelection)
        if let undoActionName {
            undoManager?.setActionName(undoActionName)
        }
    }

    /// Loads external document text (initial load, retry, `Start Fresh`, or fixture) without adding an undo step.
    func loadDocumentText(_ newText: String, moveCaretToEnd: Bool) {
        undoManager?.disableUndoRegistration()
        textStorage?.setAttributedString(NSAttributedString(string: newText, attributes: baseTypingAttributes()))
        undoManager?.enableUndoRegistration()
        undoManager?.removeAllActions()
        let length = (string as NSString).length
        if moveCaretToEnd {
            setSelectedRange(NSRange(location: length, length: 0))
        } else {
            let clamped = min(selectedRange().location, length)
            setSelectedRange(NSRange(location: clamped, length: 0))
        }
        restyleDocument(force: true)
    }

    /// Toggles the task checkbox at `lineIndex` via a minimal 1-character undoable replacement.
    @discardableResult
    func toggleCheckbox(atLineIndex lineIndex: Int) -> Bool {
        guard isEditable,
              let edit = MarkdownSyntax.toggleTaskAtLine(in: string, lineIndex: lineIndex)
        else { return false }
        let preservedSelection = selectedRange()
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return false }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        let maxLen = (string as NSString).length
        let safeLoc = min(preservedSelection.location, maxLen)
        let safeLen = min(preservedSelection.length, maxLen - safeLoc)
        setSelectedRange(NSRange(location: safeLoc, length: safeLen))
        undoManager?.setActionName(ScratchpadTokens.Copy.undoToggleCheckbox)
        return true
    }

    /// Recomputes live Markdown styles and active-line reveal without polluting the Undo stack.
    func restyleDocument(force: Bool) {
        guard !isApplyingStyles, !hasMarkedText(), let storage = textStorage else { return }
        let currentText = string
        let lines = MarkdownSyntax.parse(currentText)
        let activeLines = activeLineRange(in: lines, selection: selectedRange())
        if !force, lines == parsedLines, activeLines == lastActiveLines {
            updateTypingAttributes(for: lines, activeLines: activeLines)
            return
        }

        isApplyingStyles = true
        defer { isApplyingStyles = false }

        parsedLines = lines
        lastActiveLines = activeLines

        let fullRange = NSRange(location: 0, length: storage.length)
        let styles = ScratchpadStylePalette()
        undoManager?.disableUndoRegistration()
        storage.beginEditing()
        if fullRange.length > 0 {
            storage.setAttributes(styles.bodyAttributes, range: fullRange)
            for (index, line) in lines.enumerated() {
                applyLineStyle(line, isActive: activeLines.contains(index), to: storage, styles: styles)
            }
        }
        storage.endEditing()
        undoManager?.enableUndoRegistration()

        updateTypingAttributes(for: lines, activeLines: activeLines)
        rebuildCheckboxTargets()
        needsDisplay = true
    }

    // MARK: - Custom Drawing (Code Blocks, Blockquote Bars, Clickable Checkboxes)

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawCodeBlockBackgrounds(in: rect)
        drawBlockquoteBars(in: rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        rebuildCheckboxTargets()
        drawCheckboxes(in: dirtyRect)
    }

    /// Recomputes checkbox rects in view coordinates so both drawing and hit-testing share one geometry source.
    func rebuildCheckboxTargets() {
        var targets: [(lineIndex: Int, boxRect: NSRect, hitRect: NSRect, checked: Bool)] = []
        let side = ScratchpadTokens.Editor.checkboxSide
        let pad = ScratchpadTokens.Editor.checkboxHitPadding

        for (index, line) in parsedLines.enumerated() {
            guard case let .task(_, markerRange, _, checked, _) = line.kind,
                  let markerRect = boundingRect(forUTF16Range: markerRange)
            else { continue }
            let boxX = floor(markerRect.minX + Self.checkboxOffsetX)
            let boxY = floor(markerRect.minY + (markerRect.height - side) * 0.5 - Self.checkboxOpticalShiftY)
            let boxRect = NSRect(x: boxX, y: boxY, width: side, height: side)
            let hitRect = boxRect.union(markerRect).insetBy(dx: -pad, dy: -pad)
            targets.append((lineIndex: index, boxRect: boxRect, hitRect: hitRect, checked: checked))
        }
        checkboxTargets = targets
    }

    /// Exposes computed checkbox hit centers so automated dogfood scenarios can click real coordinates.
    func checkboxRect(forLineIndex lineIndex: Int) -> NSRect? {
        rebuildCheckboxTargets()
        return checkboxTargets.first { $0.lineIndex == lineIndex }?.boxRect
    }

    // MARK: - Styling & Geometry Helpers

    private func applyEditResult(_ edit: MarkdownSyntax.EditResult, undoActionName: String) {
        applyExternalReplacement(edit.text, selection: edit.selection, undoActionName: undoActionName)
    }

    private func checkboxTarget(at point: NSPoint) -> (lineIndex: Int, boxRect: NSRect, hitRect: NSRect, checked: Bool)? {
        if checkboxTargets.isEmpty {
            rebuildCheckboxTargets()
        }
        return checkboxTargets.first { $0.hitRect.contains(point) }
    }

    private func activeLineRange(in lines: [MarkdownSyntax.LineInfo], selection: NSRange) -> ClosedRange<Int> {
        let start = MarkdownSyntax.lineIndex(in: lines, forUTF16Location: selection.location)
        guard selection.length > 0 else { return start ... start }
        let endLoc = max(selection.location, NSMaxRange(selection) - 1)
        let end = MarkdownSyntax.lineIndex(in: lines, forUTF16Location: endLoc)
        return start ... max(start, end)
    }

    private func applyLineStyle(
        _ line: MarkdownSyntax.LineInfo,
        isActive: Bool,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        guard line.range.length > 0 else { return }
        switch line.kind {
        case .paragraph:
            storage.addAttribute(.paragraphStyle, value: styles.bodyParagraph, range: line.fullRange)
        case let .heading(level, markerRange):
            storage.addAttributes(styles.headingAttributes(level: level), range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.headingParagraph(level: level), range: line.fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case let .task(indentRange, markerRange, _, checked, bodyRange):
            let hanging = styles.hangingIndent(indentLength: indentRange.length, base: ScratchpadTokens.Editor.taskHangingIndent)
            storage.addAttribute(.paragraphStyle, value: hanging, range: line.fullRange)
            styleTaskMarker(markerRange, to: storage, styles: styles)
            if checked, bodyRange.length > 0 {
                storage.addAttributes(styles.completedTaskAttributes, range: bodyRange)
            }
        case let .bullet(indentRange, markerRange):
            let hanging = styles.hangingIndent(indentLength: indentRange.length, base: ScratchpadTokens.Editor.bulletHangingIndent)
            storage.addAttribute(.paragraphStyle, value: hanging, range: line.fullRange)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .ordered(indentRange, markerRange, _):
            let hanging = styles.hangingIndent(indentLength: indentRange.length, base: ScratchpadTokens.Editor.orderedHangingIndent)
            storage.addAttribute(.paragraphStyle, value: hanging, range: line.fullRange)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .blockquote(markerRange):
            storage.addAttributes(styles.blockquoteAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.blockquoteParagraph, range: line.fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case .codeFence:
            storage.addAttributes(styles.codeFenceAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.codeParagraph, range: line.fullRange)
        case .codeBlockLine:
            storage.addAttributes(styles.codeBlockAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.codeParagraph, range: line.fullRange)
        }

        let baseFont = baseFontForLine(line.kind, styles: styles)
        let context = InlineStyleContext(
            isActive: isActive,
            baseFont: baseFont,
            isCompletedTask: isTaskChecked(line.kind),
            styles: styles
        )
        for span in line.inlineSpans {
            applyInlineSpan(span, context: context, to: storage)
        }
    }

    private struct InlineStyleContext {
        let isActive: Bool
        let baseFont: NSFont
        let isCompletedTask: Bool
        let styles: ScratchpadStylePalette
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
            let boldFont = NSFontManager.shared.convert(context.baseFont, toHaveTrait: .boldFontMask)
            storage.addAttribute(.font, value: boldFont, range: span.contentRange)
        case .italic:
            let italicFont = NSFontManager.shared.convert(context.baseFont, toHaveTrait: .italicFontMask)
            storage.addAttribute(.font, value: italicFont, range: span.contentRange)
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

    private func baseFontForLine(_ kind: MarkdownSyntax.LineKind, styles: ScratchpadStylePalette) -> NSFont {
        switch kind {
        case let .heading(level, _): styles.headingFont(level: level)
        case .codeFence, .codeBlockLine: styles.codeFont
        case .paragraph, .task, .bullet, .ordered, .blockquote: styles.bodyFont
        }
    }

    private func isTaskChecked(_ kind: MarkdownSyntax.LineKind) -> Bool {
        if case let .task(_, _, _, checked, _) = kind {
            return checked
        }
        return false
    }

    private func baseTypingAttributes() -> [NSAttributedString.Key: Any] {
        ScratchpadStylePalette().bodyAttributes
    }

    /// Resets `typingAttributes` to visible ink so typing next to hidden syntax markers never produces clear text.
    private func updateTypingAttributes(for lines: [MarkdownSyntax.LineInfo], activeLines: ClosedRange<Int>) {
        let styles = ScratchpadStylePalette()
        guard lines.indices.contains(activeLines.lowerBound) else {
            typingAttributes = styles.bodyAttributes
            return
        }
        switch lines[activeLines.lowerBound].kind {
        case let .heading(level, _):
            typingAttributes = styles.headingAttributes(level: level)
        case .codeFence, .codeBlockLine:
            typingAttributes = styles.codeBlockAttributes
        case .blockquote:
            typingAttributes = styles.blockquoteAttributes
        case .paragraph, .task, .bullet, .ordered:
            typingAttributes = styles.bodyAttributes
        }
    }

    private func drawCodeBlockBackgrounds(in dirtyRect: NSRect) {
        var blockStart: Int?
        for (index, line) in parsedLines.enumerated() {
            let isCode = line.kind == .codeFence || line.kind == .codeBlockLine
            if isCode, blockStart == nil {
                blockStart = index
            } else if !isCode, let start = blockStart {
                drawCodeBlockRect(startIndex: start, endIndex: index - 1, dirtyRect: dirtyRect)
                blockStart = nil
            }
        }
        if let start = blockStart {
            drawCodeBlockRect(startIndex: start, endIndex: parsedLines.count - 1, dirtyRect: dirtyRect)
        }
    }

    private func drawCodeBlockRect(startIndex: Int, endIndex: Int, dirtyRect: NSRect) {
        let startLoc = parsedLines[startIndex].range.location
        let endLoc = NSMaxRange(parsedLines[endIndex].range)
        let spanRange = NSRange(location: startLoc, length: max(1, endLoc - startLoc))
        guard let blockRect = lineFragmentSpanRect(forUTF16Range: spanRange) else { return }

        let insetX = ScratchpadTokens.Editor.codeBlockHorizontalInset
        let insetY = ScratchpadTokens.Editor.codeBlockVerticalInset
        let fullWidth = max(0, bounds.width - textContainerInset.width * 2 + insetX * 2)
        let cardRect = NSRect(
            x: textContainerInset.width - insetX,
            y: blockRect.minY - insetY,
            width: fullWidth,
            height: blockRect.height + insetY * 2
        )
        guard cardRect.intersects(dirtyRect) else { return }

        let path = NSBezierPath(roundedRect: cardRect, xRadius: ScratchpadTokens.Editor.codeBlockCornerRadius, yRadius: ScratchpadTokens.Editor.codeBlockCornerRadius)
        ScratchpadTokens.Palette.codeBlockBackground.setFill()
        path.fill()
        ScratchpadTokens.Palette.codeBlockBorder.setStroke()
        path.lineWidth = DesignTokens.Metrics.hairline
        path.stroke()
    }

    private func drawBlockquoteBars(in dirtyRect: NSRect) {
        let barWidth = ScratchpadTokens.Editor.blockquoteBarWidth
        let leadingOffset = ScratchpadTokens.Editor.blockquoteBarLeadingOffset
        let insetY = ScratchpadTokens.Editor.blockquoteBarVerticalInset
        let barColor = ScratchpadTokens.Palette.blockquoteBar

        for line in parsedLines {
            guard case .blockquote = line.kind,
                  let lineRect = lineFragmentSpanRect(forUTF16Range: line.range)
            else { continue }
            let barRect = NSRect(
                x: textContainerOrigin.x + leadingOffset,
                y: lineRect.minY + insetY,
                width: barWidth,
                height: max(barWidth, lineRect.height - insetY * 2)
            )
            guard barRect.intersects(dirtyRect) else { continue }
            barColor.setFill()
            NSBezierPath(roundedRect: barRect, xRadius: barWidth * 0.5, yRadius: barWidth * 0.5).fill()
        }
    }

    private func drawCheckboxes(in dirtyRect: NSRect) {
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

    private func boundingRect(forUTF16Range range: NSRange) -> NSRect? {
        if let textRange = textKitRange(forUTF16Range: range), let textLayoutManager {
            textLayoutManager.ensureLayout(for: textRange)
            var unionRect = NSRect.null
            textLayoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
                unionRect = unionRect.union(frame)
                return true
            }
            if !unionRect.isNull, !unionRect.isEmpty {
                let origin = textContainerOrigin
                return unionRect.offsetBy(dx: origin.x, dy: origin.y)
            }
        }
        return textKit1Rect(forUTF16Range: range, useLineFragments: false)
    }

    private func lineFragmentSpanRect(forUTF16Range range: NSRange) -> NSRect? {
        if let textRange = textKitRange(forUTF16Range: range), let textLayoutManager {
            textLayoutManager.ensureLayout(for: textRange)
            var unionRect = NSRect.null
            textLayoutManager.enumerateTextLayoutFragments(from: textRange.location, options: [.ensuresLayout]) { fragment in
                if fragment.rangeInElement.location.compare(textRange.endLocation) != .orderedAscending, !unionRect.isNull {
                    return false
                }
                unionRect = unionRect.union(fragment.layoutFragmentFrame)
                return fragment.rangeInElement.endLocation.compare(textRange.endLocation) == .orderedAscending
            }
            if !unionRect.isNull, !unionRect.isEmpty {
                let origin = textContainerOrigin
                return unionRect.offsetBy(dx: origin.x, dy: origin.y)
            }
        }
        return textKit1Rect(forUTF16Range: range, useLineFragments: true)
    }

    /// Fallback geometry lookup when `NSTextView.scrollableTextView()` runs on TextKit 1 (`NSLayoutManager`).
    private func textKit1Rect(forUTF16Range range: NSRange, useLineFragments: Bool) -> NSRect? {
        guard let layoutManager, let textContainer else { return nil }
        let maxLen = (string as NSString).length
        let safeLoc = min(max(0, range.location), maxLen)
        let safeLen = min(max(0, range.length), maxLen - safeLoc)
        let safeRange = NSRange(location: safeLoc, length: safeLen)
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
        let origin = textContainerOrigin
        return rect.offsetBy(dx: origin.x, dy: origin.y)
    }

    private func textKitRange(forUTF16Range range: NSRange) -> NSTextRange? {
        guard let storage = textContentStorage,
              let docStart = storage.documentRange.location as NSTextLocation?
        else { return nil }
        let maxLen = (string as NSString).length
        let safeLoc = min(max(0, range.location), maxLen)
        let safeEnd = min(maxLen, safeLoc + max(0, range.length))
        guard let start = storage.location(docStart, offsetBy: safeLoc),
              let end = storage.location(start, offsetBy: safeEnd - safeLoc)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }
}

/// Precomputed AppKit font, color, and paragraph attribute bundles for one styling pass.
private struct ScratchpadStylePalette {
    let bodyFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
    let codeFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeFontSize, weight: .regular)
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

    init() {
        let body = NSMutableParagraphStyle()
        body.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        body.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        body.minimumLineHeight = 19
        bodyParagraph = body

        let quote = NSMutableParagraphStyle()
        quote.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        quote.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        quote.firstLineHeadIndent = ScratchpadTokens.Editor.blockquoteIndent
        quote.headIndent = ScratchpadTokens.Editor.blockquoteIndent
        blockquoteParagraph = quote

        let code = NSMutableParagraphStyle()
        code.lineSpacing = ScratchpadTokens.Editor.lineSpacing * 0.75
        code.paragraphSpacing = 1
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
        ]
        codeBlockAttributes = [
            .font: codeFont,
            .foregroundColor: NSColor.labelColor,
        ]
        blockquoteAttributes = [
            .font: bodyFont,
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
    }

    func headingFont(level: Int) -> NSFont {
        let size: CGFloat = switch level {
        case 1: ScratchpadTokens.Editor.heading1FontSize
        case 2: ScratchpadTokens.Editor.heading2FontSize
        default: ScratchpadTokens.Editor.heading3FontSize
        }
        return NSFont.systemFont(ofSize: size, weight: .semibold)
    }

    func headingAttributes(level: Int) -> [NSAttributedString.Key: Any] {
        [
            .font: headingFont(level: level),
            .foregroundColor: NSColor.labelColor,
        ]
    }

    func headingParagraph(level: Int) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.paragraphSpacingBefore = switch level {
        case 1: ScratchpadTokens.Editor.heading1SpacingBefore
        case 2: ScratchpadTokens.Editor.heading2SpacingBefore
        default: ScratchpadTokens.Editor.heading3SpacingBefore
        }
        return style
    }

    func hangingIndent(indentLength: Int, base: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = 19
        style.headIndent = base + CGFloat(indentLength) * ScratchpadTokens.Editor.indentPerSpace
        return style
    }
}

/// SwiftUI wrapper bridging `ScratchpadTextView` to `ScratchpadModel` and `ScratchpadController`.
struct ScratchpadEditorView: NSViewRepresentable {
    @Bindable var model: ScratchpadModel
    let onAttachTextView: (ScratchpadTextView) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ScratchpadTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        guard let textView = scrollView.documentView as? ScratchpadTextView else {
            return scrollView
        }
        configure(textView, coordinator: context.coordinator)
        context.coordinator.attach(textView)
        onAttachTextView(textView)
        return scrollView
    }

    func updateNSView(_: NSScrollView, context: Context) {
        context.coordinator.sync(model: model)
    }

    private func configure(_ textView: ScratchpadTextView, coordinator: Coordinator) {
        textView.delegate = coordinator
        textView.isEditable = model.isEditable
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.insertionPointColor = ScratchpadTokens.Palette.editorAccent
        textView.linkTextAttributes = [
            .foregroundColor: ScratchpadTokens.Palette.editorAccent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        textView.textContainerInset = ScratchpadTokens.Layout.editorInset
        textView.setAccessibilityIdentifier(ScratchpadTokens.Identifier.editor)
        textView.setAccessibilityLabel(ScratchpadTokens.Copy.editorLabel)
    }

    /// Synchronizes external model changes, live restyling, and undoable `Clear Done` callbacks.
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let model: ScratchpadModel
        weak var textView: ScratchpadTextView?
        private var lastAppliedRevision = -1
        private var didInitialLoad = false
        private var isSyncingFromModel = false

        init(model: ScratchpadModel) {
            self.model = model
        }

        func attach(_ view: ScratchpadTextView) {
            textView = view
            model.onApplyClearDone = { [weak view] updatedText in
                view?.applyExternalReplacement(
                    updatedText,
                    selection: nil,
                    undoActionName: ScratchpadTokens.Copy.undoClearDone
                )
            }
            sync(model: model)
        }

        func sync(model: ScratchpadModel) {
            guard let textView else { return }
            if textView.isEditable != model.isEditable {
                textView.isEditable = model.isEditable
                if model.isEditable, textView.window?.isKeyWindow == true {
                    textView.window?.makeFirstResponder(textView)
                }
            }
            guard model.externalTextRevision != lastAppliedRevision else { return }
            lastAppliedRevision = model.externalTextRevision
            isSyncingFromModel = true
            let shouldMoveToEnd = !didInitialLoad && model.loadState == .active
            if model.loadState == .active {
                didInitialLoad = true
            }
            textView.loadDocumentText(model.text, moveCaretToEnd: shouldMoveToEnd)
            isSyncingFromModel = false
        }

        func textDidChange(_ notification: Notification) {
            guard !isSyncingFromModel, let view = notification.object as? ScratchpadTextView else { return }
            view.restyleDocument(force: true)
            model.userDidEditText(view.string)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isSyncingFromModel, let view = notification.object as? ScratchpadTextView else { return }
            view.restyleDocument(force: false)
        }
    }
}
