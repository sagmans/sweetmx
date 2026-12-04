// Real-app interaction driver for Quick Scratchpad dogfood scenarios.
//
// Drives `ScratchpadController`, `ScratchpadPanel`, `ScratchpadTextView`, and `ScratchpadStore`
// through real AppKit input events, appearance toggles, panel resizes, scrolling, and Retina capture.

#if DEBUG
    import AppKit
    import Foundation

    /// Shared scenario execution harness operating on the live isolated `ScratchpadPanel`.
    final class ScratchpadDogfoodHarness {
        let configuration: ScratchpadDogfoodConfiguration
        let controller: ScratchpadController
        let preferences: UserDefaults
        let screen: NSScreen
        let backdropWindow: NSWindow
        let backdropView: ScratchpadDogfoodBackdropView
        let capture: ScratchpadDogfoodCapture

        private(set) var scenarioReports: [DogfoodScenarioJSON] = []
        private var currentAppearanceName = "dark"
        private var currentBackdropName = "cleanDark"
        private var currentSizeLabel = "440x520"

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
            size: CGSize = ScratchpadTokens.Layout.defaultSize,
            dark: Bool = true,
            backdrop: ScratchpadDogfoodBackdrop? = nil
        ) async {
            let resolvedBackdrop = backdrop ?? (dark ? .cleanDark : .cleanLight)
            currentAppearanceName = dark ? "dark" : "light"
            currentBackdropName = resolvedBackdrop.rawValue
            currentSizeLabel = "\(Int(size.width))x\(Int(size.height))"

            controller.show()
            let activePanel = panel
            activePanel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

            let origin = NSPoint(
                x: floor(screen.visibleFrame.midX - size.width * 0.5),
                y: floor(screen.visibleFrame.midY - size.height * 0.5)
            )
            let panelFrame = NSRect(origin: origin, size: size)
            let backdropFrame = panelFrame.insetBy(dx: -48, dy: -48)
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
            let summary = tv.restyleAfterTextChange()
            controller.model.userDidEditText(markdown, taskSummary: summary)
            let targetSel = selection ?? NSRange(location: (markdown as NSString).length, length: 0)
            tv.setSelectedRange(targetSel)
            _ = tv.restyleAfterSelectionChange()
            tv.scroll(.zero)
            await settleLayout()
        }

        func moveCaret(toUTF16 location: Int) async {
            let tv = textView
            let safeLoc = min(max(0, location), (tv.string as NSString).length)
            tv.setSelectedRange(NSRange(location: safeLoc, length: 0))
            _ = tv.restyleAfterSelectionChange()
            await settleLayout()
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
                      timestamp: now + 0.005,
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
            let tv = textView
            if let layoutManager = tv.layoutManager, let textContainer = tv.textContainer {
                layoutManager.ensureLayout(for: textContainer)
            }
            let maxY = max(0, tv.bounds.height - (tv.enclosingScrollView?.contentView.bounds.height ?? 0))
            tv.scroll(NSPoint(x: 0, y: maxY))
            await settleLayout()
        }

        func scrollToFraction(_ fraction: CGFloat) async {
            let tv = textView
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
                return (nil, [DogfoodMetricJSON(
                    name: "screenshot.\(name)",
                    passed: false,
                    value: 0,
                    threshold: "== 1",
                    unit: "bool",
                    detail: "Capture failed"
                )])
            }
            let retinaOK = abs(result.pixelWidth - result.expectedPixelWidth) <= 2
                && abs(result.pixelHeight - result.expectedPixelHeight) <= 2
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
            screenshots: [String],
            metrics: [DogfoodMetricJSON]
        ) {
            let allPassed = !metrics.isEmpty && metrics.allSatisfy(\.passed)
            scenarioReports.append(DogfoodScenarioJSON(
                id: id,
                group: group,
                title: title,
                appearance: currentAppearanceName,
                backdrop: currentBackdropName,
                panelSize: currentSizeLabel,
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
            size: CGSize = ScratchpadTokens.Layout.defaultSize,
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
            size: CGSize = ScratchpadTokens.Layout.defaultSize,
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

        /// Runs one document across both Dark and Light appearances and aggregates all metrics.
        func runDualAppearanceScenario(
            id: String,
            group: String,
            title: String,
            doc: String,
            caretAtEnd: Bool = false,
            contrastLine: Int? = nil,
            evaluate: (Bool) -> [DogfoodMetricJSON]
        ) async {
            guard shouldRun(id) else { return }
            let sel = caretAtEnd ? NSRange(location: (doc as NSString).length, length: 0) : NSRange(location: 0, length: 0)
            var shots: [String] = []
            var metrics: [DogfoodMetricJSON] = []
            for (suffix, dark) in [("dark", true), ("light", false)] {
                await configure(size: ScratchpadTokens.Layout.defaultSize, dark: dark)
                await loadDocument(doc, selection: sel)
                let zones = contrastLine.flatMap { makeContrastZone(name: "\(suffix)_line", forUTF16Line: $0, isDark: dark) }.map { [$0] } ?? []
                let shot = await captureScreenshot(named: "\(id)_\(suffix)", contrastZones: zones)
                if let path = shot.path {
                    shots.append(path)
                }
                metrics.append(contentsOf: evaluate(dark))
                metrics.append(contentsOf: shot.metrics)
            }
            recordScenario(id: id, group: group, title: title, screenshots: shots, metrics: metrics)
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
            let textRectTV = NSRect(x: origin.x + used.minX, y: origin.y + used.minY, width: min(used.width, 180), height: used.height)
            let bgRectTV = NSRect(x: max(origin.x + used.maxX + 8, tv.bounds.width - 56), y: origin.y + used.minY + 2, width: 32, height: max(6, used.height - 4))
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
