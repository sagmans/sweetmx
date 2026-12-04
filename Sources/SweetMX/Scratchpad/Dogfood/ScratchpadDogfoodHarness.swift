// Real-app interaction driver for Quick Scratchpad dogfood scenarios.
//
// Drives `ScratchpadController`, `ScratchpadPanel`, `ScratchpadTextView`, and `ScratchpadStore`
// through real AppKit input events, appearance toggles, panel resizes, scrolling, and Retina capture.

#if DEBUG
    import AppKit
    import Foundation

    /// Shared scenario execution harness operating on the live isolated `ScratchpadPanel`.
    final class ScratchpadDogfoodHarness {
        struct VariantMetadata {
            let appearance: String
            let backdrop: String
            let panelSize: String
        }

        /// One panel configuration inside a multi-variant dogfood scenario.
        struct ScenarioVariant {
            let tag: String
            let size: CGSize
            let dark: Bool
            let backdrop: ScratchpadDogfoodBackdrop?

            init(
                tag: String,
                size: CGSize = ScratchpadDogfoodThreshold.defaultPanelSize,
                dark: Bool = true,
                backdrop: ScratchpadDogfoodBackdrop? = nil
            ) {
                self.tag = tag
                self.size = size
                self.dark = dark
                self.backdrop = backdrop
            }

            var resolvedBackdrop: ScratchpadDogfoodBackdrop {
                backdrop ?? (dark ? .cleanDark : .cleanLight)
            }

            var appearanceLabel: String {
                dark ? "dark" : "light"
            }

            var sizeLabel: String {
                "\(Int(size.width))x\(Int(size.height))"
            }
        }

        let configuration: ScratchpadDogfoodConfiguration
        let controller: ScratchpadController
        let preferences: UserDefaults
        let screen: NSScreen
        let backdropWindow: NSWindow
        let backdropView: ScratchpadDogfoodBackdropView
        let capture: ScratchpadDogfoodCapture

        private(set) var scenarioReports: [DogfoodScenarioJSON] = []
        private var lastMetadata = VariantMetadata(appearance: "dark", backdrop: "cleanDark", panelSize: "440x520")

        init(
            configuration: ScratchpadDogfoodConfiguration,
            controller: ScratchpadController,
            preferences: UserDefaults,
            screen: NSScreen,
            backdropWindow: NSWindow,
            backdropView: ScratchpadDogfoodBackdropView
        ) {
            self.configuration = configuration
            self.controller = controller
            self.preferences = preferences
            self.screen = screen
            self.backdropWindow = backdropWindow
            self.backdropView = backdropView
            capture = ScratchpadDogfoodCapture(outputDir: configuration.outputDir)
        }

        var panel: ScratchpadPanel {
            if let existing = controller.panel {
                return existing
            }
            controller.show()
            guard let created = controller.panel else {
                fatalError("ScratchpadController failed to construct ScratchpadPanel")
            }
            return created
        }

        var textView: ScratchpadTextView {
            _ = panel
            if let tv = controller.debugTextView {
                return tv
            }
            panel.contentView?.layoutSubtreeIfNeeded()
            guard let tv = controller.debugTextView else {
                fatalError("ScratchpadPanel failed to mount ScratchpadTextView")
            }
            return tv
        }

        func shouldRun(_ scenarioID: String) -> Bool {
            configuration.matches(scenarioID: scenarioID)
        }

        func configure(
            size: CGSize = ScratchpadDogfoodThreshold.defaultPanelSize,
            dark: Bool = true,
            backdrop: ScratchpadDogfoodBackdrop? = nil
        ) async {
            let resolvedBackdrop = backdrop ?? (dark ? .cleanDark : .cleanLight)
            lastMetadata = VariantMetadata(
                appearance: dark ? "dark" : "light",
                backdrop: resolvedBackdrop.rawValue,
                panelSize: "\(Int(size.width))x\(Int(size.height))"
            )

            controller.show()
            let activePanel = panel
            activePanel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

            let half = ScratchpadTokens.Editor.halfFactor
            let origin = NSPoint(
                x: floor(screen.visibleFrame.midX - size.width * half),
                y: floor(screen.visibleFrame.midY - size.height * half)
            )
            let panelFrame = NSRect(origin: origin, size: size)
            let backdropInset = -ScratchpadDogfoodThreshold.backdropInsetMargin
            let backdropFrame = panelFrame.insetBy(dx: backdropInset, dy: backdropInset)
            backdropView.style = resolvedBackdrop
            backdropWindow.setFrame(backdropFrame, display: true)
            backdropWindow.orderFront(nil)

            activePanel.setFrame(panelFrame, display: true)
            activePanel.order(.above, relativeTo: backdropWindow.windowNumber)
            activePanel.makeKeyAndOrderFront(nil)
            activePanel.makeFirstResponder(textView)
            await settleLayout()
        }

        func loadDocument(_ markdown: String, selection: NSRange? = nil) async {
            let tv = textView
            tv.loadDocumentText(markdown, moveCaretToEnd: false)
            controller.model.userDidEditText(markdown, taskSummary: MarkdownSyntax.taskSummary(in: markdown))
            let targetSel = selection ?? NSRange(location: (markdown as NSString).length, length: 0)
            tv.setSelectedRange(targetSel.clamped(toUTF16Length: (markdown as NSString).length))
            _ = tv.restyleAfterSelectionChange()
            tv.scroll(.zero)
            await settleLayout()
        }

        func moveCaret(toUTF16 location: Int) async {
            await setSelection(NSRange(location: max(0, location), length: 0))
        }

        func setSelection(_ range: NSRange) async {
            let tv = textView
            tv.setSelectedRange(range.clamped(toUTF16Length: (tv.string as NSString).length))
            _ = tv.restyleAfterSelectionChange()
            await settleLayout()
        }

        func typeText(_ text: String) async {
            let tv = textView
            for scalar in text.unicodeScalars {
                let ch = String(scalar)
                if ch == "\n" {
                    tv.insertNewline(nil)
                } else {
                    tv.insertText(ch, replacementRange: NSRange(location: NSNotFound, length: 0))
                }
            }
            await settleLayout()
        }

        func pressReturn() async {
            textView.insertNewline(nil)
            await settleLayout()
        }

        func pressTab(shift: Bool = false) async {
            if shift {
                textView.insertBacktab(nil)
            } else {
                textView.insertTab(nil)
            }
            await settleLayout()
        }

        func pressBackspace(count: Int = 1) async {
            for _ in 0 ..< count {
                textView.deleteBackward(nil)
            }
            await settleLayout()
        }

        func triggerShortcut(_ shortcut: ScratchpadShortcut) async {
            _ = textView.handleShortcut(shortcut)
            await settleLayout()
        }

        func undo() async {
            textView.undoManager?.undo()
            await settleLayout()
        }

        func redo() async {
            textView.undoManager?.redo()
            await settleLayout()
        }

        /// Runs `body` with an isolated private `NSPasteboard` that never touches `NSPasteboard.general`.
        func withIsolatedPasteboard<T>(_ body: (NSPasteboard) async -> T) async -> T {
            let pboard = NSPasteboard(name: NSPasteboard.Name("sweetmx.dogfood.\(UUID().uuidString)"))
            defer { pboard.releaseGlobally() }
            return await body(pboard)
        }

        func clickTextView(at viewPoint: NSPoint) async {
            let tv = textView
            let winPoint = tv.convert(viewPoint, to: nil)
            let now = ProcessInfo.processInfo.systemUptime
            guard let down = NSEvent.mouseEvent(
                      with: .leftMouseDown,
                      location: winPoint,
                      modifierFlags: [],
                      timestamp: now,
                      windowNumber: panel.windowNumber,
                      context: nil,
                      eventNumber: 1,
                      clickCount: 1,
                      pressure: 1
                  ),
                  let up = NSEvent.mouseEvent(
                      with: .leftMouseUp,
                      location: winPoint,
                      modifierFlags: [],
                      timestamp: now + ScratchpadDogfoodThreshold.clickReleaseDelaySeconds,
                      windowNumber: panel.windowNumber,
                      context: nil,
                      eventNumber: 2,
                      clickCount: 1,
                      pressure: 0
                  )
            else { return }
            // Queue the matching mouse-up before invoking `mouseDown` so AppKit's synchronous
            // `NSTextView` selection-tracking loop exits immediately when clicking non-checkbox text.
            NSApp.postEvent(up, atStart: true)
            tv.mouseDown(with: down)
            // Drain the queued mouse-up if checkbox handling returned early without consuming it.
            _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
            await settleLayout()
        }

        func hoverTextView(at viewPoint: NSPoint) -> NSCursor {
            let tv = textView
            let winPoint = tv.convert(viewPoint, to: nil)
            NSCursor.arrow.set()
            if let event = NSEvent.mouseEvent(
                with: .mouseMoved,
                location: winPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 0,
                pressure: 0
            ) {
                tv.mouseMoved(with: event)
            }
            return NSCursor.current
        }

        func scrollToBottom() async {
            await scrollToFraction(1)
        }

        func scrollToFraction(_ fraction: CGFloat) async {
            let tv = textView
            if let layoutManager = tv.layoutManager, let textContainer = tv.textContainer {
                layoutManager.ensureLayout(for: textContainer)
            }
            let maxY = max(0, tv.bounds.height - (tv.enclosingScrollView?.contentView.bounds.height ?? 0))
            tv.scroll(NSPoint(x: 0, y: floor(maxY * min(max(0, fraction), 1))))
            await settleLayout()
        }

        func settleLayout() async {
            let activePanel = panel
            for _ in 0 ..< ScratchpadDogfoodThreshold.settleIterations {
                activePanel.contentView?.layoutSubtreeIfNeeded()
                textView.layoutSubtreeIfNeeded()
                if let lm = textView.layoutManager, let tc = textView.textContainer {
                    lm.ensureLayout(for: tc)
                }
                activePanel.displayIfNeeded()
                try? await Task.sleep(nanoseconds: ScratchpadDogfoodThreshold.settleDelayNanoseconds)
            }
        }

        func captureScreenshot(
            named name: String,
            contrastZones: [DogfoodContrastZone] = []
        ) async -> (path: String?, metrics: [DogfoodMetricJSON]) {
            await settleLayout()
            guard let result = await capture.capture(
                name: name,
                panel: panel,
                backdropWindow: backdropWindow,
                screen: screen,
                contrastZones: contrastZones
            ) else {
                return (nil, [DogfoodMetricJSON.flag("screenshot.\(name)", passed: false, detail: "Capture failed")])
            }
            let tol = ScratchpadDogfoodThreshold.retinaPixelTolerance
            let retinaOK = abs(result.pixelWidth - result.expectedPixelWidth) <= tol
                && abs(result.pixelHeight - result.expectedPixelHeight) <= tol
            var metrics = [
                DogfoodMetricJSON(
                    name: "screenshot.\(name).retina_2x",
                    passed: retinaOK,
                    value: Double(result.pixelWidth),
                    threshold: "== \(result.expectedPixelWidth)x\(result.expectedPixelHeight)",
                    unit: "px",
                    detail: "\(result.pixelWidth)x\(result.pixelHeight)"
                ),
            ]
            metrics.append(contentsOf: result.contrastMetrics)
            return (result.relativePath, metrics)
        }

        func recordScenario(
            id: String,
            group: String,
            title: String,
            metadata: VariantMetadata? = nil,
            screenshots: [String],
            metrics: [DogfoodMetricJSON]
        ) {
            let resolved = metadata ?? lastMetadata
            let allPassed = !metrics.isEmpty && metrics.allSatisfy(\.passed)
            scenarioReports.append(DogfoodScenarioJSON(
                id: id,
                group: group,
                title: title,
                appearance: resolved.appearance,
                backdrop: resolved.backdrop,
                panelSize: resolved.panelSize,
                passed: allPassed,
                screenshots: screenshots,
                metrics: metrics
            ))
        }

        /// Runs a filtered scenario after configuring the panel and records its collected evidence.
        func runScenario(
            id: String,
            group: String,
            title: String,
            size: CGSize = ScratchpadDogfoodThreshold.defaultPanelSize,
            dark: Bool = true,
            backdrop: ScratchpadDogfoodBackdrop? = nil,
            body: () async -> (screenshots: [String], metrics: [DogfoodMetricJSON])
        ) async {
            guard shouldRun(id) else { return }
            await configure(size: size, dark: dark, backdrop: backdrop)
            let result = await body()
            recordScenario(id: id, group: group, title: title, screenshots: result.screenshots, metrics: result.metrics)
        }

        /// Runs a document-centric scenario with one Retina screenshot and caller-provided metrics.
        func runDocumentScenario(
            id: String,
            group: String,
            title: String,
            doc: String,
            size: CGSize = ScratchpadDogfoodThreshold.defaultPanelSize,
            dark: Bool = true,
            selection: NSRange = NSRange(location: 0, length: 0),
            contrastLines: [(name: String, line: Int)] = [],
            evaluate: () -> [DogfoodMetricJSON]
        ) async {
            await runScenario(id: id, group: group, title: title, size: size, dark: dark) {
                await loadDocument(doc, selection: selection)
                let zones = contrastLines.compactMap { makeContrastZone(name: $0.name, forUTF16Line: $0.line, isDark: dark) }
                let shot = await captureScreenshot(named: id, contrastZones: zones)
                var metrics = evaluate()
                metrics.append(contentsOf: shot.metrics)
                return (shot.path.map { [$0] } ?? [], metrics)
            }
        }

        /// Runs a filtered multi-variant scenario, synthesizing metadata and prefixing per-variant metrics.
        func runVariantScenario(
            id: String,
            group: String,
            title: String,
            variants: [ScenarioVariant],
            postCapture: (() async -> [DogfoodMetricJSON])? = nil,
            body: (ScenarioVariant) async -> (screenshots: [String], metrics: [DogfoodMetricJSON])
        ) async {
            guard shouldRun(id) else { return }
            var shots: [String] = []
            var metrics: [DogfoodMetricJSON] = []
            let shouldPrefix = variants.count > 1
            for variant in variants {
                await configure(size: variant.size, dark: variant.dark, backdrop: variant.backdrop)
                let result = await body(variant)
                shots.append(contentsOf: result.screenshots)
                if shouldPrefix {
                    metrics.append(contentsOf: result.metrics.map { $0.prefixed(with: variant.tag) })
                } else {
                    metrics.append(contentsOf: result.metrics)
                }
            }
            if let postCapture {
                await metrics.append(contentsOf: postCapture())
            }
            recordScenario(
                id: id,
                group: group,
                title: title,
                metadata: Self.synthesizeMetadata(from: variants),
                screenshots: shots,
                metrics: metrics
            )
        }

        /// Runs one document across both Dark and Light appearances and aggregates all metrics.
        func runDualAppearanceScenario(
            id: String,
            group: String,
            title: String,
            doc: String,
            caretAtEnd: Bool = false,
            contrastLine: Int? = nil,
            evaluate: (Bool) -> [DogfoodMetricJSON],
            postCapture: (() async -> [DogfoodMetricJSON])? = nil
        ) async {
            let sel = caretAtEnd ? NSRange(location: (doc as NSString).length, length: 0) : NSRange(location: 0, length: 0)
            let variants = [
                ScenarioVariant(tag: "dark", dark: true),
                ScenarioVariant(tag: "light", dark: false),
            ]
            await runVariantScenario(id: id, group: group, title: title, variants: variants, postCapture: postCapture) { variant in
                await loadDocument(doc, selection: sel)
                let zones = contrastLine.flatMap { makeContrastZone(name: "line", forUTF16Line: $0, isDark: variant.dark) }.map { [$0] } ?? []
                let shot = await captureScreenshot(named: "\(id)_\(variant.tag)", contrastZones: zones)
                return (shot.path.map { [$0] } ?? [], evaluate(variant.dark) + shot.metrics)
            }
        }

        private static func synthesizeMetadata(from variants: [ScenarioVariant]) -> VariantMetadata {
            VariantMetadata(
                appearance: uniqueOrdered(variants.map(\.appearanceLabel)).joined(separator: "+"),
                backdrop: uniqueOrdered(variants.map(\.resolvedBackdrop.rawValue)).joined(separator: "+"),
                panelSize: uniqueOrdered(variants.map(\.sizeLabel)).joined(separator: "/")
            )
        }

        private static func uniqueOrdered(_ values: [String]) -> [String] {
            var seen: Set<String> = []
            return values.filter { seen.insert($0).inserted }
        }

        func makeContrastZone(
            name: String,
            forUTF16Line lineIndex: Int,
            isDark: Bool,
            minRatio: Double = ScratchpadDogfoodThreshold.minTextContrastRatio
        ) -> DogfoodContrastZone? {
            let tv = textView
            let snapshot = tv.debugGeometrySnapshot()
            guard snapshot.parsedLines.indices.contains(lineIndex) else { return nil }
            let line = snapshot.parsedLines[lineIndex]
            guard line.range.length > 0,
                  let layoutManager = tv.layoutManager,
                  let textContainer = tv.textContainer
            else { return nil }
            layoutManager.ensureLayout(for: textContainer)
            let glyphs = layoutManager.glyphRange(forCharacterRange: line.range, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let origin = tv.textContainerOrigin
            let t = ScratchpadDogfoodThreshold.self
            let textRectTV = NSRect(
                x: origin.x + used.minX,
                y: origin.y + used.minY,
                width: min(used.width, t.contrastSampleMaxWidth),
                height: used.height
            )
            let bgRectTV = NSRect(
                x: max(origin.x + used.maxX + t.contrastBackgroundGapX, tv.bounds.width - t.contrastBackgroundRightMargin),
                y: origin.y + used.minY + t.contrastBackgroundInsetY,
                width: t.contrastBackgroundWidth,
                height: max(t.contrastBackgroundMinHeight, used.height - t.contrastBackgroundInsetY * ScratchpadTokens.Editor.pairFactor)
            )
            return DogfoodContrastZone(
                name: name,
                textRect: ScratchpadDogfoodMetrics.panelTopLeftRect(fromTextViewRect: textRectTV, in: tv, panel: panel),
                backgroundRect: ScratchpadDogfoodMetrics.panelTopLeftRect(fromTextViewRect: bgRectTV, in: tv, panel: panel),
                isDarkAppearance: isDark,
                minRatio: minRatio
            )
        }
    }
#endif
