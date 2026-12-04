// Real-app dogfood scenarios for Group C (Bullets & Ordered Lists) and Group D (Multi-Line Code Fences).
//
// Proves exact hanging-indent alignment across list kinds and digit widths, plus inactive/active
// code fence behavior, card separation, padding, incremental parity, 4-backtick fences, and scrolling.

#if DEBUG
    import AppKit
    import Foundation

    /// Group C (Bullets & Ordered Lists) and Group D (Multi-Line Fenced Code Blocks) scenarios.
    enum ScratchpadDogfoodScenariosCD {
        static func runAll(on harness: ScratchpadDogfoodHarness) async {
            await runGroupC(on: harness)
            await runGroupD(on: harness)
        }

        // MARK: - Group C: Bullets & Ordered Lists

        private static func runGroupC(on harness: ScratchpadDogfoodHarness) async {
            await harness.runDocumentScenario(
                id: "C01_bullets_markers_and_wrapping",
                group: "C",
                title: "Dash, asterisk & plus bullet wrapping across depths 0–8",
                doc: """
                - Dash bullet depth 0 with enough words to wrap onto a second line aligned strictly under Dash
                  * Asterisk bullet depth 2 wrapping cleanly onto a second line under Asterisk
                    + Plus bullet depth 4 wrapping cleanly onto a second line under Plus
                      - Depth 6 nested bullet wrapping cleanly onto a second line under Depth
                        - Depth 8 nested bullet wrapping cleanly onto a second line under Depth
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
                let metrics = [DogfoodMetricJSON(name: "list.return_tab_exact", passed: exactMatch, value: exactMatch ? 1 : 0, threshold: "== 1", unit: "bool", detail: exactMatch ? "matched" : "got: \(harness.textView.string)")] + shot.metrics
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
                let zones = [harness.makeContrastZone(name: "code_body", forUTF16Line: 2, isDark: dark)].compactMap(\.self)
                let inactiveShot = await harness.captureScreenshot(named: "\(id)_inactive", contrastZones: zones)
                var metrics = ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true) + inactiveShot.metrics

                let fenceLoc = (doc as NSString).range(of: "```swift").location + 2
                await harness.moveCaret(toUTF16: fenceLoc)
                let activeFont = harness.textView.textStorage?.attribute(.font, at: fenceLoc, effectiveRange: nil) as? NSFont
                let activeShot = await harness.captureScreenshot(named: "\(id)_active")
                metrics.append(DogfoodMetricJSON(name: "code.active_fence_revealed", passed: (activeFont?.pointSize ?? 0) >= 10, value: Double(activeFont?.pointSize ?? 0), threshold: ">= 10.0", unit: "pt"))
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
                let metrics = [DogfoodMetricJSON(name: "code.incremental_parity", passed: parityOK, value: parityOK ? 1 : 0, threshold: "== 1", unit: "bool")]
                    + ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true)
                    + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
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
            await harness.runDocumentScenario(
                id: "D04_fence_internal_blank_and_wrapping",
                group: "D",
                title: "Internal blank lines, wrapping & Markdown lookalikes inside fences",
                doc: doc
            ) {
                let snap = harness.textView.debugGeometrySnapshot()
                let zeroTasks = snap.checkboxTargets.isEmpty && harness.controller.model.taskSummary.total == 0
                let zeroQuotes = snap.blockquoteBarRects.isEmpty
                return [
                    DogfoodMetricJSON(name: "code.no_lookalike_tasks", passed: zeroTasks, value: Double(snap.checkboxTargets.count), threshold: "== 0", unit: "count"),
                    DogfoodMetricJSON(name: "code.no_lookalike_quotes", passed: zeroQuotes, value: Double(snap.blockquoteBarRects.count), threshold: "== 0", unit: "count"),
                ] + ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true)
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
            await harness.runDocumentScenario(
                id: "D05_fence_adjacent_blocks",
                group: "D",
                title: "Adjacent fenced code blocks (0-blank and 1-blank) render as distinct cards",
                doc: doc
            ) {
                ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 3, expectInactiveFencesCollapsed: true)
            }
        }

        private static func runFenceUnclosedEOF(on harness: ScratchpadDogfoodHarness) async {
            let doc = "Unclosed block:\n```js\nconst value = 42;\n"
            await harness.runDocumentScenario(
                id: "D06_fence_unclosed_at_eof",
                group: "D",
                title: "Unclosed fence at EOF with trailing empty line",
                doc: doc,
                selection: NSRange(location: (doc as NSString).length, length: 0)
            ) {
                let caretH = ScratchpadDogfoodMetrics.caretRect(in: harness.textView, atUTF16: (doc as NSString).length)?.height ?? 0
                return [DogfoodMetricJSON(name: "code.unclosed_eof_caret_height", passed: caretH >= ScratchpadDogfoodThreshold.minCaretHeight, value: Double(caretH), threshold: ">= 14.0", unit: "pt")]
                    + ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: false)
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
            await harness.runDocumentScenario(
                id: "D07_fence_four_backtick_nested",
                group: "D",
                title: "Four-backtick outer fence containing literal 3-backtick lines",
                doc: doc
            ) {
                ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true)
            }
        }

        private static func runFenceDeleteReaddCloser(on harness: ScratchpadDogfoodHarness) async {
            let id = "D08_fence_delete_and_readd_closer"
            await harness.runScenario(id: id, group: "D", title: "Deleting & re-adding closing fence updates downstream tasks cleanly") {
                let doc = "Top\n```swift\nlet x = 1\n```\n- [ ] Task below fence"
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let closeEnd = (doc as NSString).range(of: "\n```\n").location + 4
                await harness.moveCaret(toUTF16: closeEnd)
                await harness.pressBackspace(count: 3)
                let tasksWhileOpen = harness.controller.model.taskSummary.total
                await harness.typeText("```")
                await harness.moveCaret(toUTF16: 0)
                let tasksAfterReclose = harness.controller.model.taskSummary.total
                let parityOK = await verifyIncrementalParity(on: harness)
                let shot = await harness.captureScreenshot(named: id)
                let metrics = [
                    DogfoodMetricJSON(name: "code.tasks_drop_when_unclosed", passed: tasksWhileOpen == 0, value: Double(tasksWhileOpen), threshold: "== 0", unit: "count"),
                    DogfoodMetricJSON(name: "code.tasks_restore_on_reclose", passed: tasksAfterReclose == 1, value: Double(tasksAfterReclose), threshold: "== 1", unit: "count"),
                    DogfoodMetricJSON(name: "code.reclose_incremental_parity", passed: parityOK, value: parityOK ? 1 : 0, threshold: "== 1", unit: "bool"),
                ] + ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true) + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runFenceTall40Scroll(on harness: ScratchpadDogfoodHarness) async {
            let id = "D09_fence_tall_40_lines_scroll"
            await harness.runScenario(id: id, group: "D", title: "40-line tall fenced code block scrolling & plain-text copy") {
                let bodyLines = (1 ... 40).map { String(format: "let line%02d = computeStep(%d)", $0, $0) }.joined(separator: "\n")
                let doc = "Tall block header\n```swift\n\(bodyLines)\n```\nTall block footer"
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let topShot = await harness.captureScreenshot(named: "\(id)_top")
                await harness.scrollToFraction(0.5)
                let midCards = harness.textView.debugGeometrySnapshot().codeBlockRects.count
                let midShot = await harness.captureScreenshot(named: "\(id)_mid")
                await harness.scrollToBottom()
                let bottomCards = harness.textView.debugGeometrySnapshot().codeBlockRects.count
                let bottomShot = await harness.captureScreenshot(named: "\(id)_bottom")

                let pboard = NSPasteboard(name: NSPasteboard.Name("sweetmx.dogfood.\(UUID().uuidString)"))
                await harness.setSelection(NSRange(location: 0, length: (doc as NSString).length))
                let wrote = harness.textView.writeSelection(to: pboard, types: harness.textView.writablePasteboardTypes)
                let plainOK = wrote && pboard.string(forType: .string) == doc && pboard.data(forType: .rtf) == nil
                pboard.releaseGlobally()

                let metrics = [
                    DogfoodMetricJSON(name: "code.tall_mid_card_visible", passed: midCards == 1, value: Double(midCards), threshold: "== 1", unit: "count"),
                    DogfoodMetricJSON(name: "code.tall_bottom_card_visible", passed: bottomCards == 1, value: Double(bottomCards), threshold: "== 1", unit: "count"),
                    DogfoodMetricJSON(name: "code.plain_text_copy_exact", passed: plainOK, value: plainOK ? 1 : 0, threshold: "== 1", unit: "bool"),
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
            await harness.runDocumentScenario(
                id: "D10_fence_no_language_tag",
                group: "D",
                title: "Untagged ``` code block collapses both fences cleanly with balanced padding",
                doc: doc
            ) {
                ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true)
                    + ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
            }
        }

        private static func verifyIncrementalParity(on harness: ScratchpadDogfoodHarness) async -> Bool {
            let incrementalFP = ScratchpadDogfoodMetrics.attributeFingerprint(of: harness.textView)
            _ = harness.textView.debugForceFullRestyle()
            await harness.settleLayout()
            let fullFP = ScratchpadDogfoodMetrics.attributeFingerprint(of: harness.textView)
            return incrementalFP == fullFP
        }
    }
#endif
