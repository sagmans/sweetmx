// Real-app dogfood scenarios for Group E (Headings, Blockquotes, Inline & Links) and Group F (Mixed, Scroll, Persistence & Recovery).
//
// Validates heading rhythm, continuous blockquote bars, inline code pills, zero phantom link gaps,
// caret heights on empty lines, realistic multi-width mixed notes, bottom scroll padding, clipboard
// hardening, 0600 disk round-trips, and all three fail-closed recovery banners.

#if DEBUG
    import AppKit
    import Darwin
    import Foundation

    /// Group E (Headings, Blockquotes, Inline & Links) and Group F (Mixed, Scroll, Persistence & Recovery) scenarios.
    enum ScratchpadDogfoodScenariosEF {
        static let minSize = CGSize(width: 320, height: 420)
        static let defaultSize = ScratchpadTokens.Layout.defaultSize
        static let wideSize = CGSize(width: 680, height: 640)

        static func runAll(on harness: ScratchpadDogfoodHarness) async {
            await runGroupE(on: harness)
            await runGroupF(on: harness)
        }

        // MARK: - Group E: Headings, Blockquotes, Inline Formatting & Links

        private static func runGroupE(on harness: ScratchpadDogfoodHarness) async {
            await runHeadingsRhythm(on: harness)
            await runBlockquotesContinuous(on: harness)
            await runInlineAndCodePills(on: harness)
            await runLinksPhantomWidth(on: harness)
            await runCaretOnEmptyLines(on: harness)
        }

        private static func runHeadingsRhythm(on harness: ScratchpadDogfoodHarness) async {
            let id = "E01_headings_rhythm_and_active"
            guard harness.shouldRun(id) else { return }
            await harness.configure(size: defaultSize, dark: true)
            await harness.loadDocument("Body baseline at line zero", selection: NSRange(location: 0, length: 0))
            let bodyTopY = ScratchpadDogfoodMetrics.firstLineVisualTextRect(in: harness.textView, atUTF16: 0)?.minY ?? 0

            let doc = """
            # Line-Zero Heading Title
            Regular body paragraph underneath H1.
            ## Section Two with **Bold** and `code`
            ### Subsection Three Wrapping Cleanly Across Multiple Lines Inside Panel
            Paragraph at end.
            """
            let endLoc = (doc as NSString).length
            await harness.loadDocument(doc, selection: NSRange(location: endLoc, length: 0))
            let h1TopY = ScratchpadDogfoodMetrics.firstLineVisualTextRect(in: harness.textView, atUTF16: 2)?.minY ?? 0
            let h1ExtraTop = max(0, h1TopY - bodyTopY)
            let storage = harness.textView.textStorage
            let h1Size = (storage?.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
            let h2Size = (storage?.attribute(.font, at: (doc as NSString).range(of: "Section Two").location, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
            let h3Size = (storage?.attribute(.font, at: (doc as NSString).range(of: "Subsection Three").location, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
            let bodySize = ScratchpadStylePalette.shared.bodyFont.pointSize
            let scaleOrdered = h1Size > h2Size && h2Size > h3Size && h3Size > bodySize

            let darkShot = await harness.captureScreenshot(named: "\(id)_dark")
            await harness.configure(size: defaultSize, dark: false)
            await harness.loadDocument(doc, selection: NSRange(location: endLoc, length: 0))
            let lightShot = await harness.captureScreenshot(named: "\(id)_light")

            let metrics = [
                DogfoodMetricJSON(name: "heading.line0_extra_top_offset", passed: h1ExtraTop <= ScratchpadDogfoodThreshold.headingLine0MaxTopDelta, value: Double(h1ExtraTop), threshold: "<= 2.0", unit: "pt", detail: String(format: "h1Top=%.2f bodyTop=%.2f", h1TopY, bodyTopY)),
                DogfoodMetricJSON(name: "heading.scale_hierarchy", passed: scaleOrdered, value: Double(h1Size), threshold: "H1>H2>H3>Body", unit: "pt", detail: String(format: "H1=%.1f H2=%.1f H3=%.1f Body=%.1f", h1Size, h2Size, h3Size, bodySize)),
            ] + darkShot.metrics + lightShot.metrics
            harness.recordScenario(id: id, group: "E", title: "Headings H1–H3 scale, line-0 top rhythm & inline emphasis", screenshots: [darkShot.path, lightShot.path].compactMap(\.self), metrics: metrics)
        }

        private static func runBlockquotesContinuous(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            Lead note above quote.
            > First line of a multi-line continuous blockquote that wraps cleanly across two lines inside the panel
            > Second consecutive quote line sharing one unbroken vertical accent bar
            > Third consecutive quote line ending the first block

            > Separate single-line quote below a blank line.
            """
            await harness.runDualAppearanceScenario(
                id: "E02_blockquotes_continuous_bar",
                group: "E",
                title: "Blockquote continuous accent bar, bar gap & line-height rhythm",
                doc: doc
            ) { _ in
                ScratchpadDogfoodMetrics.measureBlockquotes(in: harness.textView, expectedGroups: 2)
            }
        }

        private static func runInlineAndCodePills(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            Mix of **bold text**, *italic text*, ~~strikethrough~~, and `inline_code()` in one line.
            Multiple pills: `git status`, `make test`, and `ScratchpadStyler` with descenders `gjpqy`.
            Shortcut test word
            """
            await harness.runDualAppearanceScenario(
                id: "E03_inline_formatting_and_code_pills",
                group: "E",
                title: "Inline bold, italic, strikethrough, code pills & Cmd+B toggle",
                doc: doc,
                caretAtEnd: true,
                contrastLine: 0
            ) { isDark in
                guard !isDark else { return [] }
                let range = (harness.textView.string as NSString).range(of: "word")
                harness.textView.setSelectedRange(range)
                _ = harness.textView.handleShortcut(.bold)
                let wrapped = harness.textView.string.contains("**word**")
                _ = harness.textView.handleShortcut(.bold)
                let unwrapped = !harness.textView.string.contains("**word**")
                return [DogfoodMetricJSON(name: "inline.cmd_b_toggle", passed: wrapped && unwrapped, value: (wrapped && unwrapped) ? 1 : 0, threshold: "== 1", unit: "bool")]
            }
        }

        private static func runLinksPhantomWidth(on harness: ScratchpadDogfoodHarness) async {
            let doc = """
            See [SpecDoc](https://example.com/very/long/path/with/many/segments/and/parameters?alpha=1234567890&beta=abcdefghij) NEXTWORD cleanly.
            Unsafe [evil](javascript:alert(1)) and [local](file:///etc/passwd) stay plain text.
            Caret line below.
            """
            await harness.runDocumentScenario(
                id: "E04_links_long_url_phantom_width",
                group: "E",
                title: "Collapsed long-URL link zero phantom width & fail-closed scheme allowlist",
                doc: doc,
                selection: NSRange(location: (doc as NSString).length, length: 0)
            ) {
                let storage = harness.textView.textStorage
                let safeHasLink = (storage?.attribute(.link, at: (doc as NSString).range(of: "SpecDoc").location, effectiveRange: nil) as? URL)?.scheme == "https"
                let evilNoLink = storage?.attribute(.link, at: (doc as NSString).range(of: "evil").location, effectiveRange: nil) == nil
                let localNoLink = storage?.attribute(.link, at: (doc as NSString).range(of: "local").location, effectiveRange: nil) == nil
                return [
                    ScratchpadDogfoodMetrics.measureLinkPhantomGap(in: harness.textView, labelText: "SpecDoc", followingWord: "NEXTWORD"),
                    DogfoodMetricJSON(name: "link.safe_https_linked", passed: safeHasLink, value: safeHasLink ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "link.unsafe_schemes_blocked", passed: evilNoLink && localNoLink, value: (evilNoLink && localNoLink) ? 1 : 0, threshold: "== 1", unit: "bool"),
                ]
            }
        }

        private static func runCaretOnEmptyLines(on harness: ScratchpadDogfoodHarness) async {
            let id = "E05_caret_and_empty_lines"
            await harness.runScenario(id: id, group: "E", title: "Caret height on empty paragraph, heading, quote, task & code lines") {
                let doc = "\n# \n> \n- [ ] \n```\n\n```\n"
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let probes = [0, 3, 6, 13, 18, (doc as NSString).length]
                var minH: CGFloat = .greatestFiniteMagnitude
                for loc in probes {
                    await harness.moveCaret(toUTF16: loc)
                    minH = min(minH, ScratchpadDogfoodMetrics.caretRect(in: harness.textView, atUTF16: loc)?.height ?? 0)
                }
                let shot = await harness.captureScreenshot(named: id)
                let metrics = [DogfoodMetricJSON(name: "caret.min_height_across_empty_lines", passed: minH >= ScratchpadDogfoodThreshold.minCaretHeight, value: Double(minH), threshold: ">= 14.0", unit: "pt")] + shot.metrics
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        // MARK: - Group F: Realistic Mixed Doc, Scrolling, Clipboard, Persistence & Recovery

        private static func runGroupF(on harness: ScratchpadDogfoodHarness) async {
            await runMixedRealisticDoc(on: harness)
            await runLongDoc120Scroll(on: harness)
            await runPlainTextCopyPasteUndo(on: harness)
            await runPersistenceHideReopen(on: harness)
            await runRecoveryBanners(on: harness)
        }

        private static func runMixedRealisticDoc(on harness: ScratchpadDogfoodHarness) async {
            let id = "F01_mixed_realistic_doc_dark_light"
            guard harness.shouldRun(id) else { return }
            let doc = """
            # Release Checklist — Quick Scratchpad

            - [x] Reproduce baseline layout & fence issues with **real-app metrics**
            - [ ] Fix checkbox alignment, `hangingIndent` drift, and [Markdown spec](https://commonmark.org/help/tutorial/01-emphasis.html) gaps
              - [ ] Verify nested subtasks wrap cleanly underneath line one without shifting right
              - [x] Keep Turkish text ğüşöçıİ and emoji ✅ sharp

            > Visual polish matters most when tasks, prose, and code sit together on Liquid Glass.
            > Consecutive quote lines should read as one calm accent bar.

            ```swift
            struct ScratchpadMetrics {
                let checkboxOffsetPt: Double
                let hangingDriftPt: Double
            }
            ```
            ```bash
            make scratchpad-dogfood
            ```

            1. Run `make test` and `make release-check`
            10. Confirm 16/16 benchmark metrics stay within baseline
            """
            var shots: [String] = []
            var metrics: [DogfoodMetricJSON] = []
            let configs: [(String, CGSize, Bool)] = [("320_dark", minSize, true), ("440_dark", defaultSize, true), ("440_light", defaultSize, false), ("680_dark", wideSize, true)]
            for (tag, size, dark) in configs {
                await harness.configure(size: size, dark: dark)
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                let shot = await harness.captureScreenshot(named: "\(id)_\(tag)")
                if let p = shot.path {
                    shots.append(p)
                }
                if tag == "440_dark" || tag == "440_light" {
                    metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView))
                    metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureListHangingIndents(in: harness.textView))
                    metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureBlockquotes(in: harness.textView, expectedGroups: 1))
                } else if tag == "680_dark" {
                    metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureTaskCheckboxes(in: harness.textView))
                    metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureCodeBlocks(in: harness.textView, expectedCardCount: 2, expectInactiveFencesCollapsed: true))
                    metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureBlockquotes(in: harness.textView, expectedGroups: 1))
                }
                metrics.append(contentsOf: ScratchpadDogfoodMetrics.measureChromeFit(expectBadge: true, expectClearDone: true))
                metrics.append(contentsOf: shot.metrics)
            }
            harness.recordScenario(id: id, group: "F", title: "Realistic mixed to-do + code document across 320/440/680 Dark & Light", screenshots: shots, metrics: metrics)
        }

        private static func runLongDoc120Scroll(on harness: ScratchpadDogfoodHarness) async {
            let id = "F02_long_doc_120_lines_scroll"
            await harness.runScenario(id: id, group: "F", title: "120-line document scroll, bottom breathing room & scrolled checkbox click") {
                var lines = ["# 120-Line Scroll Stress Note"]
                for i in 1 ... 119 {
                    lines.append(i % 5 == 0 ? "- [ ] Milestone task \(i) verifying scrolled checkbox hit testing" : "Line \(i): calm note text for scroll viewport and bottom breathing-room check.")
                }
                let doc = lines.joined(separator: "\n")
                await harness.loadDocument(doc, selection: NSRange(location: 0, length: 0))
                await harness.scrollToBottom()
                let bottomShot = await harness.captureScreenshot(named: "\(id)_bottom")

                let tv = harness.textView
                let lastLineRect = ScratchpadDogfoodMetrics.firstLineVisualTextRect(in: tv, atUTF16: max(0, (doc as NSString).length - 1))
                let clipMaxY = tv.enclosingScrollView?.contentView.bounds.maxY ?? tv.bounds.maxY
                let bottomPad = lastLineRect.map { clipMaxY - $0.maxY } ?? 0

                var scrolledClickOK = false
                if let lastTarget = tv.debugGeometrySnapshot().checkboxTargets.last {
                    await harness.clickTextView(at: NSPoint(x: lastTarget.boxRect.midX, y: lastTarget.boxRect.midY))
                    let after = tv.debugGeometrySnapshot().checkboxTargets.first { $0.lineIndex == lastTarget.lineIndex }
                    scrolledClickOK = after?.checked == !lastTarget.checked
                }
                let metrics = [
                    DogfoodMetricJSON(name: "scroll.bottom_breathing_room", passed: bottomPad >= ScratchpadDogfoodThreshold.minScrollBottomPadding, value: Double(bottomPad), threshold: ">= 8.0", unit: "pt", detail: String(format: "clipMaxY=%.1f lastMaxY=%.1f", clipMaxY, lastLineRect?.maxY ?? 0)),
                    DogfoodMetricJSON(name: "scroll.checkbox_click_works", passed: scrolledClickOK, value: scrolledClickOK ? 1 : 0, threshold: "== 1", unit: "bool"),
                ] + bottomShot.metrics
                return (bottomShot.path.map { [$0] } ?? [], metrics)
            }
        }

        private static func runPlainTextCopyPasteUndo(on harness: ScratchpadDogfoodHarness) async {
            let id = "F03_plain_text_copy_paste_undo"
            await harness.runScenario(id: id, group: "F", title: "Plain-text clipboard hardening & multi-step Undo/Redo") {
                let sample = "- [ ] **Bold** and [link](https://example.com)"
                await harness.loadDocument(sample)
                let tv = harness.textView
                let typesOK = tv.writablePasteboardTypes == [.string] && tv.readablePasteboardTypes == [.string] && tv.acceptableDragTypes == [.string]
                let pboard = NSPasteboard(name: NSPasteboard.Name("sweetmx.dogfood.\(UUID().uuidString)"))
                pboard.clearContents()
                pboard.setData(Data("<b>HTML</b>".utf8), forType: .html)
                let rejectedRich = !tv.readSelection(from: pboard, type: .html) && !tv.readSelection(from: pboard, type: .rtf)
                await harness.setSelection(NSRange(location: 0, length: (sample as NSString).length))
                let copiedPlain = tv.writeSelection(to: pboard, types: [.string])
                    && pboard.string(forType: .string) == sample
                    && pboard.data(forType: .rtf) == nil
                    && pboard.data(forType: .html) == nil
                pboard.releaseGlobally()

                await harness.moveCaret(toUTF16: (sample as NSString).length)
                await harness.typeText(" extra")
                await harness.undo()
                let undoOK = tv.string == sample
                await harness.redo()
                let redoOK = tv.string == sample + " extra"
                return ([], [
                    DogfoodMetricJSON(name: "clipboard.plain_types_only", passed: typesOK, value: typesOK ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "clipboard.rejects_html_rtf", passed: rejectedRich, value: rejectedRich ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "clipboard.copy_raw_markdown", passed: copiedPlain, value: copiedPlain ? 1 : 0, threshold: "== 1", unit: "bool"),
                    DogfoodMetricJSON(name: "editor.undo_redo_roundtrip", passed: undoOK && redoOK, value: (undoOK && redoOK) ? 1 : 0, threshold: "== 1", unit: "bool"),
                ])
            }
        }

        private static func runPersistenceHideReopen(on harness: ScratchpadDogfoodHarness) async {
            let id = "F04_persistence_hide_reopen_0600"
            await harness.runScenario(id: id, group: "F", title: "Isolated 0600 atomic disk persistence & reopen round-trip") {
                let content = "# Persisted Note\n- [x] Saved atomically\n- [ ] Reopened cleanly"
                await harness.loadDocument(content)
                harness.controller.flushPendingPersistence()
                let fileURL = harness.controller.model.store.fileURL
                var info = stat()
                let mode = lstat(fileURL.path, &info) == 0 ? (info.st_mode & ScratchpadDogfoodThreshold.permissionMask) : 0
                let reopenedStore = ScratchpadStore(fileURL: fileURL)
                let roundTripOK = reopenedStore.retryLoad() == .active && reopenedStore.latestText == content
                return ([], [
                    DogfoodMetricJSON(name: "persistence.file_mode_0600", passed: mode == ScratchpadDogfoodThreshold.fileMode, value: Double(mode), threshold: "== 0600", unit: "octal", detail: String(format: "mode=0%o", mode)),
                    DogfoodMetricJSON(name: "persistence.reopen_exact_bytes", passed: roundTripOK, value: roundTripOK ? 1 : 0, threshold: "== 1", unit: "bool"),
                ])
            }
        }

        private static func runRecoveryBanners(on harness: ScratchpadDogfoodHarness) async {
            let id = "F05_recovery_banners"
            await harness.runScenario(id: id, group: "F", title: "Recovery banners (overLimit, corrupt + Start Fresh, refusedUnsafe + Retry)") {
                let over = await checkOverLimitBanner(prefix: id, on: harness)
                let corrupt = await checkCorruptBanner(prefix: id, on: harness)
                let unsafe = await checkUnsafeBanner(prefix: id, on: harness)
                return ([over.path, corrupt.path, unsafe.path].compactMap(\.self), over.metrics + corrupt.metrics + unsafe.metrics)
            }
        }

        private static func checkOverLimitBanner(prefix: String, on harness: ScratchpadDogfoodHarness) async -> (path: String?, metrics: [DogfoodMetricJSON]) {
            let oversized = String(repeating: "a", count: ScratchpadStore.maxBytes + 64)
            harness.controller.model.store.updateText(oversized)
            await harness.settleLayout()
            let ok = harness.controller.model.loadState == .overLimit && ScratchpadDogfoodFrameRegistry.shared.frame(for: .banner) != nil
            let shot = await harness.captureScreenshot(named: "\(prefix)_overlimit")
            // Restore clean saved state so subsequent disk-fault checks can call `retryLoad()` cleanly.
            harness.controller.model.store.updateText("Clean note")
            harness.controller.flushPendingPersistence()
            await harness.settleLayout()
            return (shot.path, [DogfoodMetricJSON(name: "banner.over_limit_shown", passed: ok, value: ok ? 1 : 0, threshold: "== 1", unit: "bool")] + shot.metrics)
        }

        private static func checkCorruptBanner(prefix: String, on harness: ScratchpadDogfoodHarness) async -> (path: String?, metrics: [DogfoodMetricJSON]) {
            let fileURL = harness.controller.model.store.fileURL
            try? Data([0xFF, 0xFE, 0xFD]).write(to: fileURL)
            _ = chmod(fileURL.path, ScratchpadDogfoodThreshold.fileMode)
            _ = harness.controller.model.store.retryLoad()
            await harness.settleLayout()
            let shown = harness.controller.model.loadState == .corrupt && ScratchpadDogfoodFrameRegistry.shared.frame(for: .bannerStartFresh) != nil
            let shot = await harness.captureScreenshot(named: "\(prefix)_corrupt")
            harness.controller.model.startFresh()
            await harness.settleLayout()
            let ok = shown && harness.controller.model.loadState == .active
            return (shot.path, [DogfoodMetricJSON(name: "banner.corrupt_and_start_fresh", passed: ok, value: ok ? 1 : 0, threshold: "== 1", unit: "bool")] + shot.metrics)
        }

        private static func checkUnsafeBanner(prefix: String, on harness: ScratchpadDogfoodHarness) async -> (path: String?, metrics: [DogfoodMetricJSON]) {
            let fileURL = harness.controller.model.store.fileURL
            try? Data("Safe after chmod".utf8).write(to: fileURL)
            _ = chmod(fileURL.path, 0o644)
            _ = harness.controller.model.store.retryLoad()
            await harness.settleLayout()
            let reg = ScratchpadDogfoodFrameRegistry.shared
            let shown = harness.controller.model.loadState == .refusedUnsafe && reg.frame(for: .bannerRetry) != nil && reg.frame(for: .bannerStartFresh) == nil
            let shot = await harness.captureScreenshot(named: "\(prefix)_unsafe")
            _ = chmod(fileURL.path, ScratchpadDogfoodThreshold.fileMode)
            harness.controller.model.retry()
            await harness.settleLayout()
            let ok = shown && harness.controller.model.loadState == .active
            return (shot.path, [DogfoodMetricJSON(name: "banner.unsafe_and_retry_recovers", passed: ok, value: ok ? 1 : 0, threshold: "== 1", unit: "bool")] + shot.metrics)
        }
    }
#endif
