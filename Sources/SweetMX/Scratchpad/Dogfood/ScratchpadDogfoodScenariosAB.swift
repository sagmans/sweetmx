// Real-app dogfood scenarios for Group A (Empty/Chrome/Backdrops) and Group B (Tasks & Checkboxes).
//
// Drives live `ScratchpadPanel` and `ScratchpadTextView` instances across sizes, appearances,
// backdrops, keystrokes, checkbox clicks, hanging indents, completed rich text, and `Clear Done`.

#if DEBUG
    import AppKit
    import Foundation

    /// Group A (Empty State, Chrome, Liquid Glass Contrast) and Group B (Tasks & Checkboxes) scenarios.
    enum ScratchpadDogfoodScenariosAB {
        static let minSize = CGSize(width: 320, height: 420)
        static let defaultSize = ScratchpadTokens.Layout.defaultSize
        static let wideSize = CGSize(width: 680, height: 640)

        static func runAll(on harness: ScratchpadDogfoodHarness) async {
            await runGroupA(on: harness)
            await runGroupB(on: harness)
        }

        // MARK: - Group A: Empty, Placeholder, Chrome & Backdrops

        private static func runGroupA(on harness: ScratchpadDogfoodHarness) async {
            await runEmptyScenario(id: "A01_empty_default_dark", title: "Empty state, placeholder & chrome (440x520 Dark)", dark: true, on: harness)
            await runEmptyScenario(id: "A02_empty_default_light", title: "Empty state, placeholder & chrome (440x520 Light)", dark: false, on: harness)
            await runMinWidthChrome(id: "A03_min_width_chrome_dark", title: "Min-width chrome with Clear Done (320x420 Dark)", dark: true, on: harness)
            await runMinWidthChrome(id: "A04_min_width_chrome_light", title: "Min-width chrome with Clear Done (320x420 Light)", dark: false, on: harness)
            await runWidePanel(on: harness)
            await runBusyBackdropContrast(on: harness)
        }

        private static func runEmptyScenario(id: String, title: String, dark: Bool, on harness: ScratchpadDogfoodHarness) async {
            await harness.runScenario(id: id, group: "A", title: title, size: defaultSize, dark: dark) {
                await harness.loadDocument("")
                let placeholderFrame = ScratchpadDogfoodFrameRegistry.shared.frame(for: .placeholder)
                let emptyCaret = ScratchpadDogfoodMetrics.caretRect(in: harness.textView, atUTF16: 0).map {
                    ScratchpadDogfoodMetrics.panelTopLeftRect(fromTextViewRect: $0, in: harness.textView, panel: harness.panel)
                }
                let placeholderZone: [DogfoodContrastZone] = placeholderFrame.map { frame in
                    let bg = CGRect(x: frame.minX, y: frame.maxY + 18, width: 140, height: 18)
                    return [DogfoodContrastZone(name: "placeholder", textRect: frame, backgroundRect: bg, isDarkAppearance: dark, minRatio: ScratchpadDogfoodThreshold.minPlaceholderContrastRatio)]
                } ?? []
                let shot = await harness.captureScreenshot(named: id, contrastZones: placeholderZone)

                await harness.typeText("W")
                let firstGlyph = ScratchpadDogfoodMetrics.firstLineVisualTextRect(in: harness.textView, atUTF16: 0).map {
                    ScratchpadDogfoodMetrics.panelTopLeftRect(fromTextViewRect: $0, in: harness.textView, panel: harness.panel)
                }
                await harness.loadDocument("")

                var metrics = ScratchpadDogfoodMetrics.measurePlaceholderVsFirstLine(
                    placeholderFrame: placeholderFrame,
                    firstTypedGlyphPanelRect: firstGlyph,
                    emptyCaretPanelRect: emptyCaret
                )
                metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureChromeFit(expectBadge: false, expectClearDone: false))
                metrics.append(contentsOf: shot.metrics)
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runMinWidthChrome(id: String, title: String, dark: Bool, on harness: ScratchpadDogfoodHarness) async {
            await harness.runDocumentScenario(
                id: id,
                group: "A",
                title: title,
                doc: "- [x] Ship alignment fixes\n- [ ] Verify narrow footer fit",
                size: minSize,
                dark: dark
            ) {
                ScratchpadDogfoodMetrics.measureChromeFit(expectBadge: true, expectClearDone: true)
                    + ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
            }
        }

        private static func runWidePanel(on harness: ScratchpadDogfoodHarness) async {
            let doc = "# Wide Layout Check\n\n- [ ] Long task filling a 680pt wide panel cleanly without awkward margins or card overflow.\n\n```swift\nlet wideCard = ScratchpadFrame(relX: 0.92, relY: 0.16, width: 680, height: 640)\n```\n\nFooter stays balanced."
            await harness.runDocumentScenario(
                id: "A05_wide_panel_dark",
                group: "A",
                title: "Wide panel layout & card alignment (680x640 Dark)",
                doc: doc,
                size: wideSize,
                dark: true
            ) {
                ScratchpadDogfoodMetrics.measureChromeFit(expectBadge: true, expectClearDone: false)
                    + ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 1, expectInactiveFencesCollapsed: true)
            }
        }

        private static func runBusyBackdropContrast(on harness: ScratchpadDogfoodHarness) async {
            let id = "A06_busy_backdrop_contrast"
            guard harness.shouldRun(id) else { return }
            let doc = "# Glass Readability\n\nBody text remains sharp over busy wallpaper patterns.\n- [ ] Active task item with **bold** and `code`\n> Quoted reminder line\n\n```swift\nlet contrast = verifyLiquidGlass()\n```"
            var shots: [String] = []
            var metrics: [DogfoodMetricJSON] = []
            for (suffix, dark, backdrop) in [("dark", true, ScratchpadDogfoodBackdrop.busyDark), ("light", false, ScratchpadDogfoodBackdrop.busyLight)] {
                await harness.configure(size: defaultSize, dark: dark, backdrop: backdrop)
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let zones = [
                    harness.makeContrastZone(name: "\(suffix)_heading", forUTF16Line: 0, isDark: dark),
                    harness.makeContrastZone(name: "\(suffix)_body", forUTF16Line: 2, isDark: dark),
                    harness.makeContrastZone(name: "\(suffix)_code", forUTF16Line: 7, isDark: dark),
                ].compactMap(\.self)
                let shot = await harness.captureScreenshot(named: "\(id)_\(suffix)", contrastZones: zones)
                if let p = shot.path {
                    shots.append(p)
                }
                metrics.append(contentsOf: shot.metrics)
            }
            harness.recordScenario(id: id, group: "A", title: "Liquid Glass WCAG contrast over busy Dark & Light backdrops", screenshots: shots, metrics: metrics)
        }

        // MARK: - Group B: Tasks, Checkboxes, Nesting & Clear Done

        private static func runGroupB(on harness: ScratchpadDogfoodHarness) async {
            await runTaskVerticalAlignment(on: harness)
            await runTaskHorizontalJitter(on: harness)
            await runTaskAuthoringShortcuts(on: harness)
            await runTaskWrappedIndentDepths(on: harness)
            await runTaskEmptyLineCaret(on: harness)
            await runTaskClickHitTesting(on: harness)
            await runTaskCompletedRichUnicode(on: harness)
            await runTaskClearDoneSubtrees(on: harness)
            await runTaskLightMode(on: harness)
            await runTaskMinWidthWrapping(on: harness)
        }

        private static func runTaskVerticalAlignment(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            - [ ] First-line unchecked task
            - [x] Middle completed task
            - [ ] Wrapped multi-line task whose body wraps onto two or three lines to prove first-line optical centering
            - [ ] EOF last-line task without trailing newline
            """
            await harness.runDocumentScenario(
                id: "B01_task_vertical_alignment",
                group: "B",
                title: "Checkbox optical vertical alignment across first, middle, wrapped & EOF tasks",
                doc: doc
            ) {
                ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
                    + ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView)
            }
        }

        private static func runTaskHorizontalJitter(on harness: ScratchpadDogfoodHarness) async {
            let id = "B02_task_horizontal_toggle_jitter"
            await harness.runScenario(id: id, group: "B", title: "Zero horizontal body jitter on Cmd+Return & click toggle") {
                await harness.loadDocument("- [ ] Toggle without horizontal drift\n- [ ] Second task line", selection: NSRange(location: 8, length: 0))
                let beforeX = ScratchpadDogfoodMetrics.firstLineVisualTextRect(in: harness.textView, atUTF16: 6)?.minX ?? 0
                await harness.triggerShortcut(.toggleTask)
                let afterCmdX = ScratchpadDogfoodMetrics.firstLineVisualTextRect(in: harness.textView, atUTF16: 6)?.minX ?? 0
                let checkedAfterCmd = harness.textView.string.hasPrefix("- [x] ")
                if let target = harness.textView.debugGeometrySnapshot().checkboxTargets.first {
                    await harness.clickTextView(at: NSPoint(x: target.boxRect.midX, y: target.boxRect.midY))
                }
                let afterClickX = ScratchpadDogfoodMetrics.firstLineVisualTextRect(in: harness.textView, atUTF16: 6)?.minX ?? 0
                let uncheckedAfterClick = harness.textView.string.hasPrefix("- [ ] ")
                let jitter = max(abs(afterCmdX - beforeX), abs(afterClickX - beforeX))
                let shot = await harness.captureScreenshot(named: id)
                var metrics = [
                    DogfoodMetricJSON(name: "checkbox.toggle_jitter_x", passed: jitter <= ScratchpadDogfoodThreshold.checkboxToggleMaxJitterX, value: Double(jitter), threshold: "<= 0.25", unit: "pt", detail: String(format: "before=%.2f cmd=%.2f click=%.2f", beforeX, afterCmdX, afterClickX)),
                    DogfoodMetricJSON(name: "checkbox.cmd_return_toggled", passed: checkedAfterCmd, value: checkedAfterCmd ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "checkbox.click_toggled_back", passed: uncheckedAfterClick, value: uncheckedAfterClick ? 1 : 0, threshold: "== 1", unit: "bool"),
                ]
                metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView))
                metrics.append(contentsOf: shot.metrics)
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runTaskAuthoringShortcuts(on harness: ScratchpadDogfoodHarness) async {
            let id = "B03_task_bracket_space_and_shortcuts"
            await harness.runScenario(id: id, group: "B", title: "Live []+Space expansion, Return continuation, empty clear & asterisk tasks") {
                await harness.loadDocument("")
                await harness.typeText("[] First via brackets")
                await harness.pressReturn()
                await harness.typeText("Second continued")
                await harness.triggerShortcut(.toggleTask)
                await harness.pressReturn()
                await harness.pressReturn()
                await harness.typeText("* [ ] Asterisk task")
                let expected = "- [ ] First via brackets\n- [x] Second continued\n* [ ] Asterisk task"
                let exactMatch = harness.textView.string == expected
                let shot = await harness.captureScreenshot(named: id)
                var metrics = [DogfoodMetricJSON(name: "task.authoring_exact_text", passed: exactMatch, value: exactMatch ? 1 : 0, threshold: "== 1", unit: "bool", detail: exactMatch ? "matched" : "got: \(harness.textView.string)")]
                metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView))
                metrics.append(contentsOf: shot.metrics)
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runTaskWrappedIndentDepths(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            - [ ] Depth 0 task with enough words to wrap cleanly across multiple lines without drifting right
              - [ ] Depth 2 nested subtask wrapping onto a second line aligned directly beneath line one
                - [ ] Depth 4 nested subtask wrapping onto a second line aligned directly beneath line one
                  - [ ] Depth 6 nested subtask wrapping onto a second line aligned directly beneath line one
                    - [ ] Depth 8 nested subtask wrapping onto a second line aligned directly beneath line one
                            - [ ] Depth 16 deep task wrapping cleanly inside the panel width
                                - [ ] Depth 20 clamped task stays readable without collapsing to zero width
            """
            await harness.runDocumentScenario(
                id: "B04_task_wrapped_indent_depths",
                group: "B",
                title: "Wrapped task hanging indent at depths 0, 2, 4, 6, 8, 16, 20",
                doc: doc
            ) {
                ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
                    + ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView)
            }
        }

        private static func runTaskEmptyLineCaret(on harness: ScratchpadDogfoodHarness) async {
            let doc = "- [ ] \n- [ ] Populated task\n- [ ] "
            await harness.runDocumentScenario(
                id: "B05_task_empty_line_and_caret",
                group: "B",
                title: "Empty task line checkbox alignment & caret height",
                doc: doc,
                selection: NSRange(location: (doc as NSString).length, length: 0)
            ) {
                let caretH = ScratchpadDogfoodMetrics.caretRect(in: harness.textView, atUTF16: (doc as NSString).length)?.height ?? 0
                return [DogfoodMetricJSON(name: "task.empty_caret_height", passed: caretH >= ScratchpadDogfoodThreshold.minCaretHeight, value: Double(caretH), threshold: ">= 14.0", unit: "pt")]
                    + ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
            }
        }

        private static func runTaskClickHitTesting(on harness: ScratchpadDogfoodHarness) async {
            let id = "B06_task_click_hit_testing"
            await harness.runScenario(id: id, group: "B", title: "Checkbox acceptsFirstMouse, hover cursor & hit-rect precision") {
                let doc = "- [ ] First wrapped task with enough body text to wrap onto two visible lines cleanly\n- [ ] Second task for hit testing"
                await harness.loadDocument(doc, selection: NSRange(location: (doc as NSString).length, length: 0))
                let acceptsFirst = harness.textView.acceptsFirstMouse(for: nil)
                var hoverHand = false
                var clickedFirst = false
                var missedBodyNoToggle = false
                if let first = harness.textView.debugGeometrySnapshot().checkboxTargets.first {
                    hoverHand = harness.hoverTextView(at: NSPoint(x: first.boxRect.midX, y: first.boxRect.midY)) == NSCursor.pointingHand
                    await harness.clickTextView(at: NSPoint(x: first.boxRect.midX, y: first.boxRect.midY))
                    clickedFirst = harness.textView.string.hasPrefix("- [x] ")
                    await harness.clickTextView(at: NSPoint(x: first.boxRect.maxX + 60, y: first.boxRect.midY))
                    missedBodyNoToggle = harness.textView.string.hasPrefix("- [x] ")
                }
                let shot = await harness.captureScreenshot(named: id)
                let metrics = [
                    DogfoodMetricJSON(name: "checkbox.accepts_first_mouse", passed: acceptsFirst, value: acceptsFirst ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "checkbox.hover_pointing_hand", passed: hoverHand, value: hoverHand ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "checkbox.click_wrapped_toggles", passed: clickedFirst, value: clickedFirst ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "checkbox.body_click_no_toggle", passed: missedBodyNoToggle, value: missedBodyNoToggle ? 1 : 0, threshold: "== 1", unit: "bool"),
                ] + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runTaskCompletedRichUnicode(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            - [x] Completed with **bold**, *italic*, `inlineCode()`, [docs](https://example.com), ~~strike~~
            - [x] Türkçe karakterler: ğüşöçıİ ÖÇŞĞÜ ve emoji 🚀✅🧪
            - [ ] Active item with **bold**, *italic*, `let x = 1`, and ğüşöçıİ 🚀
            """
            await harness.runDualAppearanceScenario(
                id: "B07_task_completed_rich_unicode",
                group: "B",
                title: "Completed tasks with rich inline formatting, Turkish diacritics & emoji",
                doc: doc,
                caretAtEnd: true
            ) { _ in
                ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
            }
        }

        private static func runTaskClearDoneSubtrees(on harness: ScratchpadDogfoodHarness) async {
            let id = "B08_task_clear_done_subtrees"
            await harness.runScenario(id: id, group: "B", title: "Clear Done subtree preservation and single-step Undo") {
                let doc = """
                - [x] Parent kept because child is open
                  - [ ] Open subtask keeps parent
                - [x] Clearable parent
                  - [x] Clearable child
                - [x] Clearable leaf
                - [ ] Remaining open task
                """
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let beforeSummary = harness.controller.model.taskSummary
                harness.controller.model.clearDoneTasks()
                await harness.settleLayout()
                let expectedAfter = "- [x] Parent kept because child is open\n  - [ ] Open subtask keeps parent\n- [ ] Remaining open task"
                let clearOK = harness.textView.string == expectedAfter && beforeSummary.clearable == 3
                await harness.undo()
                let undoOK = harness.textView.string == doc
                let shot = await harness.captureScreenshot(named: id)
                let metrics = [
                    DogfoodMetricJSON(name: "clear_done.subtree_preservation", passed: clearOK, value: clearOK ? 1 : 0, threshold: "== 1", unit: "bool", detail: "clearable=\(beforeSummary.clearable)"),
                    DogfoodMetricJSON(name: "clear_done.undo_restores", passed: undoOK, value: undoOK ? 1 : 0, threshold: "== 1", unit: "bool"),
                ] + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runTaskLightMode(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            - [ ] Unchecked Light-mode task with crisp outline
            - [x] Checked Light-mode task with dimmed strikethrough
              - [ ] Nested Light-mode task wrapping across two lines for visual verification
            - [ ] Final Light-mode task at EOF
            """
            await harness.runDocumentScenario(
                id: "B09_task_light_mode",
                group: "B",
                title: "Tasks & checkboxes in Light mode over Liquid Glass",
                doc: doc,
                dark: false,
                contrastLines: [("light_task", 0)]
            ) {
                ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
                    + ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView)
            }
        }

        private static func runTaskMinWidthWrapping(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            - [ ] Top-level wrapped task at 320pt narrow panel width
              - [ ] Nested depth-2 wrapped task at 320pt narrow panel width
                - [x] Nested depth-4 completed wrapped task at 320pt
            """
            await harness.runDocumentScenario(
                id: "B10_task_min_width_wrapping",
                group: "B",
                title: "Nested wrapped tasks at narrowest 320pt panel width",
                doc: doc,
                size: minSize
            ) {
                ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView)
                    + ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView)
                    + ScratchpadDogfoodMetrics.measureChromeFit(expectBadge: true, expectClearDone: true)
            }
        }
    }
#endif
