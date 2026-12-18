// Real-app dogfood scenarios for Group C (Bullets & Ordered Lists) and Group D (Multi-Line Code Fences).
//
// Proves exact hanging-indent alignment across list kinds and digit widths, plus inactive/active
// code fence behavior, card separation, padding, incremental parity, 4-backtick fences, and scrolling.

#if DEBUG
    import AppKit
    import Foundation

    /// Group C (Bullets & Ordered Lists) and Group D (Multi-Line Fenced Code Blocks) scenarios.
    enum ScratchpadDogfoodScenariosCD {
        private enum SampleConst {
            static let tallBlockLines = 40
            static let tallMidScrollFraction: CGFloat = 0.5
        }

        static func runAll(on harness: ScratchpadDogfoodHarness) async {
            await runGroupC(on: harness)
            await runGroupD(on: harness)
        }

        // MARK: - Group C: Bullets & Ordered Lists

        private static func runGroupC(on harness: ScratchpadDogfoodHarness) async {
            await harness.runDocumentScenario(
                id: "C01_bullets_markers_and_wrapping",
                group: "C",
                title: "Dash, asterisk, plus & tab-indented bullet wrapping across depths 0–8",
                doc: """
                - Dash bullet depth 0 with enough words to wrap onto a second line aligned strictly under Dash
                  * Asterisk bullet depth 2 wrapping cleanly onto a second line under Asterisk
                    + Plus bullet depth 4 wrapping cleanly onto a second line under Plus
                      - Depth 6 nested bullet wrapping cleanly onto a second line under Depth
                        - Depth 8 nested bullet wrapping cleanly onto a second line under Depth
                \t- Tab-indented bullet wrapping cleanly onto a second line aligned strictly under Tab-indented
                 \t- Mixed space-tab bullet wrapping cleanly onto a second line aligned strictly under Mixed
                """
            ) {
                ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView)
            }

            await harness.runDocumentScenario(
                id: "C02_ordered_lists_digit_widths",
                group: "C",
                title: "Ordered list 1-, 2-, and 3-digit hanging indent alignment",
                doc: """
                1. Single-digit ordered item wrapping cleanly onto a second line aligned directly beneath Single-digit
                9. Ninth item wrapping cleanly onto a second line aligned directly beneath Ninth
                10. Two-digit tenth item wrapping cleanly onto a second line aligned directly beneath Two-digit
                99. Ninety-ninth item wrapping cleanly onto a second line aligned directly beneath Ninety-ninth
                100. Three-digit hundredth item wrapping cleanly onto a second line aligned directly beneath Three-digit
                  10. Indented two-digit item wrapping cleanly onto a second line aligned directly beneath Indented
                """
            ) {
                ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView)
            }

            await runListReturnAndTab(on: harness)

            await harness.runDocumentScenario(
                id: "C04_lists_light_mode",
                group: "C",
                title: "Bullets & ordered lists in Light mode",
                doc: """
                - Bullet item wrapping cleanly in Light mode across two full lines
                  - Nested bullet item wrapping cleanly in Light mode across two lines
                1. First ordered item wrapping cleanly in Light mode across two lines
                10. Tenth ordered item wrapping cleanly in Light mode across two lines
                """,
                dark: false
            ) {
                ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView)
            }
        }

        private static func runListReturnAndTab(on harness: ScratchpadDogfoodHarness) async {
            let id = "C03_list_return_and_tab_indent"
            await harness.runScenario(id: id, group: "C", title: "Ordered Return 9->10->11 continuation and Tab/Shift+Tab") {
                await harness.loadDocument("9. Ninth")
                await harness.pressReturn()
                await harness.typeText("Tenth")
                await harness.pressTab()
                await harness.pressReturn()
                await harness.typeText("Eleventh")
                await harness.pressTab(shift: true)
                let expected = "9. Ninth\n  10. Tenth\n11. Eleventh"
                let exactMatch = harness.textView.string == expected
                let shot = await harness.captureScreenshot(named: id)
                let metrics = [
                    DogfoodMetricJSON.flag("list.return_tab_exact", passed: exactMatch, detail: exactMatch ? "matched" : "got: \(harness.textView.string)"),
                ] + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        // MARK: - Group D: Multi-Line Fenced Code Blocks

        private static func runGroupD(on harness: ScratchpadDogfoodHarness) async {
            await runFenceInactiveVsActive(id: "D01_fence_inactive_vs_active_dark", dark: true, on: harness)
            await runFenceInactiveVsActive(id: "D02_fence_inactive_vs_active_light", dark: false, on: harness)
            await runFenceLiveAuthoring(on: harness)
            await runFenceBlankWrapLookalike(on: harness)
            await runFenceAdjacentBlocks(on: harness)
            await runFenceUnclosedEOF(on: harness)
            await runFenceFourBackticks(on: harness)
            await runFenceDeleteReaddCloser(on: harness)
            await runFenceTall40Scroll(on: harness)
            await runFenceNoLanguageTag(on: harness)
        }

        private static func runFenceInactiveVsActive(id: String, dark: Bool, on harness: ScratchpadDogfoodHarness) async {
            await harness.runScenario(id: id, group: "D", title: "Multi-line fenced code inactive collapse vs active reveal (\(dark ? "Dark" : "Light"))", dark: dark) {
                let doc = """
                Lead paragraph directly above the fenced block.
                ```swift
                struct Point {
                    let x: Double
                    let y: Double
                }
                ```
                Trailing paragraph directly below the fenced block.
                """
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let zones = [
                    ScratchpadDogfoodMetrics.makeContrastZone(name: "code_body", forUTF16Line: 2, in: harness.textView, isDark: dark),
                ].compactMap(\.self)
                let inactiveShot = await harness.captureScreenshot(named: "\(id)_inactive", contrastZones: zones)
                var metrics = ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true) + inactiveShot.metrics

                let fenceLoc = (doc as NSString).range(of: "```swift").location + MarkdownSyntax.Token.doubleMarkerLength
                await harness.moveCaret(toUTF16: fenceLoc)
                let activeFontSize = (harness.textView.textStorage?.attribute(.font, at: fenceLoc, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
                let activeShot = await harness.captureScreenshot(named: "\(id)_active")
                metrics.append(.atLeast("code.active_fence_revealed", value: activeFontSize, minimum: ScratchpadDogfoodThreshold.activeFenceMinFontSize))
                metrics.append(contentsOf: activeShot.metrics)
                await harness.moveCaret(toUTF16: 0)
                return ([inactiveShot.path, activeShot.path].compactMap(\.self), metrics)
            }
        }

        private static func runFenceLiveAuthoring(on harness: ScratchpadDogfoodHarness) async {
            let id = "D03_fence_live_keystroke_authoring"
            await harness.runScenario(id: id, group: "D", title: "Live keystroke authoring of multi-line fenced code & incremental parity") {
                await harness.loadDocument("")
                await harness.typeText("Intro line\n```swift\nlet a = 1\n\n    let b = a + 2\n```\nAfter prose")
                let parityOK = await verifyIncrementalParity(on: harness)
                let shot = await harness.captureScreenshot(named: id)
                let metrics = [DogfoodMetricJSON.flag("code.incremental_parity", passed: parityOK)]
                    + ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true)
                    + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        /// Fixture parameters for declarative Group D fenced-code scenarios.
        private struct FenceDocSpec {
            let id: String
            let title: String
            let doc: String
            var expectedCards = 1
            var expectCollapsed = true
            var caretAtEnd = false
        }

        private static func runFenceDocumentScenario(
            _ spec: FenceDocSpec,
            on harness: ScratchpadDogfoodHarness,
            extraMetrics: () -> [DogfoodMetricJSON] = { [] }
        ) async {
            let selection = spec.caretAtEnd ? NSRange(location: (spec.doc as NSString).length, length: 0) : NSRange(location: 0, length: 0)
            await harness.runDocumentScenario(id: spec.id, group: "D", title: spec.title, doc: spec.doc, selection: selection) {
                extraMetrics()
                    + ScratchpadDogfoodMetrics.measureCodeBlocks(
                        in: harness.textView,
                        expectedCardCount: spec.expectedCards,
                        expectInactiveFencesCollapsed: spec.expectCollapsed
                    )
            }
        }

        private static func runFenceBlankWrapLookalike(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            Prose before code.
            ```markdown
            # Not a heading inside code
            - [ ] Not a task inside code
            > Not a blockquote inside code

                let indentedLongLine = "this_identifier_is_long_enough_to_wrap_cleanly_inside_the_code_card_margins_with_padding"
            **not bold** and [not link](https://example.com)
            ```
            Prose after code.
            """
            await runFenceDocumentScenario(
                FenceDocSpec(
                    id: "D04_fence_internal_blank_and_wrapping",
                    title: "Internal blank lines, wrapping & Markdown lookalikes inside fences",
                    doc: doc
                ),
                on: harness
            ) {
                let snap = harness.textView.debugGeometrySnapshot()
                let zeroTasks = snap.checkboxTargets.isEmpty && harness.controller.model.taskSummary.total == 0
                return [
                    DogfoodMetricJSON.equal("code.no_lookalike_tasks", value: snap.checkboxTargets.count, expected: 0, passed: zeroTasks),
                    .equal("code.no_lookalike_quotes", value: snap.blockquoteBarRects.count, expected: 0),
                ]
            }
        }

        private static func runFenceAdjacentBlocks(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            Adjacent blocks test:
            ```swift
            let first = 1
            ```
            ```python
            second = 2
            ```

            ```bash
            echo third
            ```
            End line.
            """
            await runFenceDocumentScenario(
                FenceDocSpec(
                    id: "D05_fence_adjacent_blocks",
                    title: "Adjacent fenced code blocks (0-blank and 1-blank) render as distinct cards",
                    doc: doc,
                    expectedCards: 3
                ),
                on: harness
            )
        }

        private static func runFenceUnclosedEOF(on harness: ScratchpadDogfoodHarness) async {
            let id = "D06_fence_unclosed_at_eof"
            await harness.runScenario(id: id, group: "D", title: "Unclosed fence at EOF (populated + empty inactive trailing newline)") {
                let doc = "Unclosed block:\n```js\nconst value = 42;\n"
                await harness.loadDocument(doc, selection: NSRange(location: (doc as NSString).length, length: 0))
                let shot = await harness.captureScreenshot(named: id)
                let caretH = ScratchpadDogfoodMetrics.caretRect(in: harness.textView, atUTF16: (doc as NSString).length)?.height ?? 0
                var metrics = [
                    DogfoodMetricJSON.atLeast("code.unclosed_eof_caret_height", value: caretH, minimum: ScratchpadDogfoodThreshold.minCaretHeight),
                ] + ScratchpadDogfoodMetrics.measureCodeBlocks(
                    in: harness.textView,
                    expectedCardCount: 1,
                    expectInactiveFencesCollapsed: false
                ) + shot.metrics

                // Verify an inactive unclosed opening fence followed only by a trailing newline stays visible
                // with full outer clearance, then collapses with incremental parity once code text is typed.
                let emptyUnclosed = "Hello\n```swift\n"
                await harness.loadDocument(emptyUnclosed, selection: NSRange(location: 0, length: 0))
                let openFenceLoc = (emptyUnclosed as NSString).range(of: "```swift").location
                let openFontSize = (harness.textView.textStorage?.attribute(.font, at: openFenceLoc, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
                metrics.append(.atLeast(
                    "empty_unclosed.open_fence_visible",
                    value: openFontSize,
                    minimum: ScratchpadDogfoodThreshold.activeFenceMinFontSize
                ))
                metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureCodeBlocks(
                    in: harness.textView,
                    expectedCardCount: 1,
                    expectInactiveFencesCollapsed: false
                ).map { $0.prefixed(with: "empty_unclosed") })
                await harness.moveCaret(toUTF16: (emptyUnclosed as NSString).length)
                await harness.typeText("let ready = true")
                let parityOK = await verifyIncrementalParity(on: harness)
                metrics.append(.flag("empty_unclosed.typing_incremental_parity", passed: parityOK))
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runFenceFourBackticks(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            Nested fence example:
            ````markdown
            ```swift
            let nested = true
            ```
            ````
            Back to normal text.
            """
            await runFenceDocumentScenario(
                FenceDocSpec(
                    id: "D07_fence_four_backtick_nested",
                    title: "Four-backtick outer fence containing literal 3-backtick lines",
                    doc: doc
                ),
                on: harness
            )
        }

        private static func runFenceDeleteReaddCloser(on harness: ScratchpadDogfoodHarness) async {
            let id = "D08_fence_delete_and_readd_closer"
            await harness.runScenario(id: id, group: "D", title: "Deleting & re-adding closing fence updates downstream tasks cleanly") {
                let doc = "Top\n```swift\nlet x = 1\n```\n- [ ] Task below fence"
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let closeRange = (doc as NSString).range(of: "\n```\n")
                await harness.moveCaret(toUTF16: closeRange.location + MarkdownSyntax.Token.minFenceBackticks + 1)
                await harness.pressBackspace(count: MarkdownSyntax.Token.minFenceBackticks)
                let tasksWhileOpen = harness.controller.model.taskSummary.total
                await harness.typeText("```")
                await harness.moveCaret(toUTF16: 0)
                let tasksAfterReclose = harness.controller.model.taskSummary.total
                let parityOK = await verifyIncrementalParity(on: harness)
                let shot = await harness.captureScreenshot(named: id)
                let metrics = [
                    DogfoodMetricJSON.equal("code.tasks_drop_when_unclosed", value: tasksWhileOpen, expected: 0),
                    .equal("code.tasks_restore_on_reclose", value: tasksAfterReclose, expected: 1),
                    .flag("code.reclose_incremental_parity", passed: parityOK),
                ] + ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true) + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runFenceTall40Scroll(on harness: ScratchpadDogfoodHarness) async {
            let id = "D09_fence_tall_40_lines_scroll"
            await harness.runScenario(id: id, group: "D", title: "40-line tall fenced code block scrolling & plain-text copy") {
                let bodyLines = (1 ... SampleConst.tallBlockLines).map { String(format: "let line%02d = computeStep(%d)", $0, $0) }.joined(separator: "\n")
                let doc = "Tall block header\n```swift\n\(bodyLines)\n```\nTall block footer"
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let topShot = await harness.captureScreenshot(named: "\(id)_top")
                await harness.scrollToFraction(SampleConst.tallMidScrollFraction)
                let midCards = harness.textView.debugGeometrySnapshot().codeBlockCards.count
                let midShot = await harness.captureScreenshot(named: "\(id)_mid")
                await harness.scrollToBottom()
                let bottomCards = harness.textView.debugGeometrySnapshot().codeBlockCards.count
                let bottomShot = await harness.captureScreenshot(named: "\(id)_bottom")

                // Exercise the pasteboard write boundary directly against an isolated pasteboard to confirm
                // raw Markdown export with zero RTF leakage without touching `NSPasteboard.general`.
                let plainOK = await harness.withIsolatedPasteboard { pboard in
                    await harness.setSelection(NSRange(location: 0, length: (doc as NSString).length))
                    let wrote = harness.textView.writeSelection(to: pboard, types: harness.textView.writablePasteboardTypes)
                    return wrote && pboard.string(forType: .string) == doc && pboard.data(forType: .rtf) == nil
                }

                let metrics = [
                    DogfoodMetricJSON.equal("code.tall_mid_card_visible", value: midCards, expected: 1),
                    .equal("code.tall_bottom_card_visible", value: bottomCards, expected: 1),
                    .flag("code.plain_text_copy_exact", passed: plainOK),
                ] + topShot.metrics + midShot.metrics + bottomShot.metrics
                return ([topShot.path, midShot.path, bottomShot.path].compactMap(\.self), metrics)
            }
        }

        private static func runFenceNoLanguageTag(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            ## Untagged Fence
            ```
            plain line one
            plain line two
            ```
            - [ ] Task immediately after untagged fence
            """
            await runFenceDocumentScenario(
                FenceDocSpec(
                    id: "D10_fence_no_language_tag",
                    title: "Untagged ``` code block collapses both fences cleanly with balanced padding",
                    doc: doc
                ),
                on: harness
            ) {
                ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
            }
        }

        /// Compares live incremental storage attributes against a forced full restyle under the same appearance.
        private static func verifyIncrementalParity(on harness: ScratchpadDogfoodHarness) async -> Bool {
            let incrementalFP = ScratchpadDogfoodMetrics.attributeFingerprint(of: harness.textView)
            _ = harness.textView.debugForceFullRestyle()
            await harness.settleLayout()
            let fullFP = ScratchpadDogfoodMetrics.attributeFingerprint(of: harness.textView)
            return incrementalFP == fullFP
        }
    }
#endif
