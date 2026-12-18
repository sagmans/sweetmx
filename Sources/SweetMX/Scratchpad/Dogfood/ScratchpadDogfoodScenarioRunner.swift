// Scenario execution templates, variant metadata, and report recording for Quick Scratchpad dogfooding.
//
// Extends `ScratchpadDogfoodHarness` with filtered single-run, document, multi-variant, and
// dual-appearance scenario orchestrators so scenario groups (A–F) stay declarative while the core
// harness focuses solely on live AppKit interaction and Retina capture.

#if DEBUG
    import Foundation

    extension ScratchpadDogfoodHarness {
        /// Aggregated appearance, backdrop, and panel-size descriptors stored in a scenario JSON report.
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

        private var currentMetadata: VariantMetadata {
            VariantMetadata(
                appearance: lastDarkAppearance ? "dark" : "light",
                backdrop: lastBackdrop.rawValue,
                panelSize: "\(Int(lastPanelSize.width))x\(Int(lastPanelSize.height))"
            )
        }

        /// Returns true when the active `SWEETMX_SCRATCHPAD_DOGFOOD_FILTER` includes `scenarioID`.
        func shouldRun(_ scenarioID: String) -> Bool {
            configuration.matches(scenarioID: scenarioID)
        }

        /// Appends a pass/fail `DogfoodScenarioJSON` summary; requires non-empty metrics to prevent vacuous passes.
        func recordScenario(
            id: String,
            group: String,
            title: String,
            metadata: VariantMetadata? = nil,
            screenshots: [String],
            metrics: [DogfoodMetricJSON]
        ) {
            let resolved = metadata ?? currentMetadata
            let allPassed = !metrics.isEmpty && metrics.allSatisfy(\.passed)
            appendScenarioReport(DogfoodScenarioJSON(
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
                let zones = contrastLines.compactMap {
                    ScratchpadDogfoodMetrics.makeContrastZone(name: $0.name, forUTF16Line: $0.line, in: textView, isDark: dark)
                }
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
                let zones = contrastLine
                    .flatMap { ScratchpadDogfoodMetrics.makeContrastZone(name: "line", forUTF16Line: $0, in: textView, isDark: variant.dark) }
                    .map { [$0] } ?? []
                let shot = await captureScreenshot(named: "\(id)_\(variant.tag)", contrastZones: zones)
                return (shot.path.map { [$0] } ?? [], evaluate(variant.dark) + shot.metrics)
            }
        }

        /// Merges distinct variant descriptors in declaration order for multi-variant scenario headers.
        private static func synthesizeMetadata(from variants: [ScenarioVariant]) -> VariantMetadata {
            VariantMetadata(
                appearance: uniqueOrdered(variants.map(\.appearanceLabel)).joined(separator: "+"),
                backdrop: uniqueOrdered(variants.map(\.resolvedBackdrop.rawValue)).joined(separator: "+"),
                panelSize: uniqueOrdered(variants.map(\.sizeLabel)).joined(separator: "/")
            )
        }

        /// Deduplicates strings while preserving first-seen order.
        private static func uniqueOrdered(_ values: [String]) -> [String] {
            var seen: Set<String> = []
            return values.filter { seen.insert($0).inserted }
        }
    }
#endif
