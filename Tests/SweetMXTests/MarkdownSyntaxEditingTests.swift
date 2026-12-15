// Characterization tests for Quick Scratchpad's pure UTF-16 Markdown engine.
//
// Guards block classification, fenced code parity, linear inline scanning, strict `http`/`https`
// link validation, minimal-range editing transforms, and monotonic-stack task-subtree clearing
// before and after decomposing the Markdown subsystem.

import Foundation
@testable import SweetMX
import XCTest

/// Characterization suite locking pure `MarkdownSyntax` parsing, security allowlists, and edits.
@MainActor
final class MarkdownSyntaxEditingTests: XCTestCase {
    private enum Sample {
        static let httpsURL = "https://example.com/docs/spec_(v2)"
        static let httpURL = "http://example.com/path"
        static let upperHTTPSURL = "HTTPS://EXAMPLE.COM/UPPER"
        static let ipv6LoopbackURL = "http://[::1]:8080/health"
        static let rejectedRawURLs = [
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<h1>hi</h1>",
            "smb://fileserver.local/share",
            "ftp://example.com/archive.tar",
            "mailto:dev@example.com",
            "https://",
            "http://",
            "not a url at all",
            "",
        ]
    }

    // MARK: - Line Splitting, Lookup & UTF-16 Utilities

    func testSplitLinesHandlesLFCRLFEmptyTrailingAndSurrogatePairs() {
        let empty = MarkdownSyntax.splitLines([])
        XCTAssertEqual(empty.count, 1)
        XCTAssertEqual(empty[0].range, NSRange(location: 0, length: 0))
        XCTAssertEqual(empty[0].fullRange, NSRange(location: 0, length: 0))

        let text = "🚀\r\nğüşöçıİ\n"
        let lines = MarkdownSyntax.splitLines(Array(text.utf16))
        XCTAssertEqual(lines.count, 3)
        // Emoji `🚀` occupies 2 UTF-16 code units; `\r\n` is excluded from `range` and kept in `fullRange`.
        XCTAssertEqual(lines[0].range, NSRange(location: 0, length: 2))
        XCTAssertEqual(lines[0].fullRange, NSRange(location: 0, length: 4))
        XCTAssertEqual(slice(text, lines[0].range), "🚀")
        XCTAssertEqual(lines[1].range, NSRange(location: 4, length: 7))
        XCTAssertEqual(lines[1].fullRange, NSRange(location: 4, length: 8))
        XCTAssertEqual(slice(text, lines[1].range), "ğüşöçıİ")
        XCTAssertEqual(lines[2].range, NSRange(location: 12, length: 0))
        XCTAssertEqual(lines[2].fullRange, NSRange(location: 12, length: 0))

        XCTAssertEqual(NSRange(location: -5, length: 20).clamped(toUTF16Length: 6), NSRange(location: 0, length: 6))
        XCTAssertEqual(NSRange(location: 10, length: 4).clamped(toUTF16Length: 6), NSRange(location: 6, length: 0))

        let indentSample = " \t  text" as NSString
        // 1 space -> col 1, tab snaps to next 2-column stop (col 2), plus 2 spaces -> visual width 4.
        XCTAssertEqual(
            MarkdownSyntax.visualIndentWidth(in: indentSample, range: NSRange(location: 0, length: indentSample.length)),
            4
        )
    }

    func testLineIndexAndLineRangeLookupClampsAndMapsUTF16Offsets() {
        let lines = parse("alpha\nbeta\ngamma", includeInline: false)
        let expectedIndices = [(-10, 0), (0, 0), (5, 0), (6, 1), (10, 1), (11, 2), (999, 2)]
        for (location, expected) in expectedIndices {
            XCTAssertEqual(MarkdownSyntax.lineIndex(in: lines, forUTF16Location: location), expected)
        }
        XCTAssertEqual(MarkdownSyntax.lineRange(in: lines, forUTF16Selection: NSRange(location: 7, length: 0)), 1 ... 1)
        XCTAssertEqual(MarkdownSyntax.lineRange(in: lines, forUTF16Selection: NSRange(location: 2, length: 10)), 0 ... 2)
    }

    // MARK: - Block Parsing

    func testBlockParsingHeadingsLevelsOneThroughSixAndBlockquotes() {
        let doc = "# H1\n## H2\n### H3\n#### H4\n##### H5\n###### H6\n#NoSpace\n> quoted text\n>"
        let lines = parse(doc, includeInline: false)
        XCTAssertEqual(lines.count, 9)

        for expectedLevel in 1 ... 3 {
            guard case let .heading(level, markerRange) = lines[expectedLevel - 1].kind else {
                return XCTFail("Expected heading level \(expectedLevel)")
            }
            XCTAssertEqual(level, expectedLevel)
            XCTAssertEqual(markerRange.length, expectedLevel + 1)
        }
        // Quick Scratchpad caps headings at `Token.maxHeadingLevel` (3); H4-H6 and `#NoSpace` remain paragraphs.
        for index in 3 ... 6 {
            guard case .paragraph = lines[index].kind else {
                return XCTFail("Expected paragraph at line \(index)")
            }
        }
        guard case let .blockquote(spacedMarker) = lines[7].kind,
              case let .blockquote(bareMarker) = lines[8].kind
        else { return XCTFail("Expected blockquote lines") }
        XCTAssertTrue(lines[7].kind.isBlockquote)
        XCTAssertEqual(spacedMarker.length, 2)
        XCTAssertEqual(bareMarker.length, 1)
    }

    func testBlockParsingBulletsOrderedAndTasksIncludingNesting() {
        let doc = [
            "- dash",
            "  * star",
            "+ plus",
            "1. first",
            "  100. hundredth",
            "- [ ] open",
            "  - [x] done lower",
            "    * [X] done upper",
            "- [?] not a task",
        ].joined(separator: "\n")
        let lines = parse(doc, includeInline: false)

        guard case let .bullet(i0, m0, b0) = lines[0].kind,
              case let .bullet(i1, _, b1) = lines[1].kind,
              case let .bullet(_, _, b2) = lines[2].kind,
              case let .ordered(i3, m3, n3) = lines[3].kind,
              case let .ordered(i4, m4, n4) = lines[4].kind,
              case let .task(t5) = lines[5].kind,
              case let .task(t6) = lines[6].kind,
              case let .task(t7) = lines[7].kind,
              case let .bullet(_, _, b8) = lines[8].kind
        else { return XCTFail("Unexpected line kinds in list/task fixture") }

        XCTAssertEqual([i0.length, m0.length, i1.length], [0, 2, 2])
        XCTAssertEqual([b0, b1, b2, b8], [.dash, .asterisk, .plus, .dash])
        XCTAssertEqual([i3.length, m3.length, n3, i4.length, m4.length, n4], [0, 3, 1, 2, 5, 100])
        XCTAssertEqual([t5.checked, t6.checked, t7.checked], [false, true, true])
        XCTAssertEqual([t6.indentRange.length, t7.indentRange.length], [2, 4])
        XCTAssertEqual([slice(doc, t5.bodyRange), slice(doc, t6.bodyRange), slice(doc, t7.checkboxRange)], ["open", "done lower", "X"])
    }

    func testFencedCodeBlocksHandleBacktickCountsInfoStringsUnclosedAndParity() {
        let doc = [
            "```inline```",
            "````  swift  ",
            "```",
            "```` trailing text does not close",
            "# Not a heading **nor bold**",
            "````   ",
            "```",
            "unclosed body line",
        ].joined(separator: "\n")
        let lines = parse(doc)

        // CommonMark forbids backticks inside a backtick fence info string.
        guard case .paragraph = lines[0].kind else { return XCTFail("Inline triple backticks must not open fence") }

        guard case let .codeFence(opening) = lines[1].kind,
              case let .opening(openCount, langRange) = opening
        else { return XCTFail("Expected 4-backtick opening fence") }
        XCTAssertTrue(opening.isOpening)
        XCTAssertEqual(openCount, 4)
        XCTAssertEqual(slice(doc, langRange), "swift")

        // Inner 3-backtick fence, closer with trailing text, and Markdown lookalike stay code body lines.
        for index in 2 ... 4 {
            guard case .codeBlockLine = lines[index].kind else {
                return XCTFail("Expected codeBlockLine at \(index)")
            }
            XCTAssertTrue(lines[index].inlineSpans.isEmpty)
        }

        guard case let .codeFence(closing) = lines[5].kind,
              case let .closing(closeCount) = closing,
              case let .codeFence(.opening(unclosedCount, emptyLang)) = lines[6].kind,
              case .codeBlockLine = lines[7].kind
        else { return XCTFail("Unexpected closing or unclosed fence classification") }
        XCTAssertFalse(closing.isOpening)
        XCTAssertEqual(closeCount, 4)
        XCTAssertEqual(unclosedCount, 3)
        XCTAssertEqual(emptyLang.length, 0)
    }

    // MARK: - Inline Scanning & URL Security Allowlist

    func testInlineSpansCoverFormattingLinksBareURLsAndBoundaryRules() throws {
        let line = "🚀 **ğüş** *it* __ub__ _ui_ `code` ~~del~~ [Spec](\(Sample.httpsURL)) [Bad](javascript:alert(1)) \(Sample.httpURL). \(Sample.ipv6LoopbackURL) snake_case_var foo__bar__baz midhttps://example.com"
        let spans = try XCTUnwrap(parse(line).first).inlineSpans

        let expected: [(MarkdownSyntax.InlineKind, String, Int)] = [
            (.bold, "ğüş", 2),
            (.italic, "it", 2),
            (.bold, "ub", 2),
            (.italic, "ui", 2),
            (.inlineCode, "code", 2),
            (.strikethrough, "del", 2),
            (.link(url: URL(string: Sample.httpsURL)), "Spec", 2),
            // Unsafe Markdown links preserve empty `syntaxRanges` so non-http(s) targets cannot be hidden.
            (.link(url: nil), "Bad", 0),
            (.link(url: MarkdownSyntax.safeHTTPURL(from: Sample.httpURL)), Sample.httpURL, 0),
            (.link(url: MarkdownSyntax.safeHTTPURL(from: Sample.ipv6LoopbackURL)), Sample.ipv6LoopbackURL, 0),
        ]
        XCTAssertEqual(spans.count, expected.count)
        for (span, target) in zip(spans, expected) {
            XCTAssertEqual(span.kind, target.0)
            XCTAssertEqual(slice(line, span.contentRange), target.1)
            XCTAssertEqual(span.syntaxRanges.count, target.2)
        }
    }

    func testInlineScannerRejectsUnmatchedAndSpacedDelimiters() throws {
        // Test each malformed/unclosed construct on its own line so separate cases cannot close each other.
        let unmatchedCases = [
            "*unclosed italic * still open",
            "**unclosed bold",
            "** spaced bold **",
            "``",
            "`unclosed code",
            "~~unclosed strike ~~ still open",
            "[unclosed label](no-scheme",
            "[empty]()",
        ]
        for sample in unmatchedCases {
            let spans = try XCTUnwrap(parse(sample).first).inlineSpans
            XCTAssertTrue(spans.isEmpty, "Expected zero spans for malformed input: \(sample)")
        }

        // An unclosed Markdown link still lets its valid bare URL match outside the broken link syntax.
        let brokenLink = "[broken](https://example.com"
        let brokenSpans = try XCTUnwrap(parse(brokenLink).first).inlineSpans
        XCTAssertEqual(brokenSpans.count, 1)
        XCTAssertEqual(brokenSpans[0].kind, .link(url: URL(string: "https://example.com")))
    }

    func testSafeHTTPURLAllowlistEnforcesStrictSchemeAndHost() throws {
        let https = try XCTUnwrap(URL(string: Sample.httpsURL))
        XCTAssertEqual(MarkdownSyntax.safeHTTPURL(https), https)
        XCTAssertEqual(MarkdownSyntax.safeHTTPURL(from: Sample.httpURL)?.absoluteString, Sample.httpURL)
        XCTAssertEqual(MarkdownSyntax.safeHTTPURL(from: Sample.upperHTTPSURL)?.absoluteString, Sample.upperHTTPSURL)
        XCTAssertEqual(MarkdownSyntax.safeHTTPURL(from: Sample.ipv6LoopbackURL)?.absoluteString, Sample.ipv6LoopbackURL)

        let fileURL = try XCTUnwrap(URL(string: "file:///etc/passwd"))
        XCTAssertNil(MarkdownSyntax.safeHTTPURL(fileURL))
        for raw in Sample.rejectedRawURLs {
            XCTAssertNil(MarkdownSyntax.safeHTTPURL(from: raw), "Expected strict allowlist to reject \(raw)")
        }
    }

    // MARK: - Editing Transforms

    func testToggleTaskAtLineAndToggleCheckboxMinimalPatches() throws {
        let doc = "# Title\n- [ ] first\n- [x] second\n  - bullet\n  plain"

        let checkEdit = try XCTUnwrap(MarkdownSyntax.toggleTaskAtLine(in: doc, lineIndex: 1))
        XCTAssertNil(checkEdit.selection)
        XCTAssertFalse(checkEdit.scrollsToSelection)
        XCTAssertEqual(checkEdit.replacement, "x")
        XCTAssertEqual(apply(checkEdit, to: doc), "# Title\n- [x] first\n- [x] second\n  - bullet\n  plain")

        XCTAssertEqual(try XCTUnwrap(MarkdownSyntax.toggleTaskAtLine(in: doc, lineIndex: 2)).replacement, " ")
        XCTAssertNil(MarkdownSyntax.toggleTaskAtLine(in: doc, lineIndex: 0))
        XCTAssertNil(MarkdownSyntax.toggleTaskAtLine(in: doc, lineIndex: 99))

        XCTAssertNil(MarkdownSyntax.toggleCheckbox(in: doc, atUTF16Location: 2))
        let bulletOffset = (doc as NSString).range(of: "bullet").location
        let bulletToTask = try XCTUnwrap(MarkdownSyntax.toggleCheckbox(in: doc, atUTF16Location: bulletOffset))
        XCTAssertEqual(apply(bulletToTask, to: doc), "# Title\n- [ ] first\n- [x] second\n  - [ ] bullet\n  plain")

        let plainOffset = (doc as NSString).range(of: "plain").location
        let paraToTask = try XCTUnwrap(MarkdownSyntax.toggleCheckbox(in: doc, atUTF16Location: plainOffset))
        XCTAssertEqual(apply(paraToTask, to: doc), "# Title\n- [ ] first\n- [x] second\n  - bullet\n  - [ ] plain")
    }

    func testExpandBracketTaskOnSpaceRespectsIndentAndCodeFences() throws {
        let leading = "[]buy milk"
        let edit = try XCTUnwrap(MarkdownSyntax.expandBracketTaskOnSpace(in: leading, atUTF16Location: 2))
        XCTAssertEqual(apply(edit, to: leading), "- [ ] buy milk")
        XCTAssertEqual(edit.selection, NSRange(location: 6, length: 0))

        let indented = "  []sub"
        let indentEdit = try XCTUnwrap(MarkdownSyntax.expandBracketTaskOnSpace(in: indented, atUTF16Location: 4))
        XCTAssertEqual(apply(indentEdit, to: indented), "  - [ ] sub")
        XCTAssertEqual(indentEdit.selection, NSRange(location: 8, length: 0))

        XCTAssertNil(MarkdownSyntax.expandBracketTaskOnSpace(in: "foo []", atUTF16Location: 6))
        XCTAssertNil(MarkdownSyntax.expandBracketTaskOnSpace(in: "```\n[]", atUTF16Location: 6))
    }

    func testContinueListOnReturnContinuesAndClearsEmptyPrefixes() throws {
        let checkedTask = "  - [x] done"
        let nextTask = try XCTUnwrap(
            MarkdownSyntax.continueListOnReturn(in: checkedTask, selection: NSRange(location: checkedTask.utf16.count, length: 0))
        )
        XCTAssertEqual(apply(nextTask, to: checkedTask), "  - [x] done\n  - [ ] ")

        let ordered = "9. ninth"
        let nextOrdered = try XCTUnwrap(
            MarkdownSyntax.continueListOnReturn(in: ordered, selection: NSRange(location: ordered.utf16.count, length: 0))
        )
        XCTAssertEqual(apply(nextOrdered, to: ordered), "9. ninth\n10. ")

        let emptyBullet = "  * "
        let cleared = try XCTUnwrap(
            MarkdownSyntax.continueListOnReturn(in: emptyBullet, selection: NSRange(location: emptyBullet.utf16.count, length: 0))
        )
        XCTAssertEqual(apply(cleared, to: emptyBullet), "")
        XCTAssertEqual(cleared.selection, NSRange(location: 0, length: 0))

        XCTAssertNil(MarkdownSyntax.continueListOnReturn(in: ordered, selection: NSRange(location: 0, length: 2)))
        XCTAssertNil(MarkdownSyntax.continueListOnReturn(in: ordered, selection: NSRange(location: 1, length: 0)))
    }

    func testIndentLinesIndentsOutdentsAndPreservesSurrogateSelection() throws {
        let doc = "🚀 one\n  two\n\tthree"
        let full = NSRange(location: 0, length: (doc as NSString).length)
        let indentEdit = try XCTUnwrap(MarkdownSyntax.indentLines(in: doc, selection: full, outdent: false))
        XCTAssertEqual(apply(indentEdit, to: doc), "  🚀 one\n    two\n  \tthree")

        let outdentEdit = try XCTUnwrap(MarkdownSyntax.indentLines(in: doc, selection: full, outdent: true))
        XCTAssertEqual(apply(outdentEdit, to: doc), "🚀 one\ntwo\nthree")
        XCTAssertEqual(outdentEdit.selection, NSRange(location: 0, length: ("🚀 one\ntwo\nthree" as NSString).length))

        XCTAssertNil(MarkdownSyntax.indentLines(in: "plain", selection: NSRange(location: 2, length: 0), outdent: true))
    }

    func testWrapInlineTogglesEmptyWrappedOuterAndInnerSelections() {
        let emptyInsert = MarkdownSyntax.wrapInline(in: "hello", selection: NSRange(location: 5, length: 0), marker: "**")
        XCTAssertEqual(apply(emptyInsert, to: "hello"), "hello****")
        XCTAssertEqual(emptyInsert.selection, NSRange(location: 7, length: 0))

        let wrap = MarkdownSyntax.wrapInline(in: "hello world", selection: NSRange(location: 6, length: 5), marker: "**")
        let wrappedText = apply(wrap, to: "hello world")
        XCTAssertEqual(wrappedText, "hello **world**")
        XCTAssertEqual(wrap.selection, NSRange(location: 8, length: 5))

        // Unwrap both when selection sits inside surrounding markers and when it includes them.
        let unwrapOuter = MarkdownSyntax.wrapInline(in: wrappedText, selection: NSRange(location: 8, length: 5), marker: "**")
        XCTAssertEqual(apply(unwrapOuter, to: wrappedText), "hello world")
        XCTAssertEqual(unwrapOuter.selection, NSRange(location: 6, length: 5))

        let unwrapInner = MarkdownSyntax.wrapInline(in: wrappedText, selection: NSRange(location: 6, length: 9), marker: "**")
        XCTAssertEqual(apply(unwrapInner, to: wrappedText), "hello world")
        XCTAssertEqual(unwrapInner.selection, NSRange(location: 6, length: 5))

        let emptyMarker = MarkdownSyntax.wrapInline(in: "hello", selection: NSRange(location: 1, length: 2), marker: "")
        XCTAssertEqual(emptyMarker.replacement, "")
        XCTAssertEqual(emptyMarker.selection, NSRange(location: 1, length: 2))
    }

    // MARK: - Task Summary & Monotonic-Stack Task Tree Clearing

    func testTaskSummaryAndClearCompletedTasksPreserveCheckedParentsWithUncheckedSubtrees() {
        let doc = [
            "- [x] Done leaf with note",
            "  indented note removed with leaf",
            "",
            "- [x] Checked parent kept because child is open",
            "  - [ ] Open child blocks clearing parent",
            "  - [x] Done nested sibling clears",
            "",
            "- [ ] Open parent stays",
            "\t- [x] Tab-indented done child clears",
            "",
            "- [x] Done parent with done child",
            "  - [x] Done child clears with parent",
        ].joined(separator: "\n")

        let units = Array(doc.utf16)
        let lines = MarkdownSyntax.parse(units: units, includeInline: false)
        let summaryFromText = MarkdownSyntax.taskSummary(in: doc)
        XCTAssertEqual(summaryFromText, MarkdownSyntax.taskSummary(units: units, lines: lines))
        // 8 total tasks, 6 completed; checked parent with open child is NOT clearable -> 5 clearable.
        XCTAssertEqual(summaryFromText, MarkdownSyntax.TaskSummary(completed: 6, total: 8, clearable: 5))

        let cleared = MarkdownSyntax.clearCompletedTasks(in: doc)
        XCTAssertEqual(cleared.removedCount, 5)
        XCTAssertEqual(
            cleared.text,
            [
                "- [x] Checked parent kept because child is open",
                "  - [ ] Open child blocks clearing parent",
                "",
                "- [ ] Open parent stays",
            ].joined(separator: "\n")
        )

        // Running clear again when only the protected parent remains is a no-op.
        let secondPass = MarkdownSyntax.clearCompletedTasks(in: cleared.text)
        XCTAssertEqual(secondPass.removedCount, 0)
        XCTAssertEqual(secondPass.text, cleared.text)
    }

    // MARK: - Test Helpers

    private func parse(_ text: String, includeInline: Bool = true) -> [MarkdownSyntax.LineInfo] {
        MarkdownSyntax.parse(units: Array(text.utf16), includeInline: includeInline)
    }

    private func slice(_ text: String, _ range: NSRange) -> String {
        (text as NSString).substring(with: range)
    }

    private func apply(_ edit: MarkdownSyntax.TextEdit, to text: String) -> String {
        (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
    }
}
